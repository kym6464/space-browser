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
    let defaultProfileDirectory: String
    let defaultProfileName: String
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

        let (profileDir, isOverride) = resolveProfile()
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
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(
                urls,
                withApplicationAt: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
                configuration: config
            )
        }

        scheduleExit(delay: 0.4)
    }

    private func resolveProfile() -> (directory: String, isOverride: Bool) {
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

        let configURL = configDir.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: configURL),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            return (cfg.defaultProfileDirectory, false)
        }

        return ("Default", false)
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
let delegate = AppDelegate()
app.delegate = delegate
app.run()
