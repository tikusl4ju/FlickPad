import AppKit
import IOKit.hid
import SwiftUI

final class Status: ObservableObject {
    static let shared = Status()
    @Published var tapActive = false
    @Published var touchConnected = false
    @Published var targetConnected = false
    @Published var displays: [DisplayInfo] = []
    @Published var multitouchState = ""
    @Published var multitouchActive = false
    @Published var hasInputMonitoring = false
    @Published var message: String?

    func refresh() {
        tapActive = tap != nil
        touchConnected = !touchSenderIDs.isEmpty
        targetConnected = targetDisplay != nil
        displays = activeDisplays()
        multitouchState = MultiTouch.shared.stateText
        multitouchActive = MultiTouch.shared.isActive
        hasInputMonitoring = MultiTouch.shared.hasInputMonitoring
    }
}

struct SettingsView: View {
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var status = Status.shared

    var body: some View {
        form
        .frame(minWidth: 460, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
        .onAppear { status.refresh() }
    }

    private var form: some View {
        Form {
            Section("Status") {
                row("Accessibility permission", ok: status.tapActive,
                    detail: status.tapActive ? "Active" : "Not granted")
                if !status.tapActive {
                    HStack {
                        Button("Open Privacy Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        }
                        Button("Restart FlickPad") { AppDelegate.restart() }
                    }
                    Text("Turn on FlickPad in Privacy & Security, then restart it. After every rebuild, turn the switch off and on again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                row("Touch controller", ok: status.touchConnected,
                    detail: status.touchConnected ? "Connected" : "Not found")
                row("Touch display", ok: status.targetConnected,
                    detail: status.targetConnected ? (targetDisplay?.name ?? "Connected") : "Not connected")
                if prefs.multitouchEnabled {
                    row("Multi-touch", ok: status.multitouchActive, detail: status.multitouchState)
                    if !status.hasInputMonitoring {
                        Button("Open Input Monitoring Settings") {
                            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
                        }
                        Text("Multi-touch reads the raw finger data, which needs Input Monitoring. Turn on FlickPad there.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Display") {
                Picker("Send touches to", selection: $prefs.targetDisplayUUID) {
                    ForEach(status.displays.filter { !$0.isMain }) { d in
                        Text("\(d.name) (\(Int(d.bounds.width))×\(Int(d.bounds.height)))").tag(d.uuid)
                    }
                    if !status.displays.contains(where: { $0.uuid == prefs.targetDisplayUUID }) {
                        Text("Disconnected display").tag(prefs.targetDisplayUUID)
                    }
                }
                .onChange(of: prefs.targetDisplayUUID) { _ in
                    refreshDisplays()
                    status.refresh()
                }
                HStack {
                    Button("Recalibrate…") {
                        status.message = nil
                        CalibrationController.shared.start()
                    }
                    .disabled(!status.tapActive || !status.targetConnected)
                    Button("Reset Calibration") {
                        prefs.calibration = .identity
                        status.message = "Calibration reset."
                    }
                    .disabled(prefs.calibration == .identity)
                }
                Text("Recalibrate if taps land away from your finger. You will tap five crosshairs on the touch display.")
                    .font(.caption).foregroundStyle(.secondary)
                if let m = status.message {
                    Text(m).font(.caption)
                }
            }

            Section("Gestures") {
                Toggle("Drag to scroll (iPad style)", isOn: $prefs.scrollEnabled)
                Toggle("Momentum after a flick", isOn: $prefs.momentumEnabled)
                    .disabled(!prefs.scrollEnabled)
                Picker("Glide", selection: $prefs.deceleration) {
                    Text("Short").tag(0.99)
                    Text("Medium").tag(0.995)
                    Text("Long (iPad)").tag(0.998)
                }
                .disabled(!prefs.scrollEnabled || !prefs.momentumEnabled)
                LabeledContent("Hold to drag after") {
                    HStack {
                        Slider(value: $prefs.longPressDelay, in: 0.2...1.5, step: 0.1)
                        Text(String(format: "%.1f s", prefs.longPressDelay)).monospacedDigit().frame(width: 44)
                    }
                }
                .disabled(!prefs.scrollEnabled)
            }

            Section("Multi-touch") {
                Toggle("Multi-touch gestures", isOn: $prefs.multitouchEnabled)
                    .onChange(of: prefs.multitouchEnabled) { on in
                        if on && !MultiTouch.shared.hasInputMonitoring { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
                        status.refresh()
                    }
                Group {
                    Toggle("Two-finger rotate", isOn: $prefs.rotateEnabled)
                    Toggle("Three-finger swipes", isOn: $prefs.threeFingerSwipeEnabled)
                }
                .disabled(!prefs.multitouchEnabled)
                Text("Pinch to zoom, two-finger scroll, and two-finger tap for right-click. Three-finger swipe left or right switches desktops, up opens Mission Control, down shows the app's windows.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Trackpad control") {
                Toggle("Trackpad control", isOn: $prefs.trackpadControlEnabled)
                Picker("Gesture", selection: $prefs.trackpadModifier) {
                    Text("Just swipe").tag("none")
                    Text("Fn + swipe").tag("function")
                    Text("Option + swipe").tag("option")
                    Text("Command + swipe").tag("command")
                }
                .disabled(!prefs.trackpadControlEnabled)
                if prefs.trackpadModifier == "none" {
                    Text("Swipe an edge of the MacBook trackpad. No key needed. The same swipes work on the touch display.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Hold that key, then swipe an edge of the MacBook trackpad. The same swipes work on the touch display.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Right edge, up or down: volume. Left edge: screen brightness. Along the top: keyboard brightness. Along the bottom: jump through the video in the frontmost player.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Keyboard") {
                Toggle("Show on-screen keyboard for text fields", isOn: $prefs.keyboardEnabled)
                Text("Tapping a text field with your finger shows a keyboard at the bottom of the touch display. Tapping anything else hides it.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Log every touch", isOn: $prefs.verbose)
                Button("Show Log") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/tmp/flickpad.log"))
                }
            } header: {
                Text("Advanced")
            } footer: {
                Text("by Nadzree")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ title: String, ok: Bool, detail: String) -> some View {
        LabeledContent(title) {
            Label(detail, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
        }
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private var timer: Timer?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView())
            host.sizingOptions = []
            let w = NSWindow(contentViewController: host)
            w.title = "FlickPad Settings"
            w.styleMask = [.titled, .closable, .resizable]
            let screenHeight = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame.height
            w.setContentSize(NSSize(width: 480, height: min(680, screenHeight - 80)))
            w.contentMinSize = NSSize(width: 460, height: 300)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Status.shared.refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in Status.shared.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }
}
