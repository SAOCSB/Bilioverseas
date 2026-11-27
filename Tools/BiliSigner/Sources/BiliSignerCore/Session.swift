import Foundation
import CoreGraphics
import IOKit.pwr_mgt

/// What the Mac's login session is doing right now: the part of the world that decides whether Xcode's account may
/// be touched. Xcode keeps the account's credentials where they cannot be read while the screen is locked, and a
/// read that fails then makes it forget the account.
public struct SessionState: Equatable {
    /// The lock screen is up, or this is not the session at the screen (fast user switching).
    public var locked: Bool
    public var displayAsleep: Bool
    /// Since the last key press or pointer movement.
    public var idleSeconds: Double
    /// The app's own answer to "can protected data be read" (`NSApplication.isProtectedDataAvailable`); nil when
    /// there is no app to ask (the command-line tool).
    public var protectedDataAvailable: Bool?

    public init(locked: Bool, displayAsleep: Bool = false, idleSeconds: Double = 0, protectedDataAvailable: Bool? = nil) {
        self.locked = locked
        self.displayAsleep = displayAsleep
        self.idleSeconds = idleSeconds
        self.protectedDataAvailable = protectedDataAvailable
    }

    /// Xcode's account can be read: unlocked, by every way of asking.
    public var accountReadable: Bool { !locked && protectedDataAvailable != false }

    /// Somebody is at the Mac: unlocked, the display on, and input within `seconds`.
    public func userPresent(within seconds: Double) -> Bool {
        accountReadable && !displayAsleep && idleSeconds <= seconds
    }
}

public protocol SessionProbing: AnyObject {
    func state() -> SessionState
}

public final class SystemSession: SessionProbing {
    /// Set by the app (`NSApplication.shared.isProtectedDataAvailable`, on the main thread).
    public var protectedData: (() -> Bool)?

    public init() {}

    public func state() -> SessionState {
        // Cannot tell: as good as locked.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return SessionState(locked: true, displayAsleep: true, idleSeconds: .infinity, protectedDataAvailable: false)
        }
        let lockScreen = Self.flag(session["CGSSessionScreenIsLocked"])
        let onConsole = Self.flag(session["kCGSSessionOnConsoleKey"])
        let anyInput = CGEventType(rawValue: ~0) ?? .null
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        return SessionState(locked: lockScreen || !onConsole,
                            displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
                            idleSeconds: idle,
                            protectedDataAvailable: protectedData?())
    }

    private static func flag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        return false
    }
}

/// Keeps the Mac, or its display, from going to sleep by idleness for as long as the returned closure is not called.
public protocol WakeHolding: AnyObject {
    /// `display`: also the display (which on a Mac that locks with its display is what keeps the screen unlocked).
    func hold(display: Bool, reason: String) -> () -> Void
}

public final class SystemWake: WakeHolding {
    public init() {}

    public func hold(display: Bool, reason: String) -> () -> Void {
        var assertion: IOPMAssertionID = 0
        let type = display ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
        let made = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                               reason as CFString, &assertion)
        guard made == kIOReturnSuccess else { return {} }
        let lock = NSLock()
        var released = false
        return {
            lock.lock(); defer { lock.unlock() }
            guard !released else { return }
            released = true
            IOPMAssertionRelease(assertion)
        }
    }
}
