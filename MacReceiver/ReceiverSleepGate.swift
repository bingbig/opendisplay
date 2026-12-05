import Foundation

/// Pure state machine coordinating macOS screen lock, display sleep, and system
/// sleep on `MacReceiver` so the receiver announces `sleeping` as soon as the
/// display becomes unusable and stays dormant until the screen is actually
/// unlocked and awake.
struct ReceiverSleepGate: Equatable {
    enum Action: Equatable {
        case enterSleep
        case ensureListening
    }

    private(set) var screenLocked = false
    private(set) var displayAsleep = false
    private(set) var systemAsleep = false
    private(set) var asleep = false

    mutating func handleScreenLocked() -> Action? {
        screenLocked = true
        return transitionToSleepIfNeeded()
    }

    mutating func handleScreenUnlocked() -> Action {
        screenLocked = false
        displayAsleep = false
        systemAsleep = false
        asleep = false
        return .ensureListening
    }

    mutating func handleScreensDidSleep() -> Action? {
        displayAsleep = true
        return transitionToSleepIfNeeded()
    }

    mutating func handleScreensDidWake(isSystemScreenLocked: Bool) -> Action? {
        displayAsleep = false
        systemAsleep = false
        if isSystemScreenLocked {
            screenLocked = true
            return transitionToSleepIfNeeded()
        }
        screenLocked = false
        return wakeIfReady()
    }

    mutating func handleSystemWillSleep() -> Action? {
        systemAsleep = true
        return transitionToSleepIfNeeded()
    }

    mutating func handleSystemDidWake(isSystemScreenLocked: Bool,
                                      displayAsleepNow: Bool) -> Action? {
        systemAsleep = false
        displayAsleep = displayAsleepNow
        if isSystemScreenLocked {
            screenLocked = true
            return transitionToSleepIfNeeded()
        }
        screenLocked = false
        return wakeIfReady()
    }

    private mutating func transitionToSleepIfNeeded() -> Action? {
        guard !asleep else { return nil }
        asleep = true
        return .enterSleep
    }

    private mutating func wakeIfReady() -> Action? {
        guard !screenLocked, !displayAsleep, !systemAsleep else { return nil }
        let wasAsleep = asleep
        asleep = false
        return wasAsleep ? .ensureListening : nil
    }
}
