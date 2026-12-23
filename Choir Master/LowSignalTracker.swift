import Foundation

/// Informational only: five seconds of accepted audio below about -60 dBFS on every channel.
/// Mirrors the Android LowSignalTracker semantics (peak PCM16 <= 32, i.e. ~-60 dBFS).
/// All mutable state is guarded by `lock`, so @unchecked Sendable is safe (same pattern as AudioRenderer).
nonisolated final class LowSignalTracker: @unchecked Sendable {
    private let limitSeconds: Double
    private let lock = NSLock()
    private var quietSeconds = 0.0
    private(set) var quiet = false

    init(limitSeconds: Double = 5.0) {
        precondition(limitSeconds > 0)
        self.limitSeconds = limitSeconds
    }

    func reset() {
        lock.lock(); quietSeconds = 0; quiet = false; lock.unlock()
    }

    /// `peaks` are per-channel peak powers in dB (AVAudioRecorder.peakPower),
    /// sampled every `interval` seconds. Empty input is ignored, like zero frames on Android.
    func accept(peaks: [Float], interval: Double) {
        guard !peaks.isEmpty, interval > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let allQuiet = peaks.allSatisfy { Double($0) <= -60 }
        quietSeconds = allQuiet ? min(quietSeconds + interval, limitSeconds) : 0
        quiet = quietSeconds >= limitSeconds
    }
}
