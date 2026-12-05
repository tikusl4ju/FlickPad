# FlickPad

A small macOS app that makes a USB touchscreen work as a **secondary**
display, with iPad-style gestures. When you touch the screen, the cursor goes
to that spot and clicks there, and dragging scrolls with momentum. Your
built-in display stays the main display.

## Tested with

| | |
| --- | --- |
| Touch monitor | Verbatim MT15 portable touch monitor (1920×1080) |
| Touch controller | SiS HID Touch Controller (USB `0x457` / `0x819`), built into the MT15 |
| Mac | MacBook Pro, Apple M5 Pro, built-in display as the main display |
| macOS | 27.2.1 |

Other USB touch monitors should work if you change the controller's USB IDs
(see Settings below) and pick the display in Settings.

## Why

macOS's built-in HID driver treats a USB touchscreen as an absolute pointer and
stretches it over the **main** display. Touching the external screen clicks
the matching spot on the laptop screen.

FlickPad keeps the native driver and rewrites its events instead:

1. A HID-level `CGEventTap` sees every pointer event.
2. It identifies events from the touch controller by the sender ID

   (`CGEventField` 87). That is the IORegistry entry ID of the controller's
   `IOHIDEventService`. Ordinary trackpad and mouse events pass through.
   An edge swipe is handled separately, as described under Trackpad control.
3. It converts the event's position on the main display to the same relative

   position on the target display. Then it moves the cursor there with
    `CGWarpMouseCursorPosition`.

## Gestures

Touches on the target display behave like an iPad:

- **Tap**: clicks. Double-tap double-clicks.
- **Drag**: scrolls the content under your finger. Content follows the finger,
and a flick keeps scrolling with momentum. A mostly vertical or mostly
horizontal drag scrolls along that axis only.
- **Drag a slider, scroll bar, or split-view divider**: moves it straight
away. FlickPad checks the element under the finger with the Accessibility API.
- **Drag a title bar or toolbar** (the top 52 points of a window): moves the
window (or a browser tab) straight away, like a mouse drag.
- **Tap while it is still scrolling**: stops the scroll without clicking.
- **Press and hold (0.5 s), then drag**: a normal mouse drag, for selecting
text or moving windows.

With **Multi-touch gestures** on (the default):

- **Pinch**: zoom, in apps that support trackpad zoom (Safari, Chrome, Preview,
Photos, Maps).
- **Two-finger rotate**: rotate in Preview, Photos, and Maps.
- **Two-finger drag**: scroll. **Two-finger tap**: right-click.
- **Three-finger swipe**: left or right switches desktops, up opens Mission
Control, down shows the current app's windows.

### Trackpad control

**Trackpad control** in Settings is on by default. **Gesture** chooses how a
swipe starts: **Just swipe** (no key), **Fn + swipe**, or **Option + swipe**.
Hold the chosen key first when one is required, then swipe an edge of the
MacBook trackpad. The same four edges work on the touch display.

- **Right edge**, up or down: volume. Moving toward the top of the trackpad
is louder.
- **Left edge**, up or down: screen brightness.
- **Along the top**: keyboard brightness. Moving to the right is brighter.
- **Along the bottom**: jump through the YouTube video in the frontmost
browser window. Where your finger sits from left to right is the moment in
the video. FlickPad clicks YouTube's seek bar at that spot. Writing the
slider's value reports success and does not move the video, so the click is
what seeks. The pointer is put back where it was.

A tap on an edge still clicks. The swipe takes over only after your finger
has moved along the edge. On the touch display, this stays off the whiteboard
and off the on-screen keyboard.

### Whiteboard

**Whiteboard** in the menu bar opens a board for sketching a flow in a
meeting: pen, highlighter, eraser, text, box, oval, triangle, diamond, and
arrow. A dotted style applies to the closed shapes and the arrow. Tabs work
like a browser. Drop or paste a picture, then pinch with two fingers to
resize a picture, shape, or stroke. Strokes use a port of
[perfect-freehand](https://github.com/steveruizok/perfect-freehand) (MIT,
Copyright (c) 2021 Stephen Ruiz Ltd). Boards stay in memory and clear when
FlickPad restarts.

### On-screen keyboard

Tapping a text field with your finger (a browser address bar, a search box, a
web form) slides an iPad-style keyboard up at the bottom of the touch display.
Tapping anything that isn't a text field hides it. The keyboard never takes
focus, so keys type straight into the field you tapped. With multi-touch on,
each finger presses its own key. Hold Backspace to repeat. Tap Shift once for
one capital letter, or double-tap it for caps lock. **123** and **#+=** switch
to numbers and symbols, and the bottom-right key hides the keyboard. You can
also show or hide it from the menu bar, or turn it off in Settings.

### How multi-touch works

The SiS controller starts in mouse mode (feature report 7, input mode 0), where
it only sends a single pointer (report 3). FlickPad switches it to multi-touch
mode (input mode 2). It then sends vendor report `0x91`: five 10-byte finger
slots (flags, contact ID, X, Y, width, height, with X and Y from 0 to 4095),
followed by the contact count. macOS no longer generates pointer events in this
mode, so FlickPad synthesizes all of them. Pinch and rotate use the private
`NSEventTypeGesture` CGEvent fields, which a future macOS may change.

FlickPad restores mouse mode when it quits or multi-touch is turned off. If it
ever leaves the screen unresponsive, unplug and replug the touch USB cable.
Multi-touch also needs **Input Monitoring** permission.
`tools/mtprobe.swift` dumps the raw reports for debugging.

## Settings

