import Foundation

/// Measures signal loudness using a ring-buffer RMS estimator and applies
/// asymmetric attack/release envelope smoothing in the dB domain.
///
/// Thread-safety: all mutation must occur on a single real-time audio thread.
/// The class is marked @unchecked Sendable because its mutable state is
/// exclusively owned by that thread.
final class LoudnessDetector: @unchecked Sendable {

    // MARK: - Private state

    private var settings: LoudnessEqualizerSettings
    private var sampleRate: Float

    // Ring buffer (stores squared samples). A raw buffer rather than [Float]: ingest()
    // runs once per sample on the audio thread, and Array element writes add bounds and
    // copy-on-write uniqueness checks to every call.
    private let ringBuffer: UnsafeMutablePointer<Float>
    private var writeIndex: Int = 0
    private var hopCounter: Int = 0
    private var runningSquareSum: Float = 0

    // Derived sizes
    private let windowSamples: Int
    private var inverseWindowSamples: Float
    private var hopSamples: Int

    // Envelope coefficients
    private var attackCoeff: Float
    private var releaseCoeff: Float

    // Smoothed level in dB
    private var smoothedLevel: Float = -120.0

    // MARK: - Init

    init(settings: LoudnessEqualizerSettings, sampleRate: Float) {
        self.settings = settings
        self.sampleRate = sampleRate

        let ws = Int(settings.analysisWindowMs / 1000 * sampleRate)
        windowSamples = max(ws, 1)
        inverseWindowSamples = 1.0 / Float(windowSamples)

        let hs = Int(settings.analysisHopMs / 1000 * sampleRate)
        hopSamples = max(hs, 1)

        ringBuffer = UnsafeMutablePointer<Float>.allocate(capacity: windowSamples)
        ringBuffer.initialize(repeating: 0, count: windowSamples)

        attackCoeff = LoudnessEqualizerMath.timeConstantCoefficient(
            timeMs: settings.detectorAttackMs,
            stepMs: settings.analysisHopMs
        )
        releaseCoeff = LoudnessEqualizerMath.timeConstantCoefficient(
            timeMs: settings.detectorReleaseMs,
            stepMs: settings.analysisHopMs
        )
    }

    // MARK: - Real-time ingest

    /// Ingest one K-weighted sample. Returns a new smoothed level (dB) when a
    /// hop boundary is reached, otherwise returns nil.
    /// RT-safe: no allocations, no logging, no ObjC.
    @inline(__always)
    func ingest(weightedSample: Float) -> Float? {
        // Update running sum: subtract old squared value, store new squared value, add it
        let index = writeIndex
        let squared = weightedSample * weightedSample
        var sum = runningSquareSum
        sum -= ringBuffer[index]
        ringBuffer[index] = squared
        sum += squared
        runningSquareSum = sum

        let nextIndex = index + 1
        writeIndex = nextIndex == windowSamples ? 0 : nextIndex

        let nextHop = hopCounter + 1
        hopCounter = nextHop
        if nextHop >= hopSamples {
            hopCounter = 0
            let meanSquare = runningSquareSum * inverseWindowSamples
            let levelDb = LoudnessEqualizerMath.meanSquareToDb(meanSquare)
            return updateEnvelope(with: levelDb)
        }
        return nil
    }

    // MARK: - Envelope smoothing

    /// Apply asymmetric attack/release smoothing. Returns the updated smoothed level.
    func updateEnvelope(with measuredLevelDb: Float) -> Float {
        let coeff: Float
        if measuredLevelDb > smoothedLevel {
            coeff = attackCoeff
        } else {
            coeff = releaseCoeff
        }
        smoothedLevel += coeff * (measuredLevelDb - smoothedLevel)
        return smoothedLevel
    }

    // MARK: - Reset

    deinit {
        ringBuffer.deinitialize(count: windowSamples)
        ringBuffer.deallocate()
    }

    func reset() {
        ringBuffer.update(repeating: 0, count: windowSamples)
        writeIndex = 0
        hopCounter = 0
        runningSquareSum = 0
        smoothedLevel = -120.0
    }
}
