import AppKit
import CoreGraphics
import Foundation

struct OverrideConfig: Codable {
    let profileDirectory: String
    let profileName: String
    let expiresAt: Double?
    let once: Bool?
}

struct AppConfig: Codable {
    let defaultProfileDirectory: String?
    let defaultProfileName: String?
    let slackDeepLinks: Bool?
    let slackWorkspaces: [String: String]?
    let autoTile: Bool?
}

struct WindowSnapshot {
    let windowNumber: Int
    let owner: String
    let bounds: CGRect
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let chromeBinary = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    private let configDir: URL = {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg).appendingPathComponent("space-browser", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/space-browser", isDirectory: true)
    }()

    private var handledAnyURL = false
    private var exitTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Exit shortly after launch if no URL event arrives (e.g., opened directly).
        scheduleExit(delay: handledAnyURL ? 0.5 : 1.0)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleURLs(urls)
    }

    private func handleURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        handledAnyURL = true

        let appConfig = loadAppConfig()
        var slackURLs: [URL] = []
        var browserURLs: [URL] = []

        let slackEnabled = (appConfig?.slackDeepLinks ?? true) && isSlackAvailable()
        for url in urls {
            if slackEnabled, let deepLink = rewriteSlackURL(url, config: appConfig) {
                slackURLs.append(deepLink)
            } else {
                browserURLs.append(url)
            }
        }

        for deepLink in slackURLs {
            NSWorkspace.shared.open(deepLink)
        }

        if !browserURLs.isEmpty {
            openInChrome(browserURLs, config: appConfig)
        } else {
            scheduleExit(delay: 0.4)
        }
    }

    private func openInChrome(_ urls: [URL], config: AppConfig?) {
        let (profileDir, isOverride) = resolveProfile(config: config)
        let currentWindows = getCurrentSpaceWindows()
        let existingChromeIDs = Set(
            currentWindows.filter { $0.owner == "Google Chrome" }.map { $0.windowNumber }
        )
        let chromeOnCurrentSpace = !existingChromeIDs.isEmpty
        let openNewWindow = !chromeOnCurrentSpace || isOverride

        let autoTileEnabled = config?.autoTile ?? true
        let targetBounds: CGRect? = (openNewWindow && autoTileEnabled)
            ? computeAutoTileBounds(currentWindows: currentWindows)
            : nil

        var args = ["--profile-directory=\(profileDir)"]
        if openNewWindow {
            args.append("--new-window")
        }
        args.append(contentsOf: urls.map { $0.absoluteString })

        let process = Process()
        process.executableURL = URL(fileURLWithPath: chromeBinary)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            // Fallback to NSWorkspace if direct binary invocation fails.
            let openConfig = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(
                urls,
                withApplicationAt: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
                configuration: openConfig
            )
        }

        if let bounds = targetBounds {
            // Keep app alive briefly while waiting for the new Chrome window to appear, then tile it.
            scheduleExit(delay: 3.5)
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.waitAndPositionNewChromeWindow(
                    existingChromeIDs: existingChromeIDs,
                    targetBounds: bounds
                )
                DispatchQueue.main.async {
                    self?.scheduleExit(delay: 0.2)
                }
            }
        } else {
            scheduleExit(delay: 0.4)
        }
    }

    private func computeAutoTileBounds(currentWindows: [WindowSnapshot]) -> CGRect? {
        // Pick the frontmost normal window (ignoring our own shim and tiny popovers/palettes).
        guard let refWin = currentWindows.first(where: {
            $0.owner != "SpaceBrowser" && $0.bounds.width >= 260 && $0.bounds.height >= 200
        }) else {
            return nil
        }

        guard let screenRect = quartzVisibleFrame(containing: refWin.bounds) else {
            return nil
        }

        let leftSpace = max(0, refWin.bounds.minX - screenRect.minX)
        let rightSpace = max(0, screenRect.maxX - refWin.bounds.maxX)
        let maxSpace = max(leftSpace, rightSpace)

        // If the frontmost window is essentially full-width, leave Chrome's default placement alone.
        if maxSpace < screenRect.width * 0.20 {
            return nil
        }

        // Fill the side with more horizontal room, clamped to at least 1/3 of the screen width
        // so thirds (1/3 + 2/3), halves (1/2 + 1/2), and custom splits all tile cleanly.
        let minWidth = screenRect.width / 3.0
        let maxWidth = screenRect.width * 0.75

        if rightSpace >= leftSpace {
            let width = min(max(rightSpace, minWidth), maxWidth)
            let left = screenRect.maxX - width
            return CGRect(x: left, y: screenRect.minY, width: width, height: screenRect.height)
        } else {
            let width = min(max(leftSpace, minWidth), maxWidth)
            return CGRect(x: screenRect.minX, y: screenRect.minY, width: width, height: screenRect.height)
        }
    }

    private func quartzVisibleFrame(containing windowRect: CGRect) -> CGRect? {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height else { return nil }

        let center = CGPoint(x: windowRect.midX, y: windowRect.midY)
        var bestRect: CGRect?
        var bestArea: CGFloat = -1

        for screen in screens {
            let vf = screen.visibleFrame
            let qRect = CGRect(
                x: vf.origin.x,
                y: primaryHeight - (vf.origin.y + vf.height),
                width: vf.width,
                height: vf.height
            )
            if qRect.contains(center) {
                return qRect
            }
            let intersection = qRect.intersection(windowRect)
            let area = intersection.isNull ? 0 : (intersection.width * intersection.height)
            if area > bestArea {
                bestArea = area
                bestRect = qRect
            }
        }

        return bestRect
    }

    private func waitAndPositionNewChromeWindow(
        existingChromeIDs: Set<Int>,
        targetBounds: CGRect
    ) {
        let deadline = Date().addingTimeInterval(2.5)
        var appeared = false

        while Date() < deadline {
            let currentChromeIDs = Set(
                getCurrentSpaceWindows()
                    .filter { $0.owner == "Google Chrome" }
                    .map { $0.windowNumber }
            )
            if !currentChromeIDs.subtracting(existingChromeIDs).isEmpty {
                appeared = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        guard appeared else { return }

        // Brief settle delay so Chrome finishes initializing the new window before setting bounds.
        Thread.sleep(forTimeInterval: 0.08)

        let left = Int(targetBounds.minX.rounded())
        let top = Int(targetBounds.minY.rounded())
        let right = Int(targetBounds.maxX.rounded())
        let bottom = Int(targetBounds.maxY.rounded())

        let script = """
        tell application "Google Chrome"
            if (count of windows) > 0 then
                set bounds of front window to {\(left), \(top), \(right), \(bottom)}
            end if
        end tell
        """

        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        osa.standardOutput = FileHandle.nullDevice
        osa.standardError = FileHandle.nullDevice
        try? osa.run()
        osa.waitUntilExit()
    }

    private func loadAppConfig() -> AppConfig? {
        let configURL = configDir.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONDecoder().decode(AppConfig.self, from: data)
    }

    private func resolveProfile(config: AppConfig?) -> (directory: String, isOverride: Bool) {
        let fm = FileManager.default
        let overrideURL = configDir.appendingPathComponent("override.json")

        if let data = try? Data(contentsOf: overrideURL),
           let overrideCfg = try? JSONDecoder().decode(OverrideConfig.self, from: data) {
            let now = Date().timeIntervalSince1970
            let expired = (overrideCfg.expiresAt != nil) && (now > overrideCfg.expiresAt!)
            if expired {
                try? fm.removeItem(at: overrideURL)
            } else {
                if overrideCfg.once == true {
                    try? fm.removeItem(at: overrideURL)
                }
                return (overrideCfg.profileDirectory, true)
            }
        }

        if let dir = config?.defaultProfileDirectory, !dir.isEmpty {
            return (dir, false)
        }

        return ("Default", false)
    }

    private func isSlackAvailable() -> Bool {
        guard let probe = URL(string: "slack://open") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: probe) != nil
    }

    private func rewriteSlackURL(_ url: URL, config: AppConfig?) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              host.hasSuffix(".slack.com") else {
            return nil
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let queryMap = Dictionary(grouping: queryItems, by: { $0.name }).compactMapValues { $0.first?.value }

        // Case 1: https://app.slack.com/client/<TEAM_ID>/<CHANNEL_ID>[/thread/<CHANNEL_ID>-<THREAD_TS>]
        if host == "app.slack.com", parts.count >= 3, parts[0] == "client" {
            let teamID = parts[1]
            let channelID = parts[2]
            var threadTS: String? = nil
            if parts.count >= 5, parts[3] == "thread", let dash = parts[4].firstIndex(of: "-") {
                let candidate = String(parts[4][parts[4].index(after: dash)...])
                if !candidate.isEmpty {
                    threadTS = candidate
                }
            }
            return buildSlackDeepLink(teamID: teamID, channelID: channelID, messageTS: nil, threadTS: threadTS)
        }

        // Case 2: https://<workspace>.slack.com/archives/<CHANNEL_ID>[/p<TIMESTAMP>][?thread_ts=...]
        if parts.count >= 2, parts[0] == "archives" {
            let channelID = parts[1]
            guard let teamID = resolveSlackTeamID(forHost: host, config: config) else {
                return nil
            }
            var messageTS: String? = nil
            if parts.count >= 3 {
                messageTS = parseSlackPathTimestamp(parts[2])
            }
            let threadTS = queryMap["thread_ts"]
            return buildSlackDeepLink(teamID: teamID, channelID: channelID, messageTS: messageTS, threadTS: threadTS)
        }

        return nil
    }

    private func parseSlackPathTimestamp(_ segment: String) -> String? {
        guard segment.hasPrefix("p") else { return nil }
        let digits = String(segment.dropFirst())
        guard digits.count > 6, digits.allSatisfy({ $0.isNumber }) else { return nil }
        let splitIdx = digits.index(digits.endIndex, offsetBy: -6)
        return "\(digits[..<splitIdx]).\(digits[splitIdx...])"
    }

    private func buildSlackDeepLink(
        teamID: String,
        channelID: String,
        messageTS: String?,
        threadTS: String?
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "slack"
        components.host = "channel"
        var items = [
            URLQueryItem(name: "team", value: teamID),
            URLQueryItem(name: "id", value: channelID),
        ]
        if let messageTS, !messageTS.isEmpty {
            items.append(URLQueryItem(name: "message", value: messageTS))
        }
        if let threadTS, !threadTS.isEmpty {
            items.append(URLQueryItem(name: "thread_ts", value: threadTS))
        }
        components.queryItems = items
        return components.url
    }

    private func resolveSlackTeamID(forHost host: String, config: AppConfig?) -> String? {
        // 1. Explicit workspace overrides from ~/.config/space-browser/config.json
        if let custom = config?.slackWorkspaces {
            for (key, value) in custom {
                let normKey = key.lowercased()
                if normKey == host || "\(normKey).slack.com" == host || "\(normKey).enterprise.slack.com" == host {
                    return value
                }
            }
        }

        // 2. Auto-discover from Slack's local root-state.json
        let home = FileManager.default.homeDirectoryForCurrentUser
        let statePaths = [
            home.appendingPathComponent("Library/Application Support/Slack/storage/root-state.json"),
            home.appendingPathComponent("Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack/storage/root-state.json"),
        ]

        for stateURL in statePaths {
            guard let data = try? Data(contentsOf: stateURL),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            for section in ["workspaces", "teams"] {
                guard let entries = root[section] as? [String: Any] else { continue }
                for (_, rawEntry) in entries {
                    guard let entry = rawEntry as? [String: Any],
                          let id = entry["id"] as? String,
                          !id.isEmpty else {
                        continue
                    }
                    if let urlStr = entry["url"] as? String,
                       let entryHost = URL(string: urlStr)?.host?.lowercased(),
                       entryHost == host {
                        return id
                    }
                    if let domain = (entry["domain"] as? String)?.lowercased(), !domain.isEmpty {
                        if "\(domain).slack.com" == host || "\(domain).enterprise.slack.com" == host {
                            return id
                        }
                    }
                }
            }
        }

        return nil
    }

    private func getCurrentSpaceWindows() -> [WindowSnapshot] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var result: [WindowSnapshot] = []
        for info in windowList {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let windowNumber = info[kCGWindowNumber as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let x = boundsDict["X"] as? Double,
                  let y = boundsDict["Y"] as? Double,
                  let width = boundsDict["Width"] as? Double,
                  let height = boundsDict["Height"] as? Double,
                  width >= 50 && height >= 50 else {
                continue
            }
            result.append(
                WindowSnapshot(
                    windowNumber: windowNumber,
                    owner: owner,
                    bounds: CGRect(x: x, y: y, width: width, height: height)
                )
            )
        }
        return result
    }

    private func scheduleExit(delay: TimeInterval) {
        exitTimer?.invalidate()
        exitTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            NSApp.terminate(nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
