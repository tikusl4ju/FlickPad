import AppKit

// Menu bar icon with status, quick toggles, and shortcuts to Settings.
final class MenuBarController: NSObject, NSMenuDelegate {
    static let shared = MenuBarController()
    private var item: NSStatusItem?

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.item = item
        refreshIcon()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refreshIcon() }
    }

    func refreshIcon() {
        let ok = tap != nil && targetDisplay != nil && !touchSenderIDs.isEmpty
        let image = NSImage(systemSymbolName: ok ? "hand.tap.fill" : "hand.raised.slash",
                            accessibilityDescription: "FlickPad")
        image?.isTemplate = true
        item?.button?.image = image
        item?.button?.appearsDisabled = ok && !prefs.scrollEnabled
    }

    private var statusText: String {
        if tap == nil { return "Needs Accessibility permission" }
        if touchSenderIDs.isEmpty { return "Touch controller not found" }
        guard let d = targetDisplay else { return "Touch display not connected" }
        return "Active on \(d.name)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = NSMenuItem(title: "FlickPad", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        menu.addItem(toggle("Drag to Scroll", on: prefs.scrollEnabled, action: #selector(toggleScroll)))
        let momentum = toggle("Momentum", on: prefs.momentumEnabled, action: #selector(toggleMomentum))
        if !prefs.scrollEnabled { momentum.action = nil }
        menu.addItem(momentum)
        menu.addItem(toggle("Multi-touch Gestures", on: prefs.multitouchEnabled, action: #selector(toggleMultitouch)))
        if prefs.multitouchEnabled && !MultiTouch.shared.isActive {
            let mt = NSMenuItem(title: "Multi-touch: \(MultiTouch.shared.stateText)", action: nil, keyEquivalent: "")
            mt.isEnabled = false
            menu.addItem(mt)
        }
        menu.addItem(.separator())

        let kb = OnScreenKeyboard.shared
        let keyboard = NSMenuItem(title: kb.isVisible ? "Hide Keyboard" : "Show Keyboard",
                                  action: #selector(toggleKeyboard), keyEquivalent: "")
        keyboard.target = self
        if targetDisplay == nil { keyboard.action = nil }
        menu.addItem(keyboard)
        let whiteboard = NSMenuItem(title: "Whiteboard", action: #selector(openWhiteboard), keyEquivalent: "")
        whiteboard.target = self
        menu.addItem(whiteboard)
        let calibrate = NSMenuItem(title: "Recalibrate…", action: #selector(recalibrate), keyEquivalent: "")
        calibrate.target = self
        if tap == nil || targetDisplay == nil { calibrate.action = nil }
        menu.addItem(calibrate)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit FlickPad", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func toggle(_ title: String, on: Bool, action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        return i
    }

    @objc private func toggleScroll() {
        prefs.scrollEnabled.toggle()
        refreshIcon()
    }

    @objc private func toggleMomentum() { prefs.momentumEnabled.toggle() }

    @objc private func toggleMultitouch() { prefs.multitouchEnabled.toggle() }

    @objc private func toggleKeyboard() {
        let kb = OnScreenKeyboard.shared
        kb.isVisible ? kb.hide() : kb.show()
    }

    @objc private func recalibrate() {
        Status.shared.message = nil
        CalibrationController.shared.start()
    }

    @objc private func openSettings() { SettingsWindowController.shared.show() }

    @objc private func openWhiteboard() { Whiteboard.shared.show() }

    @objc private func quit() {
        // Unload the login agent first, otherwise KeepAlive starts us again.
        // It is loaded again at the next login.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(agentLabel)"]
        MultiTouch.shared.restoreMouseMode()
        try? p.run()
        p.waitUntilExit()
        NSApp.terminate(nil)
    }
}
