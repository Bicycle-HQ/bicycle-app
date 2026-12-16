/// The hardware adapter calls `cancel` whenever another key is pressed; only the final release activates.
public struct CallHotkeyClassifier: Sendable, Equatable {
    private var pressedKeys: Set<Int> = []
    private var isStandalone = false

    public init() {}

    public mutating func keyDown(keyCode: Int, hasOtherModifiers: Bool = false,
                                 hasOtherKeys: Bool = false) {
        if pressedKeys.isEmpty { isStandalone = !hasOtherModifiers && !hasOtherKeys }
        pressedKeys.insert(keyCode)
        if pressedKeys.count > 1 || hasOtherModifiers || hasOtherKeys { cancel() }
    }

    public mutating func keyUp(keyCode: Int) -> Bool {
        guard pressedKeys.remove(keyCode) != nil else { return false }
        guard pressedKeys.isEmpty else { return false }
        defer { isStandalone = false }
        return isStandalone
    }

    public mutating func cancel() { isStandalone = false }

    public func isHolding(keyCode: Int) -> Bool { pressedKeys.contains(keyCode) }

    public var isHoldingAny: Bool { !pressedKeys.isEmpty }

    public var isArmed: Bool { isStandalone }

    public mutating func reset() {
        pressedKeys.removeAll()
        isStandalone = false
    }
}
