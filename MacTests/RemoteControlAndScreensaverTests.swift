import AVFoundation
import Foundation
import Network
import XCTest

final class RemoteControlAndScreensaverTests: XCTestCase {
    // MARK: - Protocol & PhoneInfo

    func testPhoneInfoDecodesAudioControlAndToleratesMalformedPayload() throws {
        let withoutControl = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2}"#.utf8))
        XCTAssertNil(withoutControl.audioControlState)

        let withControl = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"audioControl":{"volume":0.42,"muted":true}}"#.utf8))
        XCTAssertEqual(withControl.audioControlState, AudioControlState(volume: 0.42, muted: true))

        // Out-of-range volume clamps safely; malformed audioControl never fails hello decode.
        let clamped = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"audioControl":{"volume":1.8,"muted":false}}"#.utf8))
        XCTAssertEqual(clamped.audioControlState, AudioControlState(volume: 1.0, muted: false))

        let malformed = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"audioControl":{"volume":"loud","muted":123}}"#.utf8))
        XCTAssertNil(malformed.audioControlState)
    }

    func testPhoneInfoDecodesDisplayControlAndLaunchAtLoginRoundTrip() throws {
        let withBrightness = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"displayControl":{"brightness":0.68}}"#.utf8))
        XCTAssertEqual(withBrightness.displayControlState, DisplayControlState(brightness: 0.68))

        let clamped = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"displayControl":{"brightness":2.5}}"#.utf8))
        XCTAssertEqual(clamped.displayControlState, DisplayControlState(brightness: 1.0))

        let malformed = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"displayControl":{"brightness":"bright"}}"#.utf8))
        XCTAssertNil(malformed.displayControlState)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("od-launch-agent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let login = LaunchAtLoginController(
            label: "com.example.opendisplay.test",
            appBundlePath: "/Applications/OpenDisplay Receiver Dev.app",
            launchAgentsDirectory: tmpDir)
        XCTAssertFalse(login.isEnabled)
        XCTAssertTrue(login.setEnabled(true))
        XCTAssertTrue(login.isEnabled)
        let plistData = try Data(contentsOf: login.plistURL)
        let parsed = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(parsed["Label"] as? String, "com.example.opendisplay.test")
        XCTAssertEqual(parsed["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(parsed["ProgramArguments"] as? [String],
                       ["/usr/bin/open", "-a", "/Applications/OpenDisplay Receiver Dev.app"])
        XCTAssertTrue(login.setEnabled(false))
        XCTAssertFalse(login.isEnabled)
    }

    func testAudioControlStateClampingAndEffectiveEquality() {
        XCTAssertEqual(AudioControlState.clampVolume(-0.2), 0.0)
        XCTAssertEqual(AudioControlState.clampVolume(1.5), 1.0)
        XCTAssertEqual(AudioControlState.clampVolume(.nan), 0.0)
        XCTAssertEqual(AudioControlState.clampVolume(0.75), 0.75)

        let a = AudioControlState(volume: 0.500, muted: false)
        let b = AudioControlState(volume: 0.502, muted: false)
        let c = AudioControlState(volume: 0.520, muted: false)
        let d = AudioControlState(volume: 0.500, muted: true)
        XCTAssertTrue(SystemAudioController.statesEffectivelyEqual(a, b))
        XCTAssertFalse(SystemAudioController.statesEffectivelyEqual(a, c))
        XCTAssertFalse(SystemAudioController.statesEffectivelyEqual(a, d))
    }

    // MARK: - Screensaver orbit math

    func testScreensaverOrbitStaysInBoundsAndDriftsContinuously() {
        let container = CGSize(width: 2560, height: 1440)
        let content = CGSize(width: 340, height: 180)
        let margin: CGFloat = 48
        let maxX = (container.width - content.width) / 2 - margin
        let maxY = (container.height - content.height) / 2 - margin

        var distinctPositions = Set<String>()
        for sec in stride(from: 0.0, through: 600.0, by: 10.0) {
            let off = ScreensaverOrbit.offset(at: sec, in: container, contentSize: content, margin: margin)
            XCTAssertLessThanOrEqual(abs(off.width), maxX + 0.001)
            XCTAssertLessThanOrEqual(abs(off.height), maxY + 0.001)
            distinctPositions.insert("\(Int(off.width.rounded())),\(Int(off.height.rounded()))")
        }
        // Must traverse many distinct screen positions to prevent burn-in.
        XCTAssertGreaterThan(distinctPositions.count, 40)

        // Small container clamps cleanly to zero offset without NaN.
        let tiny = ScreensaverOrbit.offset(at: 42, in: CGSize(width: 200, height: 100))
        XCTAssertEqual(tiny, .zero)
    }

    // MARK: - ScreensaverStateMachine

    func testIdleTriggerWakeToLockAndUnlockLifecycle() {
        var sm = ScreensaverStateMachine(enabled: true, idleMinutes: 5)
        let t0 = Date(timeIntervalSince1970: 10_000)

        // Below 5 minutes: stay inactive.
        XCTAssertTrue(sm.tick(now: t0, idleSeconds: 299, hasSessions: true, systemLockedNow: false).isEmpty)
        XCTAssertNil(sm.mode)

        // No sessions connected: idle auto-trigger does not fire.
        XCTAssertTrue(sm.tick(now: t0, idleSeconds: 305, hasSessions: false, systemLockedNow: false).isEmpty)
        XCTAssertNil(sm.mode)

        // 5 minutes reached with active session -> enter animate + keep background awake.
        let enterActions = sm.tick(now: t0, idleSeconds: 300, hasSessions: true, systemLockedNow: false)
        XCTAssertEqual(sm.mode, .animate)
        XCTAssertTrue(sm.sleepDisabled)
        XCTAssertEqual(enterActions, [
            .setSystemSleepDisabled(true),
            .setLocalScreensaverVisible(true),
            .broadcastMode(.animate),
        ])

        // Input within brief entry grace (0.2s) is ignored.
        XCTAssertTrue(sm.userInputDetected(now: t0.addingTimeInterval(0.2)).isEmpty)
        XCTAssertEqual(sm.mode, .animate)

        // Input after grace wakes straight back to desktop and releases sleep assertion.
        let wakeActions = sm.userInputDetected(now: t0.addingTimeInterval(2.0))
        XCTAssertNil(sm.mode)
        XCTAssertFalse(sm.sleepDisabled)
        XCTAssertEqual(wakeActions, [
            .setLocalScreensaverVisible(false),
            .setSystemSleepDisabled(false),
            .broadcastMode(nil),
        ])
    }

    func testManualScreensaverRespectsGracePeriodAndExternalOSLockSyncsReceivers() {
        var sm = ScreensaverStateMachine(enabled: false, idleMinutes: 5, wakeGraceSeconds: 1.0)
        let t0 = Date(timeIntervalSince1970: 20_000)

        // Manual screensaver works even when auto-idle screensaver is disabled.
        let manualActions = sm.startScreensaverNow(now: t0)
        XCTAssertEqual(sm.mode, .animate)
        XCTAssertEqual(manualActions, [
            .setSystemSleepDisabled(true),
            .setLocalScreensaverVisible(true),
            .broadcastMode(.animate),
        ])

        // Mouse release 0.4s after clicking button must not immediately exit screensaver.
        XCTAssertTrue(sm.userInputDetected(now: t0.addingTimeInterval(0.4)).isEmpty)
        XCTAssertEqual(sm.mode, .animate)

        // Input at 1.2s exits screensaver cleanly.
        let wake = sm.userInputDetected(now: t0.addingTimeInterval(1.2))
        XCTAssertNil(sm.mode)
        XCTAssertFalse(sm.sleepDisabled)
        XCTAssertEqual(wake, [
            .setLocalScreensaverVisible(false),
            .setSystemSleepDisabled(false),
            .broadcastMode(nil),
        ])

        // Native Ctrl+Cmd+Q lock outside app still puts receivers in locked overlay and clears on unlock.
        let externalLock = sm.handleSystemLocked(hasSessions: true)
        XCTAssertEqual(sm.mode, .locked)
        XCTAssertEqual(externalLock, [
            .setSystemSleepDisabled(true),
            .broadcastMode(.locked),
        ])
        let externalUnlock = sm.handleSystemUnlocked()
        XCTAssertNil(sm.mode)
        XCTAssertEqual(externalUnlock, [
            .setSystemSleepDisabled(false),
            .broadcastMode(nil),
        ])
    }

    // MARK: - Loopback wire test against real StreamReceiver

    func testLoopbackAudioControlAndScreensaverWireFlow() throws {
        let port: UInt16 = UInt16.random(in: 32000...45000)
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                      deviceKind: "Mac",
                                      fallbackServiceName: "TestMac")

        var mockState = AudioControlState(volume: 0.4, muted: false)
        let stateLock = NSLock()
        receiver.audioControlProvider = {
            stateLock.lock(); defer { stateLock.unlock() }
            return mockState
        }
        receiver.onAudioControlRequest = { volume, muted in
            stateLock.lock(); defer { stateLock.unlock() }
            mockState = AudioControlState(volume: volume ?? mockState.volume,
                                          muted: muted ?? mockState.muted)
            return mockState
        }

        receiver.start(port: port)
        defer { receiver.stop() }

        // Give the listener a brief moment to bind on loopback.
        Thread.sleep(forTimeInterval: 0.25)

        let queue = DispatchQueue(label: "test.loopback.sender")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                using: NWParameters(tls: nil, tcp: tcp))
        defer { conn.cancel() }

        let helloWithAudioControl = expectation(description: "received adopted hello with audioControl")
        let audioReplyReceived = expectation(description: "received audioControl reply after set")
        let localPushReceived = expectation(description: "received receiver-initiated audioControl push")

        var recvBuf = Data()
        var sawHello = false
        var sawAudioReply = false
        var sawLocalPush = false

        func sendJSON(_ dict: [String: Any]) {
            guard let payload = try? JSONSerialization.data(withJSONObject: dict) else { return }
            var lenBE = UInt32(payload.count).bigEndian
            var frame = Data(capacity: 4 + payload.count)
            withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
            frame.append(payload)
            conn.send(content: frame, completion: .contentProcessed { _ in })
        }

        func pumpReceive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else { return }
                recvBuf.append(data)
                while recvBuf.count >= 4 {
                    let len = recvBuf.prefix(4).withUnsafeBytes {
                        Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
                    }
                    guard recvBuf.count >= 4 + len else { break }
                    let payload = Data(recvBuf.dropFirst(4).prefix(len))
                    recvBuf.removeFirst(4 + len)
                    if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                       let type = obj["type"] as? String {
                        if type == "hello",
                           let info = try? JSONDecoder().decode(PhoneInfo.self, from: payload),
                           let ac = info.audioControlState, !sawHello {
                            sawHello = true
                            XCTAssertEqual(ac.volume, 0.4, accuracy: 0.001)
                            XCTAssertFalse(ac.muted)
                            helloWithAudioControl.fulfill()
                        } else if type == WireMessage.audioControl,
                                  let v = (obj["volume"] as? NSNumber)?.doubleValue,
                                  let m = obj["muted"] as? Bool {
                            if !sawAudioReply, abs(v - 0.75) < 0.001, m == true {
                                sawAudioReply = true
                                audioReplyReceived.fulfill()
                            } else if !sawLocalPush, abs(v - 0.25) < 0.001, m == false {
                                sawLocalPush = true
                                localPushReceived.fulfill()
                            }
                        }
                    }
                }
                pumpReceive()
            }
        }

        let ready = expectation(description: "sender connected")
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                ready.fulfill()
                pumpReceive()
                // Sending welcome triggers adoption on the receiver if provisional.
                sendJSON(["type": WireMessage.welcome, "pv": WireProtocol.version, "min": 1])
            }
        }
        conn.start(queue: queue)

        wait(for: [ready, helloWithAudioControl], timeout: 5.0)

        // 1. Sender adjusts volume + mute -> receiver updates and replies.
        sendJSON(["type": WireMessage.audioControl, "volume": 0.75, "muted": true])
        wait(for: [audioReplyReceived], timeout: 3.0)

        // 2. Receiver-side local volume change pushes back to sender.
        receiver.notifyAudioControlChanged(AudioControlState(volume: 0.25, muted: false))
        wait(for: [localPushReceived], timeout: 3.0)

        // 3. Sender toggles screensaver animate -> locked -> off.
        sendJSON(["type": WireMessage.screensaver, "active": true, "mode": "animate"])
        let waitAnimate = expectation(description: "receiver entered animate screensaver")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if receiver.screensaverMode == .animate { waitAnimate.fulfill() }
        }
        wait(for: [waitAnimate], timeout: 2.0)

        sendJSON(["type": WireMessage.screensaver, "active": true, "mode": "locked"])
        let waitLocked = expectation(description: "receiver entered locked screensaver")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if receiver.screensaverMode == .locked { waitLocked.fulfill() }
        }
        wait(for: [waitLocked], timeout: 2.0)

        sendJSON(["type": WireMessage.screensaver, "active": false])
        let waitOff = expectation(description: "receiver exited screensaver")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if receiver.screensaverMode == nil { waitOff.fulfill() }
        }
        wait(for: [waitOff], timeout: 2.0)
    }
}
