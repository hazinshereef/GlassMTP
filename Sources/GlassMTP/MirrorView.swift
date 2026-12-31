import SwiftUI

struct MirrorView: NSViewRepresentable {
    let mirror: Mirror
    /// So that the view hears about a new size, for example when the phone turns.
    let size: CGSize

    func makeNSView(context: Context) -> MirrorSurface { MirrorSurface(mirror: mirror) }
    func updateNSView(_ view: MirrorSurface, context: Context) { view.pictureChanged(to: size) }
    static func dismantleNSView(_ view: MirrorSurface, coordinator: ()) { view.close() }
}

/// The phone's picture. Passes on what the mouse and keyboard do to it.
final class MirrorSurface: NSView, @MainActor NSTextInputClient {
    private let mirror: Mirror
    private let send: (MirrorInput) -> Void
    private var video: CGSize
    private var finger: MirrorPoint?
    private var held: [UInt16: Int32] = [:]
    private var composing = ""
    private var watcher: Any?

    /// Input that has to wait until the phone has pasted the text before it.
    private var waiting: [MirrorInput] = []
    private var release: Task<Void, Never>?
    private let pasteTime: Duration

    private enum Key {
        static let enter: Int32 = 66, delete: Int32 = 67, a: Int32 = 29, z: Int32 = 54
        static let shift: Int32 = 0x41, control: Int32 = 0x3000
        /// Mac key codes and Android's.
        static let codes: [UInt16: Int32] = [36: enter, 76: enter, 51: delete, 117: 112, 48: 61, 123: 21, 124: 22, 125: 20, 126: 19, 115: 122, 119: 123, 116: 92, 121: 93]
    }

