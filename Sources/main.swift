import AppKit
import ApplicationServices

// The login agent starts us with --background. Opening the app from Spotlight
// or Finder either launches it with the settings window, or (when it is
// already running) reopens it, which also shows the settings window.
let showSettingsMarker = "/tmp/flickpad.show-settings"
let agentLabel = "com.local.flickpad"

// When the app was installed by dragging it into Applications, there is no login
// agent yet (or it points at another copy). Install one and hand over to it: the
// agent's `open -W` would only reactivate this instance, so we exit first and a
// detached shell bootstraps the agent a moment later.
func handOverToNewLoginAgent() -> Bool {
    let bundle = Bundle.main.bundlePath
    let home = NSHomeDirectory()
    guard bundle.hasPrefix("/Applications/") || bundle.hasPrefix(home + "/Applications/") else { return false }
    let agent = home + "/Library/LaunchAgents/\(agentLabel).plist"
    if let existing = try? String(contentsOfFile: agent, encoding: .utf8),
       existing.contains("<string>\(bundle)</string>") { return false }
    guard let template = Bundle.main.path(forResource: agentLabel, ofType: "plist"),
          let text = try? String(contentsOfFile: template, encoding: .utf8) else { return false }
    do {
        try FileManager.default.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
        try text.replacingOccurrences(of: "__APP__", with: bundle).write(toFile: agent, atomically: true, encoding: .utf8)
    } catch {
        log("could not install login agent: \(error)")
        return false
    }
    log("installed login agent for \(bundle)")
    try? "".write(toFile: showSettingsMarker, atomically: true, encoding: .utf8)
    let domain = "gui/\(getuid())"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "sleep 1; launchctl bootout \(domain)/\(agentLabel) 2>/dev/null; launchctl bootstrap \(domain) \"\(agent)\""]
    try? p.run()
    return true
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !CommandLine.arguments.contains("--background") && handOverToNewLoginAgent() { exit(0) }
        refreshDisplays()
        refreshTouchSenderIDs()
        TrackpadControl.start()
        startWatchingDevices()
        MenuBarController.shared.install()
        CalibrationController.shared.onFinish = { msg in
            Status.shared.message = msg
            SettingsWindowController.shared.show()
        }
        // Without this, warping the cursor swallows the touch's own mouse-up and drag events.
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0

        let background = CommandLine.arguments.contains("--background")
        let wantsSettings = FileManager.default.fileExists(atPath: showSettingsMarker)
        try? FileManager.default.removeItem(atPath: showSettingsMarker)
        if !background || wantsSettings { SettingsWindowController.shared.show() }

        if !startEventTap() { waitForPermission(background: background) }
        MultiTouch.shared.start()

        // Leaving the controller in multi-touch mode would make it dead to macOS.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                MultiTouch.shared.restoreMouseMode()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private var signalSources: [DispatchSourceSignal] = []

    func applicationWillTerminate(_ notification: Notification) {
        MultiTouch.shared.restoreMouseMode()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func waitForPermission(background: Bool) {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: firstPromptThisBuild("accessibility")] as CFDictionary)
        log("waiting for Accessibility permission")

        var waited = 0.0
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            waited += 2
            if startEventTap() {
                t.invalidate()
                self?.permissionTimer = nil
                Status.shared.refresh()
            } else if background && waited >= 10 && !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
                // The trust state is cached per process, so exit and let launchd restart us.
                exit(1)
            }
        }
    }

    static func restart() {
        try? "".write(toFile: showSettingsMarker, atomically: true, encoding: .utf8)
        if !CommandLine.arguments.contains("--background") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 1; open \"\(Bundle.main.bundlePath)\""]
            try? p.run()
        }
        // In background mode launchd starts us again.
        MultiTouch.shared.restoreMouseMode()
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
