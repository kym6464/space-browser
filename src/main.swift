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
    let logging: Bool?
}

struct WindowSnapshot {
    let windowNumber: Int
    let owner: String
    let bounds: CGRect
}

enum SlackRewriteResult {
    case notSlack
    case deepLink(URL)
    case skipped(String)
}

enum TabFocusResult {
    case notFound
    case focused
    case focusedAndUpdatedFragment
}

final class FileLogger {
    private let logURL: URL
    private let maxBytes: UInt64 = 1_048_576
    private let queue = DispatchQueue(label: "com.local.SpaceBrowser.logger")
    private let pid = ProcessInfo.processInfo.processIdentifier
    private var enabled = true

    private lazy var formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    init() {
        logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpaceBrowser.log")
    }

    func setEnabled(_ enabled: Bool) {
        queue.sync {
            self.enabled = enabled
        }
    }

    func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    func warn(_ message: String) {
        write(level: "WARN", message: message)
    }

    func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    func flush() {
        queue.sync {}
    }

    private func write(level: String, message: String) {
        let sanitized = message
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        queue.async { [weak self] in
            guard let self, self.enabled else { return }
            let timestamp = self.formatter.string(from: Date())
            let line = "\(timestamp) [pid=\(self.pid)] [\(level)] \(sanitized)\n"
            guard let data = line.data(using: .utf8) else { return }
            self.appendLine(data)
        }
    }