Open **FlickPad** from Spotlight, Launchpad, or Finder. If it is already
running in the background, this shows its Settings window. The window has:

- **Status**: whether the Accessibility permission, touch controller, and
touch display are working, with a button to open Privacy settings.
- **Display**: which display receives touches, **Recalibrate…** (tap five
crosshairs on the touch display; Esc cancels), and **Reset Calibration**.
- **Gestures**: drag-to-scroll on or off, momentum, glide length, and how long
to hold before a press becomes a mouse drag.
- **Trackpad control**: edge swipes on or off, and whether a swipe needs no
key, Fn, or Option.
- **Keyboard**: show the on-screen keyboard when you tap a text field.
- **Advanced**: log every touch, and open the log.

Settings are saved in the `com.local.flickpad` defaults domain.

The touch controller's USB IDs are constants in `Sources/Engine.swift`
(`touchVendorID` / `touchProductID`, `0x457` / `0x819`, SiS HID Touch
Controller). To find them for other hardware, run `ioreg -p IOUSB -l -w0`.

## Source layout

| File | Contents |
| --- | --- |
| `Sources/main.swift` | App startup, permission handling, reopen to show Settings |
| `Sources/Engine.swift` | Event tap, touch redirection, gestures |
| `Sources/Calibration.swift` | Calibration overlay |
| `Sources/SettingsWindow.swift` | SwiftUI Settings window |
| `Sources/Prefs.swift` | Saved settings and the calibration fit |
| `Sources/MultiTouch.swift` | Multi-touch mode, finger tracking, pinch/rotate/swipe |
| `Sources/TrackpadControl.swift` | Edge swipes for volume, brightness, and YouTube |
| `Sources/Whiteboard.swift` | Meeting whiteboard: ink, shapes, tabs, pictures |
| `Sources/Freehand.swift` | Smooth ink outlines, port of perfect-freehand |
| `Sources/MenuBar.swift` | Menu bar icon and menu |
| `Sources/Keyboard.swift` | On-screen keyboard |

## Build and install

You need the Xcode Command Line Tools (`swiftc`). Full Xcode is not needed.

```sh
./scripts/build.sh      # builds build/FlickPad.app only
./scripts/install.sh    # builds, copies to /Applications, starts the login agent
./scripts/uninstall.sh  # stops the agent and removes the app and its permission
./scripts/package.sh    # builds dist/FlickPad-<version>.dmg for drag-to-install
```

To install from the disk image, drag FlickPad into Applications and open it
once. The first launch from Applications installs the login agent and
restarts the app under it. The image is signed with the local certificate
(or ad-hoc), not notarized. On another Mac, the first open is blocked: allow it
with **Open Anyway** in System Settings > Privacy & Security.

After installing, turn on **FlickPad** in System Settings > Privacy &
Security > **Device Control and Data Access**. That pane is called
Accessibility on older macOS. The install script opens the Settings window,
which shows when the permission is active. In the background, the helper exits
and is restarted every 10 seconds until the permission is granted.

`build.sh` signs with a self-signed **FlickPad Local Signing** certificate
from the login keychain when one exists. macOS then keeps the Accessibility
and Input Monitoring permissions across rebuilds. Without it, the app is
ad-hoc signed, which ties the permissions to that exact build: turn them on
again after every reinstall (off and on if a switch already looks on).

To create the certificate:

```sh
cat > /tmp/cfg <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = FlickPad Local Signing
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
cd /tmp && openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cfg
openssl pkcs12 -export -inkey key.pem -in cert.pem -name "FlickPad Local Signing" -out id.p12 -passout pass:flickpad
security import id.p12 -k ~/Library/Keychains/login.keychain-db -P flickpad -T /usr/bin/codesign
rm key.pem cert.pem id.p12 cfg
```

## Runtime

- Login agent: `~/Library/LaunchAgents/com.local.flickpad.plist`. It
starts the app through `open -W ... --args --background`, so macOS checks
the permission against the app bundle.
- Log: `/tmp/flickpad.log`. With **Log every touch** (or `--verbose`),
every click is logged with its sender ID and redirected position.
- Display changes (arrangement, resolution, hot-plug) and unplugging and
replugging the touch controller are handled automatically.

## Tools

- `tools/touchdiag.swift`: logs the controller's raw HID values next to the
mouse events macOS generates. Use it to check what the screen reports.
`swiftc tools/touchdiag.swift -o /tmp/touchdiag && /tmp/touchdiag 60`
- `tools/selftest.swift`: posts a fake touch-tagged move to the center of the
main display. With the helper running, the cursor should land at the center
of the target display.
- Touch simulation: with **Log every touch** on, FlickPad replays one-finger
touches posted as a `com.local.flickpad.simulate` distributed notification
(`tap X Y`, `hold X Y X2 Y2`, `drag X Y X2 Y2`, in global display points)
through the full gesture pipeline.
- `tools/makeicon.swift`: rebuilds `Resources/AppIcon.icns` from
`Resources/icon-source.jpg`.
`swiftc tools/makeicon.swift -o /tmp/makeicon && /tmp/makeicon Resources/icon-source.jpg Resources/AppIcon.icns`

## Notes

- Build with `-target arm64-apple-macos13`. Otherwise `swiftc` may stamp a
minimum OS newer than the running one, and LaunchServices refuses to open
the app (error -10825).
- `localEventsSuppressionInterval` is set to 0. Otherwise warping the cursor
would drop the touch's own mouse-up and drag events.
- Button events take the cursor position, and an earlier move has already
redirected the cursor. So points already on the target display are not
converted again.
