// Posts a touch-tagged move to the main display center, then an untagged one.
// With the helper running, the first should land on the Verbatim center.
import CoreGraphics
import Foundation
let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 756, y: 491), mouseButton: .left)!
e.setIntegerValueField(.eventSourceUserData, value: 0x7655)
e.post(tap: .cghidEventTap)
usleep(300000)
print("cursor now:", CGEvent(source: nil)!.location)
let e2 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 756, y: 491), mouseButton: .left)!
e2.post(tap: .cghidEventTap)
usleep(300000)
print("untagged cursor now:", CGEvent(source: nil)!.location)
