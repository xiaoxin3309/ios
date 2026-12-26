import GameController
import UIKit

/// Bridges physical input devices paired with the iPad to the remote desktop.
///
/// There is no pairing or "connect" step on our side: iPadOS pairs Bluetooth /
/// USB / Smart Connector keyboards, mice and trackpads at the system level
/// (Settings → Bluetooth, or plug-in), and GameController publishes them to
/// apps. For a mouse or trackpad that is the same data an iPadOS-native app
/// gets, which is as close to "the experience of plugging it into a PC" as the
/// platform allows: move = mouse delta, left/right/middle = buttons, scroll =
/// wheel. The system cursor arrow is hidden by `FramebufferView` while a mouse
/// is attached; the host's cursor (drawn into the stream) is the one shown.
final class PointerInputController {

    enum Button: Hashable { case left, right, middle }

    /// Device deltas: points of pointer travel (not framebuffer pixels).
    var onMove: ((Double, Double) -> Void)?
    var onButton: ((Button, Bool) -> Void)?
    var onScroll: ((Double, Double) -> Void)?
    /// Fired when the number of attached mice goes between zero and non-zero.
    var onPointerAttachedChanged: ((Bool) -> Void)?
    var onKeyboardChanged: ((Bool) -> Void)?

    private var mice: [ObjectIdentifier: GCMouse] = [:]
    private var observers: [NSObjectProtocol] = []
    private var started = false

    var hasMouse: Bool { !mice.isEmpty }
    var hardwareKeyboardAttached: Bool { GCKeyboard.coalesced != nil }

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        let names: [(Notification.Name, (PointerInputController, Notification) -> Void)] = [
            (.GCMouseDidConnect, { ctrl, note in
                if let mouse = note.object as? GCMouse { ctrl.attach(mouse) }
            }),
            (.GCMouseDidDisconnect, { ctrl, note in
                if let mouse = note.object as? GCMouse { ctrl.detach(mouse) }
            }),
            (.GCKeyboardDidConnect, { ctrl, _ in ctrl.onKeyboardChanged?(true) }),
            (.GCKeyboardDidDisconnect, { ctrl, _ in ctrl.onKeyboardChanged?(false) }),
        ]
        for (name, handler) in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self = self else { return }
                handler(self, note)
            })
        }
        if let mouse = GCMouse.current { attach(mouse) }
        onKeyboardChanged?(hardwareKeyboardAttached)
    }

    func stop() {
        guard started else { return }
        started = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        for mouse in mice.values { detachHandlers(mouse) }
        mice = [:]
    }

    private func attach(_ mouse: GCMouse) {
        let key = ObjectIdentifier(mouse)
        guard mice[key] == nil else { return }
        mice[key] = mouse
        if let input = mouse.mouseInput {
            input.mouseMovedHandler = { [weak self] _, dx, dy in
                self?.onMove?(Double(dx), Double(dy))
            }
            input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.onButton?(.left, pressed)
            }
            input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.onButton?(.right, pressed)
            }
            input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in
                self?.onButton?(.middle, pressed)
            }
            input.scroll.valueChangedHandler = { [weak self] _, dx, dy in
                self?.onScroll?(Double(dx), Double(dy))
            }
        }
        onPointerAttachedChanged?(true)
    }

    private func detach(_ mouse: GCMouse) {
        let key = ObjectIdentifier(mouse)
        guard mice.removeValue(forKey: key) != nil else { return }
        detachHandlers(mouse)
        onPointerAttachedChanged?(!mice.isEmpty)
    }

    private func detachHandlers(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = nil
        input.leftButton.pressedChangedHandler = nil
        input.rightButton?.pressedChangedHandler = nil
        input.middleButton?.pressedChangedHandler = nil
        input.scroll.valueChangedHandler = nil
    }
}
