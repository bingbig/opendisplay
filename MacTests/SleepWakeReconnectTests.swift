import AVFoundation
import Network
import XCTest

final class ReceiverSleepGateTests: XCTestCase {
    func testLockImmediatelyEntersSleepAndStaysAsleepAcrossDisplayWakeUntilUnlock() {
        var gate = ReceiverSleepGate()

        XCTAssertEqual(gate.handleScreenLocked(), .enterSleep)
        XCTAssertTrue(gate.asleep)
        XCTAssertTrue(gate.screenLocked)

        // Subsequent display/system sleep notifications must not re-announce sleep.
        XCTAssertNil(gate.handleScreensDidSleep())
        XCTAssertNil(gate.handleSystemWillSleep())

        // Waking the display to the password prompt while still locked must NOT
        // restart the listener (prevents premature reconnect before unlock).
        XCTAssertNil(gate.handleSystemDidWake(isSystemScreenLocked: true, displayAsleepNow: false))
        XCTAssertNil(gate.handleScreensDidWake(isSystemScreenLocked: true))
        XCTAssertTrue(gate.asleep)

        // Unlocking resumes listening once and clears all sleep flags.
        XCTAssertEqual(gate.handleScreenUnlocked(), .ensureListening)
        XCTAssertFalse(gate.asleep)
        XCTAssertFalse(gate.screenLocked)
        XCTAssertFalse(gate.displayAsleep)
        XCTAssertFalse(gate.systemAsleep)
    }

    func testDisplaySleepWithoutLockResumesOnDisplayWake() {
        var gate = ReceiverSleepGate()

        XCTAssertEqual(gate.handleScreensDidSleep(), .enterSleep)
        XCTAssertTrue(gate.asleep)

        XCTAssertEqual(gate.handleScreensDidWake(isSystemScreenLocked: false), .ensureListening)
        XCTAssertFalse(gate.asleep)
    }

    func testDisplaySleepThatLockedWhileAsleepWaitsForUnlock() {
        var gate = ReceiverSleepGate()

        XCTAssertEqual(gate.handleScreensDidSleep(), .enterSleep)
        // macOS locked after display sleep; waking to password screen stays asleep.
        XCTAssertNil(gate.handleScreensDidWake(isSystemScreenLocked: true))
        XCTAssertTrue(gate.asleep)
        XCTAssertTrue(gate.screenLocked)

        XCTAssertEqual(gate.handleScreenUnlocked(), .ensureListening)
        XCTAssertFalse(gate.asleep)
    }

    func testSystemSleepAndWakeRespectsDisplayState() {
        var gate = ReceiverSleepGate()

        XCTAssertEqual(gate.handleSystemWillSleep(), .enterSleep)
        // Dark wake: system woke but display is still asleep -> keep dormant.
        XCTAssertNil(gate.handleSystemDidWake(isSystemScreenLocked: false, displayAsleepNow: true))
        XCTAssertTrue(gate.asleep)

        // Display wakes unlocked -> resume listening.
        XCTAssertEqual(gate.handleScreensDidWake(isSystemScreenLocked: false), .ensureListening)
        XCTAssertFalse(gate.asleep)
    }
}

