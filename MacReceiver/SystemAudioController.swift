// Host system audio volume and mute control for the Mac receiver
// (PROTOCOL.md 6.9). Reads and updates the receiving Mac's default output
// device via CoreAudio HAL, listens for local volume/mute/device changes so
// the sender UI stays in sync, and falls back to software gain on output
// devices (such as HDMI/DisplayPort monitors) that do not expose hardware
// volume controls.

import AudioToolbox
import CoreAudio
import Foundation

final class SystemAudioController {
    /// Fired on an internal serial queue when the host's output volume or mute
    /// state changes locally (or after switching output devices).
    var onStateChanged: ((AudioControlState) -> Void)?

    /// Fallback gain hook used only when the active output hardware does not
    /// expose settable CoreAudio volume/mute controls.
    var onSoftwareGainChange: ((_ volume: Float, _ muted: Bool) -> Void)?

    private let queue = DispatchQueue(label: "receiver.system.audio")
    private var started = false
    private var observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var systemListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerAddresses: [AudioObjectPropertyAddress] = []
    private var softwareVolume: Double = 1.0
    private var softwareMuted: Bool = false
    private var lastNotified: AudioControlState?

    deinit {
        stop()
    }

    func start() {
        queue.sync {
            guard !started else { return }
            started = true
            installSystemDeviceListenerLocked()
            attachToDefaultOutputLocked()
        }
    }

    func stop() {
        queue.sync {
            guard started else { return }
            started = false
            detachDeviceListenersLocked()
            removeSystemDeviceListenerLocked()
            lastNotified = nil
        }
    }

    /// Snapshot the current volume/mute state of the receiver's default output.
    func currentState() -> AudioControlState {
        queue.sync {
            readCurrentStateLocked()
        }
    }

    /// Apply a remote volume and/or mute change and return the resulting state.
    func apply(volume: Double?, muted: Bool?) -> AudioControlState {
        queue.sync {
            let deviceID = Self.defaultOutputDevice()
            let hardwareVol = deviceID.map { Self.hasSettableVolume(deviceID: $0) } ?? false
            let hardwareMute = deviceID.map { Self.hasSettableMute(deviceID: $0) } ?? false

            if let rawVolume = volume {
                let clamped = AudioControlState.clampVolume(rawVolume)
                if let deviceID, hardwareVol {
                    _ = Self.setHardwareVolume(Float32(clamped), deviceID: deviceID)
                    softwareVolume = 1.0
                } else {
                    softwareVolume = clamped
                }
            }

            if let muted {
                if let deviceID, hardwareMute {
                    _ = Self.setHardwareMute(muted, deviceID: deviceID)
                    softwareMuted = false
                } else {
                    softwareMuted = muted
                }
            }

            // Keep AVAudioEngine at unity gain whenever hardware owns volume
            // and mute so we never double-attenuate.
            let swVol: Float = hardwareVol ? 1.0 : Float(softwareVolume)
            let swMute: Bool = hardwareMute ? false : softwareMuted
            onSoftwareGainChange?(swVol, swMute)

            let updated = readCurrentStateLocked()
            lastNotified = updated
            return updated
        }
    }

    /// Quantized equality check so minor CoreAudio float rounding jitter does
    /// not echo redundant state messages across the wire.
    static func statesEffectivelyEqual(_ lhs: AudioControlState, _ rhs: AudioControlState) -> Bool {
        lhs.muted == rhs.muted && abs(lhs.volume - rhs.volume) < 0.005
    }

    // MARK: - Listeners (must run on `queue`)

