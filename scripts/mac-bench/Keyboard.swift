
// Included only in the offscreen test copy. Deliver AppKit key events to
// the registered local monitor without posting to the system event queue.
private var testHasKeys = false
private var monitor: ((NSEvent) -> NSEvent?)?
private func recordKeyMonitor(_ handler: @escaping (NSEvent) -> NSEvent?) -> Any? {
    monitor = handler
    return NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler)
}

extension Controller {
    func checkHandoff() throws {
        func key(_ window: NSWindow, _ c: Character) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: String(c), charactersIgnoringModifiers: String(c),
                             isARepeat: false, keyCode: c == " " ? 49 : 0)!
        }
        for text in ["Ch", "Check total 12"] {
            decodeThenShow(home.appendingPathComponent("fixture.png"))
            pump { self.icon != nil }
            let keys = text.map { key(icon!, $0) }
            testHasKeys = true
            for event in keys { precondition(monitor!(event) == nil) }
            precondition(field?.string == text)
            let unrelated = Self.panelShell().0
            let foreign = key(unrelated, "x")
            precondition(monitor!(foreign) === foreign)
            testHasKeys = false
            let unfocused = key(retiredIcon!, "y")
            precondition(monitor!(unfocused) === unfocused && field?.string == text)
            dismiss()
        }
    }
}