    init(mirror: Mirror, pasteTime: Duration = .milliseconds(120), send: ((MirrorInput) -> Void)? = nil) {
        (self.mirror, self.pasteTime, self.send, video) = (mirror, pasteTime, send ?? { mirror.send($0) }, mirror.size)
        super.init(frame: .zero)
        layer = CALayer()
        wantsLayer = true
        layer?.addSublayer(mirror.layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Phone screen")
        mirror.onClipboard = { [weak self] text in
            guard self?.mirror.hasKeyboard == true else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mirror.layer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let watcher { NSEvent.removeMonitor(watcher) }
        watcher = nil
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowLeft), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowCame), name: NSWindow.didBecomeKeyNotification, object: window)
        // SwiftUI leaves the keyboard here when something else is clicked.
        watcher = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, event.window === self.window, self.window?.firstResponder === self, !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                self.window?.makeFirstResponder(nil)
            }
            return event
        }
    }

    func close() {
        letGo()
        if let watcher { NSEvent.removeMonitor(watcher) }
        watcher = nil
        mirror.onClipboard = nil
    }

    // MARK: Order

    /// The phone pastes whatever its clipboard holds by then, so the next input has to wait for it.
    private func post(_ input: MirrorInput) {
        if release != nil {
            if case .setClipboard(let more, true)? = Self.asPaste(input), case .setClipboard(let text, true)? = waiting.last {
                waiting[waiting.count - 1] = .setClipboard(text + more, paste: true)
            } else { waiting.append(input) }
            return
        }
        send(input)
        if case .setClipboard(_, true) = input {
            release = Task { [weak self, pasteTime] in
                try? await Task.sleep(for: pasteTime)
                guard let self, !Task.isCancelled else { return }
                release = nil
                let next = waiting
                waiting = []
                next.forEach(post)
            }
        }
    }

    private static func asPaste(_ input: MirrorInput) -> MirrorInput? {
        switch input {
        case .text(let text), .setClipboard(let text, true): .setClipboard(text, paste: true)
        default: nil
        }
    }

    // MARK: Mouse

    private func place(_ event: NSEvent, clamped: Bool = false) -> MirrorPoint? {
        MirrorPoint(click: convert(event.locationInWindow, from: nil), in: bounds.size, video: video, clamped: clamped)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let point = place(event) else { return }
        finger = point
        post(.touch(.down, at: point))
    }

    override func mouseDragged(with event: NSEvent) {
        guard finger != nil, let point = place(event, clamped: true), point != finger else { return }
        finger = point
        post(.touch(.move, at: point))
    }

    override func mouseUp(with event: NSEvent) {
        guard finger != nil, let point = place(event, clamped: true) else { return }
        finger = nil
        post(.touch(.up, at: point))
    }

    override func rightMouseDown(with event: NSEvent) { goBack() }

    private func goBack() {
        post(.back(isDown: true))
        post(.back(isDown: false))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let point = place(event) else { return }
        // Android moves by 64 dp for each step, and phones are about 411 dp wide.
        let frame = MirrorPoint.frame(of: video, in: bounds.size)
        let step = event.hasPreciseScrollingDeltas ? min(frame.width, frame.height) * 64 / 411 : 1
        let x = Float(event.scrollingDeltaX / step), y = Float(event.scrollingDeltaY / step)
        if x != 0 || y != 0 { post(.scroll(at: point, x: x, y: y)) }
    }

    func pictureChanged(to size: CGSize) {
        guard size != video else { return }
        // The phone ignores places in the old picture, so the finger is lifted in the new one.
        if let old = finger, video.width > 0, video.height > 0 {
            finger = nil
            let place = CGPoint(x: Double(old.x) / video.width * size.width, y: Double(old.y) / video.height * size.height)
            if let point = MirrorPoint(click: place, in: size, video: size, clamped: true) { post(.touch(.up, at: point)) }
        }
        video = size
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        mirror.hasKeyboard = window?.isKeyWindow ?? true
        return true
    }

    override func resignFirstResponder() -> Bool {
        letGo()
        return true
    }

    @objc private func windowLeft() { letGo() }
    @objc private func windowCame() { if window?.firstResponder === self { mirror.hasKeyboard = true } }

    /// Lifts everything that is held down.
    private func letGo() {
        mirror.hasKeyboard = false
        if let finger { post(.touch(.up, at: finger)) }
        finger = nil
        held.values.forEach { post(.key(isDown: false, code: $0)) }
        held = [:]
        unmarkText()
        inputContext?.discardMarkedText()
    }

    override func keyDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.command) else { return }
        if hasMarkedText() { return interpretKeyEvents([event]) }
        if event.keyCode == 53 { return event.isARepeat ? () : goBack() }
        guard let code = Key.codes[event.keyCode] else { return interpretKeyEvents([event]) }
        let repeats: Int32 = event.isARepeat ? 1 : 0
        held[event.keyCode] = code
        post(.key(isDown: true, code: code, repeats: repeats, meta: event.modifierFlags.contains(.shift) ? Key.shift : 0))
    }

    override func keyUp(with event: NSEvent) {
        if let code = held.removeValue(forKey: event.keyCode) { post(.key(isDown: false, code: code)) }
    }

    /// Only these belong to the phone. All other shortcuts stay with the Mac.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard mirror.hasKeyboard, window == nil || window?.firstResponder === self else { return false }
        switch (event.modifierFlags.intersection([.command, .shift, .option, .control]), event.characters?.lowercased()) {
        case (.command, "c"): copy(nil)
        case (.command, "x"): cut(nil)
        case (.command, "v"): paste(nil)
        case (.command, "a"): selectAll(nil)
        case (.command, "z"): press(Key.z, Key.control)
        case ([.command, .shift], "z"): press(Key.z, Key.control | Key.shift)
        default: return false
        }
        return true
    }

    private func press(_ code: Int32, _ meta: Int32) {
        post(.key(isDown: true, code: code, meta: meta))
        post(.key(isDown: false, code: code, meta: meta))
    }

    @objc func copy(_ sender: Any?) { post(.askClipboard(.copy)) }
    @objc func cut(_ sender: Any?) { post(.askClipboard(.cut)) }
    @objc func paste(_ sender: Any?) { if let text = NSPasteboard.general.string(forType: .string) { post(.setClipboard(text, paste: true)) } }
    override func selectAll(_ sender: Any?) { press(Key.a, Key.control) }

    // MARK: Text, in any keyboard layout

    func insertText(_ string: Any, replacementRange: NSRange) {
        composing = ""
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        guard !text.isEmpty else { return }
        // The phone can only type plain letters by itself.
        let isPlain = text.utf8.count <= MirrorInput.mostText && text.utf8.allSatisfy { (0x20..<0x7F).contains($0) }
        post(isPlain ? .text(text) : .setClipboard(text, paste: true))
    }

    override func doCommand(by selector: Selector) {}
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) { composing = (string as? NSAttributedString)?.string ?? string as? String ?? "" }
    func unmarkText() { composing = "" }
    func hasMarkedText() -> Bool { !composing.isEmpty }
    func markedRange() -> NSRange { composing.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: composing.utf16.count) }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        window?.convertToScreen(convert(NSRect(x: bounds.midX, y: bounds.maxY - 40, width: 1, height: 20), to: nil)) ?? .zero
    }
}