@available(macOS 14.0, *)
final class MacSenderSleepWakeTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Log.captureForTesting { _ in }
    }

    override func tearDown() {
        Log.captureForTesting(nil)
        super.tearDown()
    }

    func testSleepingSuppressesSubsequentDirectCableDisconnect() {
        let sender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
                               name: "iMac", mode: .extend)
        defer { sender.stop() }

        let sleepingExp = expectation(description: "onPeerSleeping called once")
        var sleepingCount = 0
        var disconnectedCount = 0

        let installDone = expectation(description: "callbacks installed")
        Task { @MainActor in
            sender.onPeerSleeping = {
                sleepingCount += 1
                sleepingExp.fulfill()
            }
            sender.onDisconnected = {
                disconnectedCount += 1
            }
            installDone.fulfill()
        }
        wait(for: [installDone], timeout: 2.0)

        let payload = Data("{\"type\":\"sleeping\"}".utf8)
        sender.onQueueForTesting {
            sender.handleControlForTesting(payload)
            // Immediately after sending `sleeping`, the receiver closes TCP.
            // On a direct Thunderbolt cable this must NOT fire onDisconnected.
            sender.simulateDirectLinkDiedForTesting("receive failed: ECONNRESET")
            // Duplicate sleeping must also be ignored.
            sender.handleControlForTesting(payload)
        }

        wait(for: [sleepingExp], timeout: 2.0)

        // Drain MainActor to be sure no late onDisconnected was queued.
        let drained = expectation(description: "main actor drained")
        Task { @MainActor in drained.fulfill() }
        wait(for: [drained], timeout: 2.0)

        XCTAssertEqual(sleepingCount, 1)
        XCTAssertEqual(disconnectedCount, 0)
    }

    func testClosingSuppressesSubsequentDirectCableDisconnect() {
        let sender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
                               name: "iMac", mode: .extend)
        defer { sender.stop() }

        let closedExp = expectation(description: "onPeerClosed called once")
        var closedCount = 0
        var disconnectedCount = 0

        let installDone = expectation(description: "callbacks installed")
        Task { @MainActor in
            sender.onPeerClosed = {
                closedCount += 1
                closedExp.fulfill()
            }
            sender.onDisconnected = {
                disconnectedCount += 1
            }
            installDone.fulfill()
        }
        wait(for: [installDone], timeout: 2.0)

        let payload = Data("{\"type\":\"closing\"}".utf8)
        sender.onQueueForTesting {
            sender.handleControlForTesting(payload)
            sender.simulateDirectLinkDiedForTesting("path no longer viable")
        }

        wait(for: [closedExp], timeout: 2.0)

        let drained = expectation(description: "main actor drained")
        Task { @MainActor in drained.fulfill() }
        wait(for: [drained], timeout: 2.0)

        XCTAssertEqual(closedCount, 1)
        XCTAssertEqual(disconnectedCount, 0)
    }

    func testPeerServiceAppearedRedialsOnlyWhenAwaitingWake() {
        let wakeSender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
                                   name: "iMac", mode: .extend, awaitingWake: true)
        defer { wakeSender.stop() }

        let initialGen = wakeSender.onQueueForTesting { wakeSender.dialGenerationForTesting }
        wakeSender.peerServiceAppeared()
        let nextGen = wakeSender.onQueueForTesting { wakeSender.dialGenerationForTesting }
        XCTAssertEqual(nextGen, initialGen + 1)

        let normalSender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
                                     name: "iMac", mode: .extend, awaitingWake: false)
        defer { normalSender.stop() }

        let normalGenBefore = normalSender.onQueueForTesting { normalSender.dialGenerationForTesting }
        normalSender.peerServiceAppeared()
        let normalGenAfter = normalSender.onQueueForTesting { normalSender.dialGenerationForTesting }
        XCTAssertEqual(normalGenAfter, normalGenBefore)
    }
}

final class StreamReceiverSleepWakeLoopbackTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Log.captureForTesting { _ in }
    }

    override func tearDown() {
        Log.captureForTesting(nil)
        super.tearDown()
    }

    func testEnterSleepAnnouncesSleepingAndImmediateEnsureListeningAcceptsReconnect() {
        let port = UInt16.random(in: 33000...42000)
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                      deviceKind: "Mac",
                                      fallbackServiceName: "SleepWakeTest")
        receiver.setAudioEnabled(false)
        receiver.start(port: port)
        defer { receiver.stop() }

        Thread.sleep(forTimeInterval: 0.25)

        let queue = DispatchQueue(label: "test.sleepwake.loopback")

        func dialAndRead(onMessage: @escaping (String) -> Void) -> NWConnection {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                    using: NWParameters(tls: nil, tcp: tcp))
            var buf = Data()
            func pump() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                    guard error == nil, let data, !data.isEmpty else { return }
                    buf.append(data)
                    while buf.count >= 4 {
                        let len = buf.prefix(4).withUnsafeBytes {
                            Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
                        }
                        guard buf.count >= 4 + len else { break }
                        let payload = Data(buf.dropFirst(4).prefix(len))
                        buf.removeFirst(4 + len)
                        if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                           let type = obj["type"] as? String {
                            onMessage(type)
                        }
                    }
                    pump()
                }
            }
            conn.stateUpdateHandler = { state in
                if case .ready = state { pump() }
            }
            conn.start(queue: queue)
            return conn
        }

        let firstHello = expectation(description: "first hello received")
        let sleepingReceived = expectation(description: "sleeping received before close")
        var sawFirstHello = false
        var sawSleeping = false

        let firstConn = dialAndRead { type in
            if type == "hello", !sawFirstHello {
                sawFirstHello = true
                firstHello.fulfill()
            } else if type == WireMessage.sleeping, !sawSleeping {
                sawSleeping = true
                sleepingReceived.fulfill()
            }
        }
        defer { firstConn.cancel() }

        wait(for: [firstHello], timeout: 5.0)

        // Sleep and immediately wake (exercises the sleepGeneration race guard).
        receiver.enterSleep()
        receiver.ensureListening()

        wait(for: [sleepingReceived], timeout: 5.0)

        // Wait past closeSession's 1s fallback timer to confirm the woken
        // listener is not torn down by a delayed finish().
        Thread.sleep(forTimeInterval: 1.2)

        let secondHello = expectation(description: "reconnected hello received after wake")
        var sawSecondHello = false
        let secondConn = dialAndRead { type in
            if type == "hello", !sawSecondHello {
                sawSecondHello = true
                secondHello.fulfill()
            }
        }
        defer { secondConn.cancel() }

        wait(for: [secondHello], timeout: 5.0)
    }
}
