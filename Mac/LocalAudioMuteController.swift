// Local speaker mute management while system audio is actively streaming to a
// receiver Mac. ScreenCaptureKit taps system audio upstream of physical output
// mute, so muting the local output device prevents acoustic echo between the
// two Macs while keeping the streamed audio at full level.

import AppKit
import CoreAudio
import Foundation

@MainActor
final class LocalAudioMuteController {
    static let shared = LocalAudioMuteController()

    private struct MutedState {
        let deviceID: AudioDeviceID
        let elements: [AudioObjectPropertyElement]
    }

    private var activeSessionIDs: Set<String> = []
    private var muteEnabled: Bool = true
    private var mutedByUs: MutedState?
    private var terminationObserver: NSObjectProtocol?

    private init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restoreIfNeeded()
            }
        }
    }

    func setMuteEnabled(_ enabled: Bool) {
        guard muteEnabled != enabled else { return }
        muteEnabled = enabled
        reconcile()
    }

    func setSessionAudioActive(sessionID: String, active: Bool) {
        if active {
            activeSessionIDs.insert(sessionID)
        } else {
            activeSessionIDs.remove(sessionID)
        }
        reconcile()
    }

    func removeSession(sessionID: String) {
        if activeSessionIDs.remove(sessionID) != nil {
            reconcile()
        }
    }

    func restoreIfNeeded() {
        guard let state = mutedByUs else { return }
        mutedByUs = nil
        for element in state.elements {
            _ = Self.setMute(0, deviceID: state.deviceID, element: element)
        }
        Log.info("local speakers unmuted (restored device \(state.deviceID))")
    }

    private func reconcile() {
        let shouldMute = muteEnabled && !activeSessionIDs.isEmpty
        if shouldMute {
            guard mutedByUs == nil else { return }
            if let state = Self.muteDefaultOutputIfUnmuted() {
                mutedByUs = state
                Log.info("local speakers muted while streaming audio (device \(state.deviceID))")
            }
        } else {
            restoreIfNeeded()
        }
    }

    // MARK: - CoreAudio HAL helpers

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func muteDefaultOutputIfUnmuted() -> MutedState? {
        guard let deviceID = defaultOutputDevice() else { return nil }
        let candidates: [AudioObjectPropertyElement] = [
            kAudioObjectPropertyElementMain, 1, 2
        ]
        var newlyMuted: [AudioObjectPropertyElement] = []
        for element in candidates {
            guard isMuteSettable(deviceID: deviceID, element: element),
                  let current = getMute(deviceID: deviceID, element: element) else {
                continue
            }
            if current == 0, setMute(1, deviceID: deviceID, element: element) {
                newlyMuted.append(element)
            }
            // If master element is supported, no need to touch per-channel elements.
            if element == kAudioObjectPropertyElementMain { break }
        }
        guard !newlyMuted.isEmpty else { return nil }
        return MutedState(deviceID: deviceID, elements: newlyMuted)
    }

    private static func isMuteSettable(deviceID: AudioDeviceID,
                                       element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else {
            return false
        }
        return settable.boolValue
    }

    private static func getMute(deviceID: AudioDeviceID,
                                element: AudioObjectPropertyElement) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func setMute(_ value: UInt32,
                                deviceID: AudioDeviceID,
                                element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        var mutableValue = value
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mutableValue) == noErr
    }
}
