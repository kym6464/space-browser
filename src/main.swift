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
    let t3CodeDeepLinks: Bool?
    let autoTile: Bool?
    let focusExistingTab: Bool?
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
        var deepLinkURLs: [URL] = []
        var browserURLs: [URL] = []

        let slackEnabled = (appConfig?.slackDeepLinks ?? true) && isSlackAvailable()
        let t3CodeEnabled = (appConfig?.t3CodeDeepLinks ?? true) && isT3CodeAvailable()
        for url in urls {
            if slackEnabled, let deepLink = rewriteSlackURL(url, config: appConfig) {
                deepLinkURLs.append(deepLink)
            } else if t3CodeEnabled, let deepLink = rewriteT3CodeURL(url) {
                deepLinkURLs.append(deepLink)
            } else {
                browserURLs.append(url)
            }
        }

        for deepLink in deepLinkURLs {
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
        let chromeWindowsOnSpace = currentWindows.filter { $0.owner == "Google Chrome" }
        let existingChromeIDs = Set(chromeWindowsOnSpace.map { $0.windowNumber })
        let chromeOnCurrentSpace = !existingChromeIDs.isEmpty
        let openNewWindow = !chromeOnCurrentSpace || isOverride

        var remainingURLs = urls
        let focusExistingEnabled = config?.focusExistingTab ?? true
        if !openNewWindow && focusExistingEnabled {
            let spaceBounds = chromeWindowsOnSpace.map { $0.bounds }
            var unmatched: [URL] = []
            for url in urls {
                if !focusExistingChromeTab(for: url, chromeBoundsOnSpace: spaceBounds) {
                    unmatched.append(url)
                }
            }
            remainingURLs = unmatched
            if remainingURLs.isEmpty {
                scheduleExit(delay: 0.2)
                return
            }
        }

        let autoTileEnabled = config?.autoTile ?? true
        let targetBounds: CGRect? = (openNewWindow && autoTileEnabled)
            ? computeAutoTileBounds(currentWindows: currentWindows)
            : nil

        var args = ["--profile-directory=\(profileDir)"]
        if openNewWindow {
            args.append("--new-window")
        }
        args.append(contentsOf: remainingURLs.map { $0.absoluteString })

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
                remainingURLs,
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

        // Snap the new Chrome window to either 2/3 (when the reference window leaves >= ~58% room,
        // e.g. a 1/3 sidebar) or 1/2 (never narrower than 1/2).
        let available = maxSpace
        let width: CGFloat = available >= screenRect.width * (7.0 / 12.0)
            ? screenRect.width * (2.0 / 3.0)
            : screenRect.width / 2.0

        if rightSpace >= leftSpace {
            let left = screenRect.maxX - width
            return CGRect(x: left, y: screenRect.minY, width: width, height: screenRect.height)
        } else {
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

    private func appleScriptString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private func normalizeURLForComparison(_ url: URL) -> String {
        var str = url.absoluteString
        if let hashIdx = str.firstIndex(of: "#") {
            str = String(str[..<hashIdx])
        }
        while str.count > 1 && str.hasSuffix("/") {
            str.removeLast()
        }
        return str
    }

    private func focusExistingChromeTab(for url: URL, chromeBoundsOnSpace: [CGRect]) -> Bool {
        guard !chromeBoundsOnSpace.isEmpty else { return false }

        let targetLiteral = appleScriptString(normalizeURLForComparison(url))
        let boundsEntries = chromeBoundsOnSpace.map { rect -> String in
            let l = Int(rect.minX.rounded())
            let t = Int(rect.minY.rounded())
            let r = Int(rect.maxX.rounded())
            let b = Int(rect.maxY.rounded())
            return "{\(l), \(t), \(r), \(b)}"
        }.joined(separator: ", ")

        let script = """
        on absVal(n)
            if n < 0 then return -n
            return n
        end absVal

        on boundsMatch(b1, b2)
            set tol to 6
            return (my absVal((item 1 of b1) - (item 1 of b2)) <= tol) and ¬
                   (my absVal((item 2 of b1) - (item 2 of b2)) <= tol) and ¬
                   (my absVal((item 3 of b1) - (item 3 of b2)) <= tol) and ¬
                   (my absVal((item 4 of b1) - (item 4 of b2)) <= tol)
        end boundsMatch

        on normalizeURL(u)
            set s to u as text
            set AppleScript's text item delimiters to "#"
            if (count of text items of s) > 1 then
                set s to text item 1 of s
            end if
            set AppleScript's text item delimiters to ""
            repeat while (length of s) > 1 and (character -1 of s) is "/"
                set s to text 1 thru -2 of s
            end repeat
            return s
        end normalizeURL

        set targetURL to \(targetLiteral)
        set spaceBounds to {\(boundsEntries)}

        if not (application "Google Chrome" is running) then
            return "not_found"
        end if

        tell application "Google Chrome"
            repeat with w in windows
                set wb to bounds of w
                set onSpace to false
                repeat with sb in spaceBounds
                    if my boundsMatch(wb, sb) then
                        set onSpace to true
                        exit repeat
                    end if
                end repeat
                if onSpace then
                    set tabCount to count of tabs of w
                    repeat with i from 1 to tabCount
                        if my normalizeURL(URL of tab i of w) is targetURL then
                            set active tab index of w to i
                            set index of w to 1
                            activate
                            return "found"
                        end if
                    end repeat
                end if
            end repeat
        end tell
        return "not_found"
        """

        let pipe = Pipe()
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        osa.standardOutput = pipe
        osa.standardError = FileHandle.nullDevice

        do {
            try osa.run()
            osa.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return output == "found"
        } catch {
            return false
        }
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

    private func isT3CodeAvailable() -> Bool {
        guard let probe = URL(string: "t3code://new") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: probe) != nil
    }

    private func rewriteT3CodeURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              host == "app.t3.codes" || host == "latest.app.t3.codes" || host == "nightly.app.t3.codes",
              url.port == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let rawPath = components.percentEncodedPath
        let querySuffix = components.percentEncodedQuery.flatMap { $0.isEmpty ? nil : "?\($0)" } ?? ""

        // Case 1: https://app.t3.codes/new[/][?prompt=...&repo=...&provider=...&model=...&pr=...]
        if rawPath == "/new" || rawPath == "/new/" {
            return URL(string: "t3code://new\(querySuffix)")
        }

        // Case 2: https://app.t3.codes/threads/<envId>/<threadId>[/][?prompt=...]
        if rawPath.hasPrefix("/threads/") {
            let suffix = String(rawPath.dropFirst("/threads".count))
            guard let (envID, threadID) = parseTwoPathSegments(suffix) else {
                return nil
            }
            return URL(string: "t3code://threads/\(envID)/\(threadID)\(querySuffix)")
        }

        // Case 3: https://app.t3.codes/<envId>/<threadId>[/]?prompt=...
        let hasPromptParam = (components.queryItems ?? []).contains { $0.name == "prompt" }
        if hasPromptParam, let (envID, threadID) = parseTwoPathSegments(rawPath) {
            return URL(string: "t3code://threads/\(envID)/\(threadID)\(querySuffix)")
        }

        return nil
    }

    private func parseTwoPathSegments(_ rawPath: String) -> (String, String)? {
        guard rawPath.hasPrefix("/") else { return nil }
        var trimmed = rawPath.dropFirst()
        if trimmed.hasSuffix("/") {
            trimmed = trimmed.dropLast()
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2, !segments[0].isEmpty, !segments[1].isEmpty else {
            return nil
        }
        return (String(segments[0]), String(segments[1]))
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
