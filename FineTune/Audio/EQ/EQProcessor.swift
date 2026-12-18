// FineTune/Audio/EQ/EQProcessor.swift
import Foundation
import Accelerate

/// RT-safe 10-band graphic EQ processor using vDSP_biquad.
///
/// Subclass of `BiquadProcessor` — inherits delay buffer management, atomic setup swaps,
/// stereo biquad processing, and NaN safety. This class adds EQ-specific settings
/// management and coefficient computation.
final class EQProcessor: BiquadProcessor, @unchecked Sendable {

    /// Currently applied EQ settings (needed for sample rate recalculation)
    private var _currentSettings: EQSettings?

    /// Read-only access to current settings
    var currentSettings: EQSettings? { _currentSettings }

    init(sampleRate: Double) {
        super.init(
            sampleRate: sampleRate,
            maxSections: EQSettings.bandCount,
            category: "EQProcessor",
            initiallyEnabled: true
        )
        // Initialize with flat EQ
        updateSettings(EQSettings.flat)
    }

    // MARK: - Settings Update

    /// Update EQ settings (call from main thread).
    func updateSettings(_ settings: EQSettings) {
        _currentSettings = settings
        let gains = settings.clampedGains

        // A 0 dB peaking section is an exact identity, so a flat curve (the default for
        // every app) is bypassed instead of running 10 sections per channel per buffer.
        let shouldProcess = settings.isEnabled && gains.contains { $0 != 0 }
        let wasProcessing = isEnabled
        if !shouldProcess {
            setEnabled(false)
        }

        let coefficients = BiquadMath.coefficientsForAllBands(
            gains: gains,
            sampleRate: sampleRate
        )

        let newSetup = coefficients.withUnsafeBufferPointer { ptr in
            vDSP_biquad_CreateSetup(ptr.baseAddress!, vDSP_Length(EQSettings.bandCount))
        }

        swapSetup(newSetup)

        // Note: Do NOT reset delay buffers while processing — the filter naturally adapts
        // to new coefficients using existing state, producing smooth transitions without
        // clicks. Only when resuming from bypass is the state stale (left over from the last
        // time the EQ ran), so clear it before re-enabling.
        if shouldProcess {
            if !wasProcessing {
                resetDelayBuffers()
            }
            setEnabled(true)
        }
    }

    // MARK: - BiquadProcessor Overrides

    override func recomputeCoefficients() -> (coefficients: [Double], sectionCount: Int)? {
        guard let settings = _currentSettings else { return nil }
        let coefficients = BiquadMath.coefficientsForAllBands(
            gains: settings.clampedGains,
            sampleRate: sampleRate
        )
        return (coefficients, EQSettings.bandCount)
    }
}
