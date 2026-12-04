// Host display brightness control for the Mac receiver (PROTOCOL.md 6.11).
// Uses macOS DisplayServices.framework (works on both Intel and Apple Silicon
// iMacs/MacBooks) with an IOKit IODisplayConnect fallback for older Intel Macs.
// Returns nil when the active panel does not support software brightness
// control (e.g. non-Apple external displays), hiding the sender slider cleanly.

import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.graphics

final class DisplayBrightnessController {
    /// Fired on an internal serial queue when local display brightness changes.
    var onStateChanged: ((DisplayControlState) -> Void)?

    private typealias CanChangeFn = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private struct DisplayServicesAPI {
        let handle: UnsafeMutableRawPointer
        let canChange: CanChangeFn?
        let getBrightness: GetBrightnessFn
        let setBrightness: SetBrightnessFn

        static func load() -> DisplayServicesAPI? {
            let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
            guard let handle = dlopen(path, RTLD_LAZY) else { return nil }
            guard let getSym = dlsym(handle, "DisplayServicesGetBrightness"),
                  let setSym = dlsym(handle, "DisplayServicesSetBrightness") else {
                dlclose(handle)
                return nil
            }
            let canSym = dlsym(handle, "DisplayServicesCanChangeBrightness")
            return DisplayServicesAPI(
                handle: handle,
                canChange: canSym.map { unsafeBitCast($0, to: CanChangeFn.self) },
                getBrightness: unsafeBitCast(getSym, to: GetBrightnessFn.self),
                setBrightness: unsafeBitCast(setSym, to: SetBrightnessFn.self)
            )
        }
    }

    private let queue = DispatchQueue(label: "receiver.display.brightness")
    private let api: DisplayServicesAPI?
    private var pollTimer: DispatchSourceTimer?
    private var lastNotified: DisplayControlState?

    init() {
        self.api = DisplayServicesAPI.load()
    }

    deinit {
        stop()
        if let handle = api?.handle {
            dlclose(handle)
        }
    }

    func start() {
        queue.sync {
            guard pollTimer == nil else { return }
            lastNotified = readBrightnessLocked()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
            timer.setEventHandler { [weak self] in
                guard let self, let current = self.readBrightnessLocked() else { return }
                if let last = self.lastNotified, Self.statesEffectivelyEqual(last, current) {
                    return
                }
                self.lastNotified = current
                self.onStateChanged?(current)
            }
            timer.resume()
            pollTimer = timer
        }
    }

    func stop() {
        queue.sync {
            pollTimer?.cancel()
            pollTimer = nil
            lastNotified = nil
        }
    }

    /// Current brightness of the primary panel, or nil if unsupported.
    func currentState() -> DisplayControlState? {
        queue.sync {
            readBrightnessLocked()
        }
    }

    /// Apply a remote brightness level (`0.0...1.0`) and return the resulting state.
    func apply(brightness: Double) -> DisplayControlState? {
        queue.sync {
            let clamped = DisplayControlState.clampBrightness(brightness)
            guard setBrightnessLocked(Float(clamped)) else { return nil }
            let updated = readBrightnessLocked() ?? DisplayControlState(brightness: clamped)
            lastNotified = updated
            return updated
        }
    }

    static func statesEffectivelyEqual(_ lhs: DisplayControlState, _ rhs: DisplayControlState) -> Bool {
        abs(lhs.brightness - rhs.brightness) < 0.008
    }

    // MARK: - DisplayServices + IOKit helpers (run on `queue`)

    private func targetDisplayID() -> CGDirectDisplayID {
        CGMainDisplayID()
    }

    private func readBrightnessLocked() -> DisplayControlState? {
        let displayID = targetDisplayID()
        if let api {
            if let canChange = api.canChange, !canChange(displayID) {
                // Fall through to IOKit in case an older Intel panel only responds there.
            } else {
                var value: Float = 0
                if api.getBrightness(displayID, &value) == 0, value.isFinite {
                    return DisplayControlState(brightness: Double(value))
                }
            }
        }
        if let value = Self.getIOKitBrightness() {
            return DisplayControlState(brightness: Double(value))
        }
        return nil
    }

    private func setBrightnessLocked(_ value: Float) -> Bool {
        let displayID = targetDisplayID()
        if let api {
            let allowed = api.canChange?(displayID) ?? true
            if allowed, api.setBrightness(displayID, value) == 0 {
                return true
            }
        }
        return Self.setIOKitBrightness(value)
    }

    private static func getIOKitBrightness() -> Float? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IODisplayConnect"),
                                           &iterator) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            var level: Float = 0
            if IODisplayGetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, &level) == kIOReturnSuccess,
               level.isFinite {
                return level
            }
        }
        return nil
    }

    private static func setIOKitBrightness(_ value: Float) -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IODisplayConnect"),
                                           &iterator) == kIOReturnSuccess else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        var applied = false
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            if IODisplaySetFloatParameter(service, 0, kIODisplayBrightnessKey as CFString, value) == kIOReturnSuccess {
                applied = true
            }
        }
        return applied
    }
}
