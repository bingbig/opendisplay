import Foundation
import ScreenCaptureKit

/// Receives `SCStreamDelegate` stop callbacks without letting a null `NSError *`
/// cross into Swift as a non-optional `any Error`.
///
/// `ScreenCaptureKit/SCStream.h` declares `-stream:didStopWithError:` inside
/// `NS_ASSUME_NONNULL_BEGIN` without `_Nullable`, so Swift's generated `@objc`
/// witness thunk passes the raw `NSError *` register straight into `any Error`
/// with no nil check. On macOS 14, `ReplayKit` / `SCStreamManager` can invoke
/// `stream:didStopWithError:nil` over XPC when `SkyLight` / `replayd` ends a
/// sharing context (`didStopWithError=(null)`), leaving `0x0` inside a
/// non-optional `any Error` where string interpolation, `localizedDescription`,
/// or `as?` segfaults at `0x0` before capture recovery can run (#236).
///
/// Exposing `@objc(stream:didStopWithError:)` with optional Objective-C object
/// parameters on the base class keeps the exact `v32@0:8@16@24` Objective-C
/// method signature while bridging `nil` cleanly as `Optional.none`.
@available(macOS 14.0, *)
class StreamStopDelegateBase: NSObject {
    var onStop: ((AnyObject?, (any Error)?) -> Void)?

    init(onStop: ((AnyObject?, (any Error)?) -> Void)? = nil) {
        self.onStop = onStop
    }

    @objc(stream:didStopWithError:)
    func stream(_ stream: AnyObject?, didStopWithError error: NSError?) {
        onStop?(stream, error)
    }
}

@available(macOS 14.0, *)
final class StreamStopDelegate: StreamStopDelegateBase, SCStreamDelegate {}
