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
        }

        scheduleExit(delay: 0.4)
    }

    private func openInChrome(_ urls: [URL], config: AppConfig?) {
        let (profileDir, isOverride) = resolveProfile(config: config)
        let chromeOnCurrentSpace = hasChromeWindowOnCurrentSpace()
        let openNewWindow = !chromeOnCurrentSpace || isOverride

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

    private func hasChromeWindowOnCurrentSpace() -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in windowList {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owner == "Google Chrome",
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0 else {
                continue
            }
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double,
               let height = bounds["Height"] as? Double,
               width < 50 || height < 50 {
                continue
            }
            return true
        }
        return false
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
