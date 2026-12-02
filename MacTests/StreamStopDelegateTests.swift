import Foundation
import ObjectiveC
import ScreenCaptureKit
import XCTest

/// Verifies the Objective-C `SCStreamDelegate` boundary (#236): on macOS 14,
/// `ReplayKit` / `SCStreamManager` can invoke `-stream:didStopWithError:` with
/// `error == nil` despite `SCStream.h` declaring the parameter `NS_NONNULL`.
@available(macOS 14.0, *)
final class StreamStopDelegateTests: XCTestCase {
    private var sender: MacSender!
    private let logged = StopTestLoggedLines()

    override func setUp() {
        super.setUp()
        Log.captureForTesting(logged.append)
        sender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
                           name: "StreamStopDelegateTests", mode: .extend)
    }

    override func tearDown() {
        if let sender {
            sender.onQueueForTesting { sender.stop() }
        }
        sender = nil
        Log.captureForTesting(nil)
        super.tearDown()
    }

    func testObjectiveCMethodSignatureMatchesSCStreamDelegate() throws {
        let selector = #selector(SCStreamDelegate.stream(_:didStopWithError:))
        let delegate: any SCStreamDelegate = StreamStopDelegate()

        XCTAssertTrue((delegate as AnyObject).responds(to: selector))

        let protoMethod = protocol_getMethodDescription(SCStreamDelegate.self, selector, false, true)
        let protoTypes = try XCTUnwrap(protoMethod.types).withMemoryRebound(to: CChar.self, capacity: 1) {
            String(cString: $0)
        }
        let implMethod = try XCTUnwrap(class_getInstanceMethod(StreamStopDelegate.self, selector))
        let implTypes = try XCTUnwrap(method_getTypeEncoding(implMethod)).withMemoryRebound(to: CChar.self, capacity: 1) {
            String(cString: $0)
        }
        XCTAssertEqual(implTypes, protoTypes)
    }

    func testNilErrorFromObjectiveCBridgesAsNilInsteadOfCrashing() {
        let selector = #selector(SCStreamDelegate.stream(_:didStopWithError:))
        let streamToken = NSObject()
        var receivedStream: AnyObject?
        var receivedError: (any Error)?
        var callbackCount = 0

        let delegate: any SCStreamDelegate = StreamStopDelegate { stream, error in
            callbackCount += 1
            receivedStream = stream
            receivedError = error
        }

        _ = (delegate as AnyObject).perform(selector, with: streamToken, with: nil)

        XCTAssertEqual(callbackCount, 1)
        XCTAssertTrue(receivedStream === streamToken)
        XCTAssertNil(receivedError)
    }

    func testRealErrorsAndUserStoppedStillBridgeCleanly() throws {
        let selector = #selector(SCStreamDelegate.stream(_:didStopWithError:))
        let streamToken = NSObject()
        var receivedErrors: [(any Error)?] = []

        let delegate: any SCStreamDelegate = StreamStopDelegate { _, error in
            receivedErrors.append(error)
        }

        let userStop = NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.userStopped.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "User stopped sharing"]
        )
        let internalFailure = NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.internalError.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "ReplayKit daemon reset"]
        )

        _ = (delegate as AnyObject).perform(selector, with: streamToken, with: userStop)
        _ = (delegate as AnyObject).perform(selector, with: streamToken, with: internalFailure)

        XCTAssertEqual(receivedErrors.count, 2)
        let first = try XCTUnwrap(receivedErrors[0])
        XCTAssertEqual((first as? SCStreamError)?.code, .userStopped)
        XCTAssertEqual(first.localizedDescription, "User stopped sharing")

        let second = try XCTUnwrap(receivedErrors[1])
        XCTAssertEqual((second as? SCStreamError)?.code, .internalError)
        XCTAssertTrue("\(second)".contains("ReplayKit daemon reset"))
    }

    func testNilStreamAndNilErrorOnSenderDelegateAreIgnoredWithoutCrashing() {
        let selector = #selector(SCStreamDelegate.stream(_:didStopWithError:))
        let retiredToken = NSObject()

        _ = (sender.streamStopDelegateForTesting as AnyObject).perform(selector, with: nil, with: nil)
        _ = (sender.streamStopDelegateForTesting as AnyObject).perform(selector, with: retiredToken, with: nil)

        XCTAssertFalse(sender.onQueueForTesting { sender.captureRecoveryArmedForTesting })
        XCTAssertEqual(logged.all, [])
    }

    func testActiveStreamStoppingWithoutErrorLogsAndArmsCaptureRecovery() {
        sender.handleActiveStreamStopForTesting(with: nil)

        XCTAssertEqual(logged.all, ["stream stopped without an error"])
        XCTAssertTrue(sender.onQueueForTesting { sender.captureRecoveryArmedForTesting })
    }

    func testActiveStreamStoppingWithErrorLogsErrorAndArmsCaptureRecovery() {
        let failure = NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.internalError.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Sharing context ended"]
        )

        sender.handleActiveStreamStopForTesting(with: failure)

        XCTAssertEqual(logged.lines(withPrefix: "stream stopped with error:").count, 1)
        XCTAssertTrue(sender.onQueueForTesting { sender.captureRecoveryArmedForTesting })
    }

    func testMacSenderDoesNotRetainItselfThroughStreamStopDelegate() {
        var transient: MacSender? = MacSender(
            transport: .tcp(.hostPort(host: "127.0.0.1", port: 9)),
            name: "LeakCheck",
            mode: .extend
        )
        weak var weakSender = transient
        transient = nil

        XCTAssertNil(weakSender)
    }
}

private final class StopTestLoggedLines {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func lines(withPrefix prefix: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines.filter { $0.hasPrefix(prefix) }
    }
}
