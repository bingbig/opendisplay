import Foundation

/// Adaptive codec selector for high-bandwidth wired links (Thunderbolt / Ethernet).
///
/// Desktop UI, code, and web browsing stay on `lz4tiles` (59 fps, ~7-8 ms e2e,
/// lossless 4:4:4 colored text, ~30-70 Mbps). When fullscreen photographic video
/// drives sustained multi-gigabit LZ4 bursts (>4 MB per compressed tile frame),
/// the adapter switches cleanly to high-bitrate wired HEVC (~50 Mbps) so TCP
/// never saturates or stalls, then returns to `lz4tiles` once playback pauses
/// or exits fullscreen.
struct WiredCodecAdapter: Equatable {
    enum Mode: Equatable {
        case lz4Tiles
        case hevcFallback
    }

    enum Action: Equatable {
        case switchToHEVC
        case switchToLZ4Tiles
    }

    let heavyTileFrameBytes: Int
    let heavyFramesToSwitch: Int
    let minHevcHoldSeconds: TimeInterval
    let lowBitrateWindowSeconds: TimeInterval
    let returnToTilesMaxMbps: Double
    let idleReturnSeconds: TimeInterval
    let cooldownSeconds: TimeInterval

    private(set) var mode: Mode = .lz4Tiles
    private var heavyStreak = 0
    private var modeEnteredAt: TimeInterval = -.infinity
    private var hevcWindowStart: TimeInterval?
    private var hevcWindowBytes = 0

    var prefersHEVC: Bool { mode == .hevcFallback }

    init(heavyTileFrameBytes: Int = 7_500_000,
         heavyFramesToSwitch: Int = 18,
         minHevcHoldSeconds: TimeInterval = 8.0,
         lowBitrateWindowSeconds: TimeInterval = 4.0,
         returnToTilesMaxMbps: Double = 6.0,
         idleReturnSeconds: TimeInterval = 3.0,
         cooldownSeconds: TimeInterval = 5.0) {
        self.heavyTileFrameBytes = heavyTileFrameBytes
        self.heavyFramesToSwitch = heavyFramesToSwitch
        self.minHevcHoldSeconds = minHevcHoldSeconds
        self.lowBitrateWindowSeconds = lowBitrateWindowSeconds
        self.returnToTilesMaxMbps = returnToTilesMaxMbps
        self.idleReturnSeconds = idleReturnSeconds
        self.cooldownSeconds = cooldownSeconds
    }

    mutating func reset() {
        mode = .lz4Tiles
        heavyStreak = 0
        modeEnteredAt = -.infinity
        hevcWindowStart = nil
        hevcWindowBytes = 0
    }

    mutating func recordTileFrame(bytes: Int, now: TimeInterval) -> Action? {
        guard mode == .lz4Tiles else { return nil }
        if bytes >= heavyTileFrameBytes {
            heavyStreak += 1
            if heavyStreak >= heavyFramesToSwitch, now - modeEnteredAt >= cooldownSeconds {
                mode = .hevcFallback
                heavyStreak = 0
                modeEnteredAt = now
                hevcWindowStart = now
                hevcWindowBytes = 0
                return .switchToHEVC
            }
        } else if heavyStreak > 0 {
            heavyStreak -= 1
        }
        return nil
    }

    mutating func recordHEVCFrame(bytes: Int, now: TimeInterval) -> Action? {
        guard mode == .hevcFallback else { return nil }
        if hevcWindowStart == nil {
            hevcWindowStart = now
            hevcWindowBytes = 0
        }
        hevcWindowBytes += bytes
        return evaluateReturnToTiles(now: now, secondsSinceLastCapture: 0)
    }

    mutating func tick(now: TimeInterval, secondsSinceLastCapture: TimeInterval) -> Action? {
        guard mode == .hevcFallback else { return nil }
        return evaluateReturnToTiles(now: now, secondsSinceLastCapture: secondsSinceLastCapture)
    }

    private mutating func evaluateReturnToTiles(now: TimeInterval,
                                                secondsSinceLastCapture: TimeInterval) -> Action? {
        guard now - modeEnteredAt >= minHevcHoldSeconds else {
            // Keep rolling window fresh until hold expires so we measure steady
            // post-hold bitrate rather than the initial keyframe burst.
            if let start = hevcWindowStart, now - start >= lowBitrateWindowSeconds {
                hevcWindowStart = now
                hevcWindowBytes = 0
            }
            return nil
        }
        if secondsSinceLastCapture >= idleReturnSeconds {
            return transitionToTiles(now: now)
        }
        guard let start = hevcWindowStart else {
            hevcWindowStart = now
            hevcWindowBytes = 0
            return nil
        }
        let elapsed = now - start
        guard elapsed >= lowBitrateWindowSeconds else { return nil }
        let mbps = (Double(hevcWindowBytes) * 8.0) / elapsed / 1_000_000.0
        hevcWindowStart = now
        hevcWindowBytes = 0
        if mbps <= returnToTilesMaxMbps {
            return transitionToTiles(now: now)
        }
        return nil
    }

    private mutating func transitionToTiles(now: TimeInterval) -> Action {
        mode = .lz4Tiles
        heavyStreak = 0
        modeEnteredAt = now
        hevcWindowStart = nil
        hevcWindowBytes = 0
        return .switchToLZ4Tiles
    }
}