    private func installSystemDeviceListenerLocked() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.started else { return }
            self.attachToDefaultOutputLocked()
            self.notifyIfChangedLocked()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        if status == noErr {
            systemListenerBlock = block
        }
    }

    private func removeSystemDeviceListenerLocked() {
        guard let block = systemListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        systemListenerBlock = nil
    }

    private func attachToDefaultOutputLocked() {
        let newDevice = Self.defaultOutputDevice() ?? AudioDeviceID(kAudioObjectUnknown)
        guard newDevice != observedDeviceID else { return }
        detachDeviceListenersLocked()
        guard newDevice != AudioDeviceID(kAudioObjectUnknown) else { return }

        observedDeviceID = newDevice
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.started else { return }
            self.notifyIfChangedLocked()
        }
        let candidates: [AudioObjectPropertyAddress] = [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 1),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 2),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 1),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: 2),
        ]

        var installed: [AudioObjectPropertyAddress] = []
        for var addr in candidates {
            guard AudioObjectHasProperty(newDevice, &addr) else { continue }
            if AudioObjectAddPropertyListenerBlock(newDevice, &addr, queue, block) == noErr {
                installed.append(addr)
            }
        }
        deviceListenerBlock = block
        deviceListenerAddresses = installed

        // Reconcile software fallback gain when switching between hardware- and
        // non-hardware-volume output devices.
        let swVol: Float = Self.hasSettableVolume(deviceID: newDevice) ? 1.0 : Float(softwareVolume)
        let swMute: Bool = Self.hasSettableMute(deviceID: newDevice) ? false : softwareMuted
        onSoftwareGainChange?(swVol, swMute)
    }

    private func detachDeviceListenersLocked() {
        guard observedDeviceID != AudioDeviceID(kAudioObjectUnknown),
              let block = deviceListenerBlock else {
            observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
            deviceListenerBlock = nil
            deviceListenerAddresses = []
            return
        }
        for var addr in deviceListenerAddresses {
            AudioObjectRemovePropertyListenerBlock(observedDeviceID, &addr, queue, block)
        }
        observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        deviceListenerBlock = nil
        deviceListenerAddresses = []
    }

    private func notifyIfChangedLocked() {
        let state = readCurrentStateLocked()
        if let last = lastNotified, Self.statesEffectivelyEqual(last, state) {
            return
        }
        lastNotified = state
        onStateChanged?(state)
    }

    private func readCurrentStateLocked() -> AudioControlState {
        guard let deviceID = Self.defaultOutputDevice() else {
            return AudioControlState(volume: softwareVolume, muted: softwareMuted)
        }
        let volume = Self.getHardwareVolume(deviceID: deviceID).map(Double.init) ?? softwareVolume
        let muted = Self.getHardwareMute(deviceID: deviceID) ?? softwareMuted
        return AudioControlState(volume: volume, muted: muted)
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

    private static func isPropertySettable(deviceID: AudioDeviceID,
                                           selector: AudioObjectPropertySelector,
                                           element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else {
            return false
        }
        return settable.boolValue
    }

    private static func hasSettableVolume(deviceID: AudioDeviceID) -> Bool {
        if isPropertySettable(deviceID: deviceID,
                              selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                              element: kAudioObjectPropertyElementMain) {
            return true
        }
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            if isPropertySettable(deviceID: deviceID,
                                  selector: kAudioDevicePropertyVolumeScalar,
                                  element: element) {
                return true
            }
        }
        return false
    }

    private static func getHardwareVolume(deviceID: AudioDeviceID) -> Float32? {
        if let v = getFloat32(deviceID: deviceID,
                              selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                              element: kAudioObjectPropertyElementMain) {
            return v
        }
        if let v = getFloat32(deviceID: deviceID,
                              selector: kAudioDevicePropertyVolumeScalar,
                              element: kAudioObjectPropertyElementMain) {
            return v
        }
        let channels = [1, 2].compactMap {
            getFloat32(deviceID: deviceID,
                       selector: kAudioDevicePropertyVolumeScalar,
                       element: AudioObjectPropertyElement($0))
        }
        guard !channels.isEmpty else { return nil }
        return channels.reduce(0, +) / Float32(channels.count)
    }

    private static func setHardwareVolume(_ value: Float32, deviceID: AudioDeviceID) -> Bool {
        if isPropertySettable(deviceID: deviceID,
                              selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                              element: kAudioObjectPropertyElementMain),
           setFloat32(value, deviceID: deviceID,
                      selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                      element: kAudioObjectPropertyElementMain) {
            return true
        }
        if isPropertySettable(deviceID: deviceID,
                              selector: kAudioDevicePropertyVolumeScalar,
                              element: kAudioObjectPropertyElementMain),
           setFloat32(value, deviceID: deviceID,
                      selector: kAudioDevicePropertyVolumeScalar,
                      element: kAudioObjectPropertyElementMain) {
            return true
        }
        var applied = false
        for element: AudioObjectPropertyElement in [1, 2] {
            if isPropertySettable(deviceID: deviceID,
                                  selector: kAudioDevicePropertyVolumeScalar,
                                  element: element),
               setFloat32(value, deviceID: deviceID,
                          selector: kAudioDevicePropertyVolumeScalar,
                          element: element) {
                applied = true
            }
        }
        return applied
    }

    private static func hasSettableMute(deviceID: AudioDeviceID) -> Bool {
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            if isPropertySettable(deviceID: deviceID,
                                  selector: kAudioDevicePropertyMute,
                                  element: element) {
                return true
            }
        }
        return false
    }

    private static func getHardwareMute(deviceID: AudioDeviceID) -> Bool? {
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr {
                return value != 0
            }
        }
        return nil
    }

    private static func setHardwareMute(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        let raw: UInt32 = muted ? 1 : 0
        var applied = false
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            guard isPropertySettable(deviceID: deviceID,
                                     selector: kAudioDevicePropertyMute,
                                     element: element) else { continue }
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element)
            var mutableValue = raw
            let size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mutableValue) == noErr {
                applied = true
                if element == kAudioObjectPropertyElementMain { break }
            }
        }
        return applied
    }

    private static func getFloat32(deviceID: AudioDeviceID,
                                   selector: AudioObjectPropertySelector,
                                   element: AudioObjectPropertyElement) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func setFloat32(_ value: Float32,
                                   deviceID: AudioDeviceID,
                                   selector: AudioObjectPropertySelector,
                                   element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element)
        var mutableValue = value
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &mutableValue) == noErr
    }
}