    private func appendLine(_ data: Data) {
        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            let backupURL = logURL.appendingPathExtension("1")
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: logURL, to: backupURL)
        }

        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }

        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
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

    private let logger = FileLogger()
    private var handledAnyURL = false
    private var pendingOperations = 0
    private var exitTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Exit shortly after launch only if no URL event arrived (e.g., opened directly).
        if !handledAnyURL && pendingOperations == 0 {
            scheduleExit(delay: 1.0)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        handleURLs(urls)
    }

    private func beginOperation() {
        pendingOperations += 1
        exitTimer?.invalidate()
        exitTimer = nil
    }

    private func endOperation(idleDelay: TimeInterval = 2.0) {
        pendingOperations = max(0, pendingOperations - 1)
        if pendingOperations == 0 {
            scheduleExit(delay: idleDelay)
        }
    }

    private func handleURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        handledAnyURL = true

        let appConfig = loadAppConfig()
        logger.setEnabled(appConfig?.logging ?? true)
        logger.info("received count=\(urls.count)")

        var deepLinks: [(original: URL, deepLink: URL, target: String)] = []
        var browserURLs: [URL] = []

        let slackEnabled = (appConfig?.slackDeepLinks ?? true) && isSlackAvailable()
        let t3CodeEnabled = (appConfig?.t3CodeDeepLinks ?? true) && isT3CodeAvailable()
        for url in urls {
            if slackEnabled {
                switch rewriteSlackURL(url, config: appConfig) {
                case .deepLink(let deepLink):
                    logger.info("route=slack url=\(url.absoluteString) -> \(deepLink.absoluteString)")
                    deepLinks.append((original: url, deepLink: deepLink, target: "slack"))
                    continue
                case .skipped(let reason):
                    logger.info("route=chrome reason=\(reason) url=\(url.absoluteString)")
                    browserURLs.append(url)
                    continue
                case .notSlack:
                    break
                }
            }

            if t3CodeEnabled, let deepLink = rewriteT3CodeURL(url) {
                logger.info("route=t3code url=\(url.absoluteString) -> \(deepLink.absoluteString)")
                deepLinks.append((original: url, deepLink: deepLink, target: "t3code"))
                continue
            }

            logger.info("route=chrome url=\(url.absoluteString)")
            browserURLs.append(url)
        }

        for entry in deepLinks {
            openDeepLink(entry.deepLink, originalURL: entry.original, target: entry.target, config: appConfig)
        }

        if !browserURLs.isEmpty {
            openInChrome(browserURLs, config: appConfig)
        } else if pendingOperations == 0 {
            scheduleExit(delay: 2.0)
        }
    }

    private func openDeepLink(_ deepLink: URL, originalURL: URL, target: String, config: AppConfig?) {
        beginOperation()
        let openConfig = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(deepLink, configuration: openConfig) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    let nsErr = error as NSError
                    self.logger.error(
                        "deep-link failed target=\(target) url=\(deepLink.absoluteString) domain=\(nsErr.domain) code=\(nsErr.code) error=\(nsErr.localizedDescription) -> falling back to Chrome"
                    )
                    self.openInChrome([originalURL], config: config)
                } else {
                    let appName = app?.localizedName ?? "unknown"
                    self.logger.info("deep-link opened target=\(target) app=\(appName) url=\(deepLink.absoluteString)")
                }
                self.endOperation()
            }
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
                switch focusExistingChromeTab(for: url, chromeBoundsOnSpace: spaceBounds) {
                case .focused:
                    logger.info("chrome focused-existing-tab url=\(url.absoluteString)")
                case .focusedAndUpdatedFragment:
                    logger.info("chrome focused-existing-tab action=update-fragment url=\(url.absoluteString)")
                case .notFound:
                    unmatched.append(url)
                }
            }
            remainingURLs = unmatched
            if remainingURLs.isEmpty {
                if pendingOperations == 0 {
                    scheduleExit(delay: 2.0)
                }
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

        logger.info("chrome launch profile=\(profileDir) newWindow=\(openNewWindow) autoTile=\(targetBounds != nil) count=\(remainingURLs.count)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: chromeBinary)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            logger.warn("chrome direct launch failed error=\(error.localizedDescription) -> falling back to NSWorkspace")
            // Fallback to NSWorkspace if direct binary invocation fails.
            let openConfig = NSWorkspace.OpenConfiguration()
            beginOperation()
            NSWorkspace.shared.open(
                remainingURLs,
                withApplicationAt: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
                configuration: openConfig
            ) { [weak self] _, openError in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let openError {
                        self.logger.error("chrome NSWorkspace fallback failed error=\(openError.localizedDescription)")
                    }
                    self.endOperation()
                }
            }
        }

        if let bounds = targetBounds {
            beginOperation()
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.waitAndPositionNewChromeWindow(
                    existingChromeIDs: existingChromeIDs,
                    targetBounds: bounds
                )
                DispatchQueue.main.async {
                    self?.endOperation()
                }
            }
        } else if pendingOperations == 0 {
            scheduleExit(delay: 2.0)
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

        let errPipe = Pipe()
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        osa.standardOutput = FileHandle.nullDevice
        osa.standardError = errPipe
        do {
            try osa.run()
            osa.waitUntilExit()
            if osa.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                logger.warn("auto-tile osascript exit=\(osa.terminationStatus) stderr=\(errMsg)")
            }
        } catch {
            logger.warn("auto-tile osascript launch failed error=\(error.localizedDescription)")
        }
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

    private func extractFragment(from url: URL) -> String {
        let str = url.absoluteString
        guard let hashIdx = str.firstIndex(of: "#") else {
            return ""
        }
        return String(str[str.index(after: hashIdx)...])
    }

    private func focusExistingChromeTab(for url: URL, chromeBoundsOnSpace: [CGRect]) -> TabFocusResult {
        guard !chromeBoundsOnSpace.isEmpty else { return .notFound }

        let targetLiteral = appleScriptString(normalizeURLForComparison(url))
        let targetFragmentLiteral = appleScriptString(extractFragment(from: url))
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

        on splitURLFragment(u)
            set s to u as text
            set hashPos to offset of "#" in s
            if hashPos is 0 then
                return {s, ""}
            end if
            if hashPos is 1 then
                set basePart to ""
            else
                set basePart to text 1 thru (hashPos - 1) of s
            end if
            if hashPos is (length of s) then
                set fragPart to ""
            else
                set fragPart to text (hashPos + 1) thru -1 of s
            end if
            return {basePart, fragPart}
        end splitURLFragment

        on stripTrailingSlashes(s)
            repeat while (length of s) > 1 and (character -1 of s) is "/"
                set s to text 1 thru -2 of s
            end repeat
            return s
        end stripTrailingSlashes

        set targetURL to \(targetLiteral)
        set targetFragment to \(targetFragmentLiteral)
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
                        set parts to my splitURLFragment(URL of tab i of w)
                        set tabBase to item 1 of parts
                        set tabFragment to item 2 of parts
                        if my stripTrailingSlashes(tabBase) is targetURL then
                            set active tab index of w to i
                            set index of w to 1
                            activate
                            if targetFragment is not "" then
                                considering case
                                    set fragmentDiffers to (tabFragment is not targetFragment)
                                end considering
                                if fragmentDiffers then
                                    set URL of tab i of w to (tabBase & "#" & targetFragment)
                                    return "found_fragment"
                                end if
                            end if
                            return "found"
                        end if
                    end repeat
                end if
            end repeat
        end tell
        return "not_found"
        """

        let pipe = Pipe()
        let errPipe = Pipe()
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        osa.standardOutput = pipe
        osa.standardError = errPipe

        do {
            try osa.run()
            osa.waitUntilExit()
            if osa.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                logger.warn("focus-tab osascript exit=\(osa.terminationStatus) stderr=\(errMsg)")
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch output {
            case "found_fragment":
                return .focusedAndUpdatedFragment
            case "found":
                return .focused
            default:
                return .notFound
            }
        } catch {
            logger.warn("focus-tab osascript launch failed error=\(error.localizedDescription)")
            return .notFound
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

    private func isSlackID(_ value: String, prefixes: [Character]) -> Bool {
        guard value.count >= 8, let first = value.first, prefixes.contains(first) else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z") || (scalar >= "0" && scalar <= "9")
        }
    }

    private func isSlackTeamID(_ value: String) -> Bool {
        isSlackID(value, prefixes: ["T", "E"])
    }

    private func isSlackChannelID(_ value: String) -> Bool {
        isSlackID(value, prefixes: ["C", "D", "G"])
    }

    private func isSlackTimestamp(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return false
        }
        return parts[0].unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "9" }
            && parts[1].unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private func rewriteSlackURL(_ url: URL, config: AppConfig?) -> SlackRewriteResult {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              host.hasSuffix(".slack.com") else {
            return .notSlack
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let queryMap = Dictionary(grouping: queryItems, by: { $0.name }).compactMapValues { $0.first?.value }

        // Case 1: https://app.slack.com/client/<TEAM_ID>/<CHANNEL_ID>[/thread/<CHANNEL_ID>-<THREAD_TS>]
        if host == "app.slack.com", parts.count >= 3, parts[0] == "client" {
            let teamID = parts[1]
            let channelID = parts[2]
            guard isSlackTeamID(teamID) else {
                return .skipped("slack-invalid-team-id")
            }
            guard isSlackChannelID(channelID) else {
                return .skipped("slack-non-channel-client-route")
            }
            if parts.count == 3 {
                guard let deepLink = buildSlackDeepLink(teamID: teamID, channelID: channelID, messageTS: nil, threadTS: nil) else {
                    return .skipped("slack-build-failed")
                }
                return .deepLink(deepLink)
            }
            if parts.count == 5, parts[3] == "thread", let dash = parts[4].firstIndex(of: "-") {
                let candidate = String(parts[4][parts[4].index(after: dash)...])
                guard isSlackTimestamp(candidate) else {
                    return .skipped("slack-invalid-thread-ts")
                }
                guard let deepLink = buildSlackDeepLink(teamID: teamID, channelID: channelID, messageTS: nil, threadTS: candidate) else {
                    return .skipped("slack-build-failed")
                }
                return .deepLink(deepLink)
            }
            return .skipped("slack-unsupported-client-subroute")
        }

        // Case 2: https://<workspace>.slack.com/archives/<CHANNEL_ID>[/p<TIMESTAMP>][?thread_ts=...]
        if parts.count >= 2, parts[0] == "archives" {
            let channelID = parts[1]
            guard isSlackChannelID(channelID) else {
                return .skipped("slack-invalid-channel-id")
            }
            guard parts.count <= 3 else {
                return .skipped("slack-unsupported-archive-subroute")
            }
            guard let teamID = resolveSlackTeamID(forHost: host, config: config) else {
                return .skipped("slack-unknown-workspace:\(host)")
            }
            var messageTS: String? = nil
            if parts.count == 3 {
                guard let parsedTS = parseSlackPathTimestamp(parts[2]) else {
                    return .skipped("slack-invalid-message-ts")
                }
                messageTS = parsedTS
            }
            let threadTS = queryMap["thread_ts"]
            guard let deepLink = buildSlackDeepLink(teamID: teamID, channelID: channelID, messageTS: messageTS, threadTS: threadTS) else {
                return .skipped("slack-build-failed")
            }
            return .deepLink(deepLink)
        }

        return .skipped("slack-unmatched-path")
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
        exitTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.pendingOperations == 0 else { return }
            self.logger.flush()
            NSApp.terminate(nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
