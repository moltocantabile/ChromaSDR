import ChromaSDRApp
import ChromaSDRCore
import SwiftUI

/// Compact per-pane RF sensing summary: energy state, interference classification,
/// channel occupancy, experimental allocation sensing, and the pane's saved reference trace.
struct SensingPanel: View {
    @ObservedObject var session: ReceiverSession

    @ObservedObject var sensing: SensingDisplay
    private var snapshot: SensingSnapshot? { sensing.snapshot as? SensingSnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let reference = session.referenceTrace {
                referenceRow(reference)
            }
            content
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                headerTitle
                Spacer(minLength: 8)
                referenceActions(compact: false)
            }
            VStack(alignment: .leading, spacing: 6) {
                headerTitle
                referenceActions(compact: true)
            }
        }
    }

    private var headerTitle: some View {
        Label("RF SENSING", systemImage: "antenna.radiowaves.left.and.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func referenceActions(compact: Bool) -> some View {
        HStack(spacing: 6) {
            Button { session.saveReferenceTrace() } label: {
                Label(compact ? "Save Reference" : "Save Reference Trace", systemImage: "square.and.arrow.down")
            }
            .controlSize(.small)
            .disabled(session.phase != .receiving || session.spectrum == nil)
            .help("Save the current spectrum as a reference trace")
            .accessibilityLabel("Save reference trace")
            .recordingControl("saveReference")
            if session.referenceTrace != nil {
                Button { session.clearReferenceTrace() } label: {
                    Label("Clear", systemImage: "xmark.circle")
                }
                .controlSize(.small)
                .help("Clear the saved reference trace")
                .accessibilityLabel("Clear reference trace")
                .recordingControl("clearReference")
            }
        }
    }

    private func referenceRow(_ reference: SpectrumSlice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "bookmark.fill").font(.caption2).foregroundStyle(.secondary)
            Text("Reference trace · \(formatFrequencySpan(reference.centerFrequency)) · \(formatFrequencySpan(reference.sampleRate)) span")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        if let snapshot, snapshot.isValid {
            VStack(alignment: .leading, spacing: 10) {
                signalMetricsCell(snapshot)
                    .recordingControl("signalMetrics")
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        energyCell(snapshot)
                        interferenceCell(snapshot)
                        occupancyCell(snapshot)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        energyCell(snapshot)
                        interferenceCell(snapshot)
                        occupancyCell(snapshot)
                    }
                }
                allocationCell(snapshot)
            }
        } else if session.phase == .receiving {
            Text("Waiting for spectrum…")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if session.isScanning {
            Text("Sensing resumes when the scan finishes.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text("Start the receiver to see signal metrics, energy, interference, channel occupancy and estimated allocations.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func energyCell(_ snapshot: SensingSnapshot) -> some View {
        let report = snapshot.energy
        return sensingCard(title: "ENERGY", symbol: "bolt") {
            HStack(spacing: 6) {
                badge(energyStatusText(report), tint: energyTint(report))
                Spacer(minLength: 0)
                if report.active, !report.aboveThreshold, report.remainingHangSeconds > 0 {
                    Text("Hang \(String(format: "%.1f s", report.remainingHangSeconds))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            HStack(spacing: 4) {
                Text("Mean")
                Spacer(minLength: 0)
                Text(dbText(report.powerDBFS))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text("Threshold")
                Spacer(minLength: 0)
                Text(dbText(snapshot.energyThresholdDBFS))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            Text("Floor +\(numberText(snapshot.energyFloorMarginDB)) dB · min \(dbText(snapshot.energyFloorDBFS))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func interferenceCell(_ snapshot: SensingSnapshot) -> some View {
        let report = snapshot.interference
        return sensingCard(title: "INTERFERENCE", symbol: "exclamationmark.triangle") {
            HStack(spacing: 6) {
                Text(kindText(report.kind))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if report.kind != .none {
                    badge(severityText(report.severity), tint: severityTint(report.severity))
                }
            }
            if report.kind == .none {
                Text("No interference detected.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                if !report.affectedRanges.isEmpty {
                    let ranges = Array(report.affectedRanges.prefix(3))
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(ranges.indices, id: \.self) { index in
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Image(systemName: "waveform.path").font(.system(size: 9))
                                Text(rangeText(lower: ranges[index].lowerFrequencyHz, upper: ranges[index].upperFrequencyHz))
                                    .font(.caption2.monospacedDigit())
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if report.affectedRanges.count > ranges.count {
                            Text("+\(report.affectedRanges.count - ranges.count) more")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Confidence \(percentText(report.confidence))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let note = referenceNote(for: snapshot) {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func occupancyCell(_ snapshot: SensingSnapshot) -> some View {
        sensingCard(title: "CHANNEL OCCUPANCY", symbol: "chart.bar.xaxis") {
            if let occupancy = snapshot.occupancy,
               occupancy.isValid,
               !occupancy.channels.isEmpty,
               let threshold = snapshot.occupancyThresholdDBFS {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(occupancy.occupiedChannelCount)")
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                    Text("of \(occupancy.channels.count) channels occupied")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                ProgressView(value: Double(occupancy.occupiedChannelCount), total: Double(occupancy.channels.count))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(.accentColor)
                    .accessibilityLabel("Channel occupancy")
                    .accessibilityValue("\(occupancy.occupiedChannelCount) of \(occupancy.channels.count) channels occupied")
                if let busiest = occupancy.channels.max(by: { $0.occupancy < $1.occupancy }), busiest.isOccupied {
                    Text("Busiest \(rangeText(lower: busiest.startFrequencyHz, upper: busiest.endFrequencyHz)) · \(percentText(busiest.occupancy)) of bins")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No channels above threshold.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("Above \(dbText(threshold)) · \(formatFrequencySpan(snapshot.channelWidthHz)) channels")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No channel plan for this span.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func allocationCell(_ snapshot: SensingSnapshot) -> some View {
        let allocation = snapshot.allocation
        return sensingCard(title: "ALLOCATION SENSING", symbol: "square.stack.3d.up") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                badge("Experimental", tint: .orange)
                Text("Carrier clusters estimated from spectrum magnitudes")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if allocation.symbolAvailable {
                if allocation.allocations.isEmpty {
                    Text("No allocation clusters above threshold.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(allocation.allocations) { item in
                            allocationRow(item)
                        }
                        if allocation.totalAllocationCount > allocation.allocations.count {
                            Text("+\(allocation.totalAllocationCount - allocation.allocations.count) more clusters")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text(allocationFooter(allocation))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No valid OFDM symbol available from the current spectrum.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func signalMetricsCell(_ snapshot: SensingSnapshot) -> some View {
        let report = snapshot.signalStatistics
        return sensingCard(title: "SIGNAL METRICS", symbol: "chart.xyaxis.line") {
            if hasValidSignalMetrics(report) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 132), spacing: 8)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    signalMetric("Normalized entropy", value: String(format: "%.3f", report.normalizedSpectralEntropy))
                    signalMetric("Spectral flatness", value: String(format: "%.3f", report.spectralFlatness))
                    signalMetric("Spectral crest", value: String(format: "%.1f dB", report.spectralCrestFactorDB))
                    signalMetric("99% occupied bandwidth", value: formatHz(report.occupiedBandwidth99Hz))
                    signalMetric("Noise floor", value: dbText(report.noiseFloorDBFS))
                    signalMetric("Noise-relative occupancy", value: percentText(report.noiseFloorRelativeOccupancy))
                }
            } else {
                Text("Unavailable for the current spectrum.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func hasValidSignalMetrics(_ report: SignalStatisticsReport) -> Bool {
        report.isValid
            && report.normalizedSpectralEntropy.isFinite
            && (0...1).contains(report.normalizedSpectralEntropy)
            && report.spectralFlatness.isFinite
            && (0...1).contains(report.spectralFlatness)
            && report.spectralCrestFactorDB.isFinite
            && report.spectralCrestFactorDB >= 0
            && report.occupiedBandwidth99Hz.isFinite
            && report.occupiedBandwidth99Hz >= 0
            && report.noiseFloorDBFS.isFinite
            && report.noiseFloorRelativeOccupancy.isFinite
            && (0...1).contains(report.noiseFloorRelativeOccupancy)
    }

    private func signalMetric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func allocationRow(_ allocation: RecoveredAllocationSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "waveform.path").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(rangeText(lower: allocation.lowerFrequencyHz, upper: allocation.upperFrequencyHz))
                    .font(.caption.monospacedDigit().weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                badge("\(modulationText(allocation.modulation)) est.", tint: .accentColor)
                    .help("Heuristic modulation estimate from the experimental allocation probe; phase is not measured from the display FFT.")
            }
            Text("Subcarriers \(allocation.carrierRange.lowerBound)…\(allocation.carrierRange.upperBound) · \(allocation.subcarrierCount) carriers · Confidence \(percentText(allocation.confidence)) · Power \(dbText(allocation.averagePowerDBFS)) · \(snrText(allocation.snrDB))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .combine)
    }

    private func allocationFooter(_ allocation: AllocationSensingSnapshot) -> String {
        var parts = [
            "\(allocation.fftSize) bins",
            "\(spacingText(allocation.subcarrierSpacingHz)) spacing",
        ]
        if let noiseFloor = allocation.noiseFloorDBFS, noiseFloor.isFinite {
            parts.append("floor \(dbText(noiseFloor))")
        }
        parts.append("clusters ≥ \(numberText(SensingDefaults.minimumAllocationSNRDB)) dB SNR")
        return parts.joined(separator: " · ")
    }

    private func sensingCard<Content: View>(
        title: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .frame(minWidth: 150, maxWidth: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func energyStatusText(_ report: EnergyReport) -> String {
        if report.active {
            return report.aboveThreshold ? "Active" : "Active · hang"
        }
        return report.aboveThreshold ? "Above threshold" : "Below threshold"
    }

    private func energyTint(_ report: EnergyReport) -> Color {
        if report.active { return .green }
        return report.aboveThreshold ? .orange : .secondary
    }

    private func kindText(_ kind: InterferenceKind) -> String {
        switch kind {
        case .none: "None"
        case .narrowband: "Narrowband"
        case .wideband: "Wideband"
        case .overload: "Overload"
        }
    }

    private func severityText(_ severity: InterferenceSeverity) -> String {
        switch severity {
        case .none: "None"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    private func severityTint(_ severity: InterferenceSeverity) -> Color {
        switch severity {
        case .none: .secondary
        case .medium: .orange
        case .high: .red
        }
    }

    private func modulationText(_ modulation: OFDMModulation) -> String {
        switch modulation {
        case .bpsk: "BPSK"
        case .qpsk: "QPSK"
        case .qam16: "16-QAM"
        case .qam64: "64-QAM"
        }
    }

    private func snrText(_ value: Double) -> String {
        value.isFinite ? String(format: "SNR %.1f dB", value) : "SNR —"
    }

    private func spacingText(_ hz: Double) -> String {
        guard hz.isFinite, hz > 0 else { return "—" }
        if hz >= 1_000_000 { return String(format: "%.3f MHz", hz / 1_000_000) }
        if hz >= 1_000 { return String(format: "%.3g kHz", hz / 1_000) }
        return String(format: "%.1f Hz", hz)
    }

    /// Explains whether the detector compared against a reference and why not when it could not.
    private func referenceNote(for snapshot: SensingSnapshot) -> String? {
        switch snapshot.referenceComparison {
        case .applied:
            return "Compared with saved reference"
        case .gridMismatch:
            return "Reference grid mismatch"
        case .bypassedByOverload:
            return "Overload takes priority over reference"
        case .none:
            switch snapshot.interference.kind {
            case .narrowband, .wideband:
                return "Unreferenced candidate · save a reference to confirm"
            case .none, .overload:
                return nil
            }
        }
    }

    private func dbText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f dBFS", value)
    }

    private func numberText(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let rounded = value.rounded()
        if abs(value - rounded) < 0.05 { return String(format: "%.0f", rounded) }
        return String(format: "%.1f", value)
    }

    private func percentText(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        return String(format: "%.0f%%", min(max(fraction, 0), 1) * 100)
    }

    private func rangeText(lower: Double, upper: Double) -> String {
        guard lower.isFinite, upper.isFinite else { return "—" }
        let width = upper - lower
        if lower >= 1_000_000 {
            return width >= 2_000
                ? String(format: "%.3f–%.3f MHz", lower / 1_000_000, upper / 1_000_000)
                : String(format: "%.6f–%.6f MHz", lower / 1_000_000, upper / 1_000_000)
        }
        if lower >= 1_000 {
            return String(format: "%.1f–%.1f kHz", lower / 1_000, upper / 1_000)
        }
        return String(format: "%.0f–%.0f Hz", lower, upper)
    }
}
