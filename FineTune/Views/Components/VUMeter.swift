// FineTune/Views/Components/VUMeter.swift
import SwiftUI

/// Live level for one meter. Only `LiveVUMeter` reads `level`, so a level change
/// re-renders the meter alone rather than the whole row that owns it.
@Observable
@MainActor
final class AudioLevelMeter {
    private(set) var level: Float = 0

    /// Stores `rawLevel` rounded down to the lowest lit bar's threshold, so observers
    /// are only notified when the set of lit bars changes.
    func update(rawLevel: Float) {
        let quantized = VUMeter.quantize(rawLevel)
        if quantized != level { level = quantized }
    }
}

/// Drives every visible meter from one 30 Hz timer instead of one timer per row.
@MainActor
final class AudioLevelTicker {
    static let shared = AudioLevelTicker()

    private var subscribers: [ObjectIdentifier: () -> Void] = [:]
    private var timer: Timer?

    func subscribe(_ meter: AudioLevelMeter, tick: @escaping () -> Void) {
        subscribers[ObjectIdentifier(meter)] = tick
        tick()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: DesignTokens.Timing.vuMeterUpdateInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for tick in self.subscribers.values { tick() }
            }
        }
        timer.tolerance = DesignTokens.Timing.vuMeterUpdateInterval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func unsubscribe(_ meter: AudioLevelMeter) {
        subscribers.removeValue(forKey: ObjectIdentifier(meter))
        if subscribers.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// `VUMeter` fed from an `AudioLevelMeter`; isolates level-driven redraws.
struct LiveVUMeter: View {
    let meter: AudioLevelMeter
    var isMuted: Bool = false

    var body: some View {
        VUMeter(level: meter.level, isMuted: isMuted)
    }
}

/// A vertical VU meter visualization for audio levels
/// Shows 8 bars that light up based on audio level with peak hold
struct VUMeter: View {
    let level: Float
    var isMuted: Bool = false

    @State private var peakLevel: Float = 0
    @State private var peakHoldUntil: ContinuousClock.Instant = .now
    /// Mirror of `level` the decay task can read (the task's captured `self` is a snapshot).
    @State private var latestLevel: Float = 0
    @State private var decayTask: Task<Void, Never>?

    /// dB thresholds for the 8 bars covering a 40 dB range (logarithmic, like pro meters).
    static let dbThresholds: [Float] = [-40, -30, -20, -14, -10, -6, -3, 0]
    /// `dbThresholds` as linear amplitude (10^(dB/20)).
    static let linearThresholds: [Float] = dbThresholds.map { powf(10, $0 / 20) }

    /// Rounds `level` down to the highest bar threshold it reaches (0 if none).
    /// The meter draws identically for any level between two thresholds.
    static func quantize(_ level: Float) -> Float {
        var result: Float = 0
        for threshold in linearThresholds where level >= threshold {
            result = threshold
        }
        return result
    }

    private let barCount = DesignTokens.Dimensions.vuMeterBarCount

    var body: some View {
        VStack(spacing: 1) {
            ForEach((0..<barCount).reversed(), id: \.self) { index in
                VUMeterBar(
                    index: index,
                    level: level,
                    peakLevel: peakLevel,
                    barCount: barCount,
                    isMuted: isMuted
                )
            }
        }
        .frame(width: 10, height: DesignTokens.Dimensions.rowContentHeight - 4)
        .onChange(of: level) { _, newLevel in
            latestLevel = newLevel
            if newLevel > peakLevel {
                peakLevel = newLevel
                peakHoldUntil = .now + .seconds(DesignTokens.Timing.vuMeterPeakHold)
                ensureDecay()
            } else if peakLevel > newLevel {
                ensureDecay()
            }
        }
        .onDisappear {
            stopDecay()
        }
    }

    /// Hold peak briefly, then decay at 30fps until peak reaches current level.
    /// One task per meter: a new peak only pushes `peakHoldUntil` out, so rising
    /// levels don't cancel and respawn the task on every tick.
    private func ensureDecay() {
        guard decayTask == nil else { return }
        decayTask = Task { @MainActor in
            // Decay ~24dB over 2.8 seconds (BBC PPM standard)
            // At 30fps: ~84 frames, decay rate ≈ 0.012 per frame
            let decayRate: Float = 0.012
            while !Task.isCancelled, peakLevel > latestLevel {
                let now = ContinuousClock.now
                if now < peakHoldUntil {
                    try? await Task.sleep(until: peakHoldUntil, clock: .continuous)
                    continue
                }
                try? await Task.sleep(for: .seconds(1.0 / 30.0))
                guard !Task.isCancelled else { break }
                withAnimation(DesignTokens.Animation.vuMeterLevel) {
                    peakLevel = max(latestLevel, peakLevel - decayRate)
                }
            }
            if !Task.isCancelled { decayTask = nil }
        }
    }

    private func stopDecay() {
        decayTask?.cancel()
        decayTask = nil
    }
}

/// Individual bar in the VU meter
private struct VUMeterBar: View {
    let index: Int
    let level: Float
    let peakLevel: Float
    let barCount: Int
    var isMuted: Bool = false

    /// Threshold for this bar (0-1), linear amplitude
    private var threshold: Float {
        VUMeter.linearThresholds[min(index, VUMeter.linearThresholds.count - 1)]
    }

    /// Whether this bar should be lit based on current level
    private var isLit: Bool {
        level >= threshold
    }

    /// Whether this bar is the peak indicator
    private var isPeakIndicator: Bool {
        // Find which bar the peak level falls into using dB thresholds
        var peakBarIndex = 0
        for (i, thresh) in VUMeter.linearThresholds.enumerated() where peakLevel >= thresh {
            peakBarIndex = i
        }
        return index == peakBarIndex && peakLevel > level
    }

    /// Color for this bar based on its position and mute state
    /// Split: 4 green (0-3), 2 yellow (4-5), 1 orange (6), 1 red (7)
    private var barColor: Color {
        // When muted, show gray to indicate "app is active but muted"
        if isMuted {
            return DesignTokens.Colors.vuMuted
        }
        if index < 4 {
            return DesignTokens.Colors.vuGreen
        } else if index < 6 {
            return DesignTokens.Colors.vuYellow
        } else if index < 7 {
            return DesignTokens.Colors.vuOrange
        } else {
            return DesignTokens.Colors.vuRed
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 0.5)
            .fill(isLit || isPeakIndicator ? barColor : DesignTokens.Colors.vuUnlit)
            .animation(DesignTokens.Animation.vuMeterLevel, value: isLit)
    }
}

// MARK: - Previews

#Preview("VU Meter - Vertical") {
    ComponentPreviewContainer {
        VStack(spacing: DesignTokens.Spacing.md) {
            HStack {
                Text("0%")
                    .font(.caption)
                VUMeter(level: 0)
            }

            HStack {
                Text("25%")
                    .font(.caption)
                VUMeter(level: 0.25)
            }

            HStack {
                Text("50%")
                    .font(.caption)
                VUMeter(level: 0.5)
            }

            HStack {
                Text("75%")
                    .font(.caption)
                VUMeter(level: 0.75)
            }

            HStack {
                Text("100%")
                    .font(.caption)
                VUMeter(level: 1.0)
            }
        }
    }
}

#Preview("VU Meter - Animated") {
    struct AnimatedPreview: View {
        @State private var level: Float = 0

        var body: some View {
            ComponentPreviewContainer {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    VUMeter(level: level)

                    Slider(value: Binding(
                        get: { Double(level) },
                        set: { level = Float($0) }
                    ))
                }
            }
        }
    }
    return AnimatedPreview()
}
