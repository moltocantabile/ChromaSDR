import Foundation

/// Stateful receiver demodulator. Instances are not Sendable: use one per
/// receiver and invoke it serially from that receiver's DSP path.
public final class Demodulator {
    private static let outputSampleRate = 48_000.0
    private static let intermediateSampleRate = 96_000.0
    private static let wfmChannelSampleRate = 384_000.0
    private static let fmDeviationHz = 5_000.0

    private var inputRate = 0.0
    private var currentMode: DemodulationMode?
    private var preDecimator: CICDecimator?
    private var channelFilter: PolyphaseComplexResampler?
    private var outputFilter: PolyphaseComplexResampler?
    private var wfmDiscriminatorResampler: PolyphaseComplexResampler?
    private var discriminatorRate = 0.0
    private var wfmHistory: (previous: Float, older: Float) = (0, 0)
    private var wfmSquelchOpen = false
    private var weakFM = false
    private var weakPower: Float = 0
    private var rdsPower: Float = 0
    private var weakPowerVariance: Float = 0
    private var musicDiscriminator = MusicDiscriminator()
    private var weakPilotMeter: WeakFMPilotMeter?
    private var audioConfiguration: AudioDSPConfiguration?
    private var audioDSP: AudioDSP?
    private var audioTransition: (previous: AudioDSP?, frames: Int)?
    private var nfmConfiguration: NFMConfiguration?
    private var nfmDetector: NFMDetector?
    private var nfmCenterFrequency: Double?
    private var nfmNextSampleIndex: UInt64?
    private var nfmHasIndexedSamples = false
    private var wfmStereoDecoder: WFMStereoDecoder?
    private var rdsTap: RDSTap?
    private var wfmCenterFrequency: Double?
    private var wfmNextSampleIndex: UInt64?
    private var wfmHasIndexedSamples = false
    private var vfoTunedFrequency: Double?
    // A changing receive Doppler offset adjusts the oscillator slope. The dial
    // frequency remains the continuity key for the filters and packet decoders.
    package var dopplerOffsetHz: Double = 0
    private var vfoReceiverCenterFrequency: Double?
    private var vfoSampleRate: Double?
    private var vfoNextSampleIndex: UInt64?
    private var vfoHasIndexedSamples = false
    private var translationCosine = 1.0
    private var translationSine = 0.0
    private var translationStepCosine = 1.0
    private var translationStepSine = 0.0
    private var translationSamples = 0

    public private(set) var nfmState = NFMState()
    public private(set) var wfmStereoStatus = WFMStereoStatus()
    public private(set) var rdsState = RDSState()

    private var dcPreviousI: Float = 0
    private var dcPreviousQ: Float = 0
    private var dcOutputI: Float = 0
    private var dcOutputQ: Float = 0
    private var envelopePreviousInput: Float = 0
    private var envelopePreviousOutput: Float = 0
    private var samCarrierTracker = SAMCarrierTracker()
    private var samCenterFrequency: Double?
    private var samNextSampleIndex: UInt64?
    private var samHasIndexedSamples = false
    private var audioPreviousInput: Float = 0
    private var audioPreviousOutput: Float = 0
    private var discriminatorPreviousI: Float = 0
    private var discriminatorPreviousQ: Float = 0
    private var deemphasisPreviousOutput: Float = 0

    public init() {}

    /// Resumes a known-frequency FM channel with explicit narrowband settings.
    public func processNFM(
        _ buffer: IQBuffer,
        squelchDBFS: Double,
        configuration: NFMConfiguration = NFMConfiguration(),
        audioConfiguration: AudioDSPConfiguration? = nil,
        tunedFrequencyHz: Double? = nil
    ) -> AudioBuffer? {
        process(
            buffer,
            mode: .fm,
            squelchDBFS: squelchDBFS,
            configuration: audioConfiguration,
            nfmConfiguration: configuration,
            tunedFrequencyHz: tunedFrequencyHz
        )
    }

    /// Discards all demodulation, filter, continuity, and NFM detection history.
    public func reset() {
        inputRate = 0
        currentMode = nil
        preDecimator = nil
        channelFilter = nil
        outputFilter = nil
        wfmDiscriminatorResampler = nil
        discriminatorRate = 0
        wfmHistory = (0, 0)
        wfmSquelchOpen = false
        weakFM = false
        weakPower = 0
        musicDiscriminator = MusicDiscriminator()
        rdsPower = 0
        weakPowerVariance = 0
        weakPilotMeter = nil
        audioConfiguration = nil
        audioDSP = nil
        audioTransition = nil
        nfmConfiguration = nil
        nfmDetector = nil
        nfmState = NFMState()
        wfmStereoDecoder = nil
        wfmStereoStatus = WFMStereoStatus()
        rdsTap = nil
        rdsState = RDSState()
        dcPreviousI = 0
        dcPreviousQ = 0
        dcOutputI = 0
        dcOutputQ = 0
        envelopePreviousInput = 0
        envelopePreviousOutput = 0
        audioPreviousInput = 0
        audioPreviousOutput = 0
        discriminatorPreviousI = 0
        discriminatorPreviousQ = 0
        deemphasisPreviousOutput = 0
        resetSAMTracking()
        resetNFMTracking()
        resetWFMTracking()
        resetVFOTranslation()
    }

    /// Demodulates the complete buffer as the tuned channel. A nil result means
    /// raw mode, invalid input/configuration, or a carrier below the requested squelch.
    public func process(
        _ buffer: IQBuffer,
        mode: DemodulationMode,
        squelchDBFS: Double,
        configuration: AudioDSPConfiguration? = nil,
        nfmConfiguration: NFMConfiguration? = nil,
        tunedFrequencyHz: Double? = nil
    ) -> AudioBuffer? {
        if tunedFrequencyHz == nil { resetVFOTranslation() }
        guard mode != .raw, buffer.count > 0, buffer.samples.count.isMultiple(of: 2),
               buffer.sampleRate.isFinite, buffer.sampleRate > 0,
               buffer.sampleRate <= 61_440_000,
               tunedFrequencyHz?.isFinite ?? true,
               tunedFrequencyHz == nil || buffer.centerFrequency.isFinite,
               nfmConfiguration == nil || mode == .fm else {
            resetVFOTranslation()
            if mode == .sam { resetSAMTracking() }
            resetNFMDetection()
            resetWFMStereo()
            resetWFMTracking()
            return nil
        }
        for sample in buffer.samples where !sample.isFinite {
            resetVFOTranslation()
            if mode == .sam { resetSAMTracking() }
            resetNFMDetection()
            resetWFMStereo()
            resetWFMTracking()
            return nil
        }
        do {
            try configuration?.validate()
            try nfmConfiguration?.validate()
        } catch {
            resetVFOTranslation()
            if mode == .sam { resetSAMTracking() }
            resetNFMDetection()
            resetWFMStereo()
            resetWFMTracking()
            return nil
        }

        let inputBuffer: IQBuffer
        if let tunedFrequencyHz {
            prepareVFOTranslation(for: buffer, mode: mode, tunedFrequencyHz: tunedFrequencyHz)
            inputBuffer = translateToVFO(buffer, tunedFrequencyHz: tunedFrequencyHz)
        } else {
            inputBuffer = buffer
        }
        let useWeakFM = mode == .wfm && configuration?.weakFM == true
        if inputRate != inputBuffer.sampleRate || currentMode != mode || useWeakFM != weakFM {
            weakFM = useWeakFM
            configure(sampleRate: inputBuffer.sampleRate, mode: mode)
        }
        if mode == .wfm, prepareWFMTracking(for: inputBuffer) {
            configure(sampleRate: inputBuffer.sampleRate, mode: mode)
        }
        if mode == .sam {
            prepareSAMTracking(for: inputBuffer)
        }
        if nfmConfiguration != self.nfmConfiguration {
            self.nfmConfiguration = nfmConfiguration
            nfmDetector = nfmConfiguration.map { NFMDetector(configuration: $0) }
            nfmState = NFMState()
            deemphasisPreviousOutput = 0
            resetNFMTracking()
        }
        if mode == .fm, nfmConfiguration != nil, prepareNFMTracking(for: inputBuffer) {
            configure(sampleRate: inputBuffer.sampleRate, mode: mode)
            nfmDetector?.reset()
        }
        // The receiver shares settings across slices. Preserve other modes' audio history
        // when the listener changes only the WFM channel filter.
        var activeConfiguration = configuration
        activeConfiguration?.weakFM = useWeakFM
        if !useWeakFM { activeConfiguration?.noiseReduction?.profile = .standard }
        if audioConfiguration != activeConfiguration {
            let prior = audioConfiguration?.noiseReduction
            let next = activeConfiguration?.noiseReduction
            if useWeakFM && wfmSquelchOpen && (prior != nil || next != nil) {
                // On rapid edits keep the last audible stage until the newest is ready.
                if audioTransition == nil { audioTransition = (audioDSP, 0) }
                audioTransition?.frames = 0
            }
            if prior?.profile != .music || next?.profile != .music
                || prior?.reductionDB == 0 || next?.reductionDB == 0 {
                musicDiscriminator = MusicDiscriminator()
            }
            audioConfiguration = activeConfiguration
            audioDSP = activeConfiguration.flatMap { config in
                config.isPassthrough ? nil : AudioDSP(configuration: config)
            }
        }
        guard let outputFilter, mode == .wfm || channelFilter != nil else {
            return nil
        }

        let intermediateRate = min(Self.intermediateSampleRate, inputBuffer.sampleRate)
        let blankedInput = audioDSP?.processIQ(inputBuffer.samples) ?? inputBuffer.samples
        let channelInput = preDecimator?.process(blankedInput) ?? blankedInput
        var channel: (real: [Float], imaginary: [Float])
        if let channelFilter {
            channel = channelFilter.process(channelInput)
            if mode == .wfm && channel.real.isEmpty { return nil }
        } else {
            channel = (
                stride(from: 0, to: channelInput.count, by: 2).map { channelInput[$0] },
                stride(from: 1, to: channelInput.count, by: 2).map { channelInput[$0] }
            )
        }
        let dcFeedback = Float(exp(-2 * Double.pi * 20 / discriminatorRate))
        var carrierSum = 0.0
        for index in channel.real.indices {
            let i = channel.real[index]
            let q = channel.imaginary[index]
            carrierSum += Double(i * i + q * q)
            if mode == .am || mode == .sam || mode == .dsb || mode == .wfm {
                continue
            }
            let blockedI = i - dcPreviousI + dcFeedback * dcOutputI
            let blockedQ = q - dcPreviousQ + dcFeedback * dcOutputQ
            dcPreviousI = i
            dcPreviousQ = q
            dcOutputI = blockedI
            dcOutputQ = blockedQ
            channel.real[index] = blockedI
            channel.imaginary[index] = blockedQ
        }
        let meanCarrierAmplitude = carrierSum > 0
            ? sqrt(carrierSum / Double(channel.real.count)) : 0
        let carrierDBFS = 20 * log10(max(meanCarrierAmplitude, 1e-12))
        let threshold = squelchDBFS.isNaN ? -.infinity : min(max(squelchDBFS, -200), 20)
        guard meanCarrierAmplitude > 0, carrierDBFS >= threshold else {
            if mode == .sam { resetSAMTracking() }
            resetNFMDetection()
            // Keep the channel FIR running so even single-sample buffers can open squelch.
            if mode == .wfm && wfmSquelchOpen {
                configureOutput(mode: mode, intermediateRate: intermediateRate)
            }
            return nil
        }
        if mode == .wfm { wfmSquelchOpen = true }

        var audioReal: [Float]
        var weakFMDepth: [Float] = []
        var wfmMultiplex: [Float]?
        switch mode {
        case .dsb:
            var interleaved = [Float](repeating: 0, count: channel.real.count * 2)
            for index in channel.real.indices {
                // Fixed zero-phase coherent carrier: real(z) preserves DSB audio polarity.
                interleaved[index * 2] = channel.real[index]
            }
            audioReal = outputFilter.process(interleaved).real
        case .am, .sam:
            var envelope = [Float](repeating: 0, count: channel.real.count)
            let feedback = Float(exp(-2 * Double.pi * 20 / intermediateRate))
            for index in channel.real.indices {
                var value = sqrt(channel.real[index] * channel.real[index]
                    + channel.imaginary[index] * channel.imaginary[index])
                if mode == .sam {
                    let tracked = samCarrierTracker.process(
                        real: channel.real[index],
                        imaginary: channel.imaginary[index],
                        sampleRate: intermediateRate
                    )
                    if tracked.locked {
                        value = tracked.real
                    }
                }
                let blocked = value - envelopePreviousInput + feedback * envelopePreviousOutput
                envelope[index] = blocked
                envelopePreviousInput = value
                envelopePreviousOutput = blocked
            }
            var interleaved = [Float](repeating: 0, count: envelope.count * 2)
            for index in envelope.indices {
                interleaved[index * 2] = envelope[index]
            }
            audioReal = outputFilter.process(interleaved).real
        case .fm, .wfm:
            var interleaved = [Float](repeating: 0, count: channel.real.count * 2)
            let deviation = nfmConfiguration?.deviationHz ?? (mode == .wfm ? 75_000.0 : Self.fmDeviationHz)
            let gain = discriminatorRate / (2 * Double.pi * deviation)
            let tracking = Float(min(1, 1 / (0.010 * discriminatorRate)))
            let reduction = activeConfiguration?.noiseReduction
            // Ease out IF tracking on recordings with little RF headroom.
            let rateRatio = Float(discriminatorRate / 240_000)
            let amount = min(1, Float(reduction?.reductionDB ?? 0) / 12)
            let mixLimit = weakFM && reduction?.profile == .music
                ? amount * max(0, min(1, (rateRatio - 0.6) * 5)) : 0
            var rdsMultiplex = [Float](repeating: 0, count: rdsTap == nil ? 0 : channel.real.count)
            for index in channel.real.indices {
                let i = channel.real[index]
                let q = channel.imaginary[index]
                var numerator = q * discriminatorPreviousI - i * discriminatorPreviousQ
                var denominator = i * discriminatorPreviousI + q * discriminatorPreviousQ
                var sample = Float(atan2(numerator, denominator)) * Float(gain)
                if !rdsMultiplex.isEmpty {
                    // Weight the RDS tap separately. Phase increments across an I/Q fade
                    // are unreliable, but stereo and speaker audio must stay unchanged.
                    rdsPower += tracking * (i * i + q * q - rdsPower)
                    let magnitude = sqrt(numerator * numerator + denominator * denominator)
                    rdsMultiplex[index] = sample * magnitude / max(1e-20, 0.5 * rdsPower + magnitude)
                }
                if weakFM {
                    // Keep the RDS tap on the original multiplex. A coherent center
                    // line can otherwise masquerade as a strong, quiet FM carrier.
                    var input = SIMD2(i, q)
                    if mixLimit > 0 {
                        let corrected = musicDiscriminator.centered(input, tracking: tracking, amount: mixLimit)
                        let prior = musicDiscriminator.previous
                        if corrected != input || prior != SIMD2(discriminatorPreviousI, discriminatorPreviousQ) {
                            numerator = corrected.y * prior.x - corrected.x * prior.y
                            denominator = corrected.x * prior.x + corrected.y * prior.y
                            sample = atan2(numerator, denominator) * Float(gain)
                        }
                        input = corrected
                    }
                    let delta = input.x * input.x + input.y * input.y - weakPower
                    weakPower += tracking * delta
                    weakPowerVariance += tracking * (delta * delta - weakPowerVariance)
                    let depth = min(1, max(0, 2 * weakPowerVariance / max(1e-20, weakPower * weakPower) - 0.8))
                    let magnitude = sqrt(numerator * numerator + denominator * denominator)
                    let confidence = min(1, magnitude / max(1e-12, depth * weakPower))
                    sample *= confidence * (1 + 0.5 * depth)
                    if mixLimit > 0 {
                        let estimate = musicDiscriminator.process(
                            input, depth: depth, tracking: tracking, rateRatio: rateRatio
                        )
                        let mix = mixLimit * min(1, max(0, (depth - 0.1) * 4))
                        sample += mix * (estimate * Float(gain) - sample)
                    }
                    // Weak FM's real-coefficient mono filter can resample the fade estimate
                    // in its unused imaginary channel, aligned to audio across arbitrary I/Q chunks.
                    interleaved[index * 2 + 1] = depth
                }
                interleaved[index * 2] = sample
                discriminatorPreviousI = i
                discriminatorPreviousQ = q
            }
            if mode == .wfm, intermediateRate == WFMStereoDecoder.inputSampleRate {
                if discriminatorRate < inputRate {
                    // A phase difference averages the multiplex over one sample. Undo
                    // the extra sinc droop from decimation to keep L+R and L−R balanced.
                    let ratio = Float(discriminatorRate / inputRate)
                    let correction = (1 - ratio * ratio) / 24
                    var (previous, older) = wfmHistory
                    for index in stride(from: 0, to: interleaved.count, by: 2) {
                        let current = interleaved[index]
                        interleaved[index] = previous + correction * (2 * previous - older - current)
                        older = previous
                        previous = current
                    }
                    wfmHistory = (previous, older)
                }
                // Tap RDS before the 96 kHz stereo path removes the 57 kHz subcarrier.
                rdsTap?.process(rdsMultiplex, sampleRate: discriminatorRate)
                rdsState = rdsTap?.state ?? RDSState()
                if weakFM {
                    weakPilotMeter?.process(stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] })
                    wfmStereoStatus = WFMStereoStatus(pilotContrastDB: weakPilotMeter?.contrastDB)
                    let filtered = outputFilter.process(interleaved)
                    audioReal = filtered.real
                    weakFMDepth = filtered.imaginary
                } else {
                    wfmMultiplex = wfmDiscriminatorResampler?.process(interleaved).real ??
                        stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] }
                    audioReal = []
                }
            } else {
                let filtered = outputFilter.process(interleaved)
                audioReal = filtered.real
                if weakFM { weakFMDepth = filtered.imaginary }
            }
        case .usb, .lsb, .cw:
            audioReal = outputFilter.process(interleave(channel)).real
        case .raw:
            return nil
        }

        if mode == .wfm, let wfmStereoDecoder, let wfmMultiplex {
            guard !wfmMultiplex.isEmpty else { return nil }
            let stereo = wfmStereoDecoder.process(wfmMultiplex)
            wfmStereoStatus = wfmStereoDecoder.status
            var samples = stereo.samples
            audioDSP?.processAudio(&samples, channelCount: 2)
            AudioLimiter.process(&samples)
            return AudioBuffer(samples: samples, sampleRate: Self.outputSampleRate, channelLayout: .stereo)
        }

        if mode == .fm, let nfmDetector {
            nfmState = nfmDetector.process(audioReal)
        }
        let feedback = Float(exp(-2 * Double.pi * 20 / Self.outputSampleRate))
        for index in audioReal.indices {
            let value = audioReal[index]
            let blocked = value - audioPreviousInput + feedback * audioPreviousOutput
            audioPreviousInput = value
            audioPreviousOutput = blocked
            audioReal[index] = blocked
        }
        if mode == .wfm || mode == .fm {
            let cutoffHz = nfmConfiguration?.deEmphasis.cutoffHz ?? 2_122
            let feedback = Float(exp(-2 * Double.pi * cutoffHz / Self.outputSampleRate))
            for index in audioReal.indices {
                let value = feedback * deemphasisPreviousOutput
                    + (1 - feedback) * audioReal[index]
                deemphasisPreviousOutput = value
                audioReal[index] = value
            }
        }
        processMonoAudio(&audioReal, weakFMDepth: weakFMDepth)
        AudioLimiter.process(&audioReal)
        if mode == .fm, nfmConfiguration != nil, !nfmState.squelchOpen {
            return nil
        }
        if mode == .wfm {
            var stereo = [Float](repeating: 0, count: audioReal.count * 2)
            for index in audioReal.indices {
                stereo[index * 2] = audioReal[index]
                stereo[index * 2 + 1] = audioReal[index]
            }
            return AudioBuffer(samples: stereo, sampleRate: Self.outputSampleRate, channelLayout: .stereo)
        }
        return AudioBuffer(samples: audioReal, sampleRate: Self.outputSampleRate)
    }

    private func processMonoAudio(_ samples: inout [Float], weakFMDepth: [Float]) {
        guard let transition = audioTransition else {
            audioDSP?.processAudio(&samples, weakFMDepth: weakFMDepth)
            return
        }
        let ready = audioDSP?.warmupFrames ?? 0
        let fade = 192 // 4 ms at 48 kHz.
        let count = min(samples.count, ready + fade - transition.frames)
        var previous = Array(samples.prefix(count))
        transition.previous?.processAudio(&previous, weakFMDepth: Array(weakFMDepth.prefix(count)))
        audioDSP?.processAudio(&samples, weakFMDepth: weakFMDepth)
        for index in previous.indices {
            let mix = Float(max(0, transition.frames + index + 1 - ready)) / Float(fade)
            samples[index] = previous[index] + mix * (samples[index] - previous[index])
        }
        if transition.frames + count == ready + fade {
            audioTransition = nil
        } else {
            audioTransition?.frames += count
        }
    }

    private func prepareVFOTranslation(for buffer: IQBuffer, mode: DemodulationMode, tunedFrequencyHz: Double) {
        var needsReset = buffer.discontinuity
            || vfoTunedFrequency != tunedFrequencyHz
            || vfoReceiverCenterFrequency != buffer.centerFrequency
            || vfoSampleRate != buffer.sampleRate
            || inputRate != buffer.sampleRate
            || currentMode != mode
        if let first = buffer.firstSampleIndex {
            if vfoHasIndexedSamples, let expected = vfoNextSampleIndex, first != expected {
                needsReset = true
            }
        } else if vfoHasIndexedSamples {
            needsReset = true
        }
        if needsReset { reset() }

        vfoTunedFrequency = tunedFrequencyHz
        vfoReceiverCenterFrequency = buffer.centerFrequency
        vfoSampleRate = buffer.sampleRate
        vfoNextSampleIndex = buffer.firstSampleIndex.map { $0 &+ UInt64(buffer.count) }
        vfoHasIndexedSamples = buffer.firstSampleIndex != nil
    }

    private func translateToVFO(_ buffer: IQBuffer, tunedFrequencyHz: Double) -> IQBuffer {
        let offsetHz = tunedFrequencyHz - buffer.centerFrequency + dopplerOffsetHz
        guard offsetHz != 0 || translationCosine != 1 || translationSine != 0 else {
            return IQBuffer(
                samples: buffer.samples,
                sampleRate: buffer.sampleRate,
                centerFrequency: tunedFrequencyHz,
                firstSampleIndex: buffer.firstSampleIndex,
                discontinuity: buffer.discontinuity
            )
        }

        let step = -2 * Double.pi * offsetHz / buffer.sampleRate
        translationStepCosine = cos(step)
        translationStepSine = sin(step)
        var translated = [Float](repeating: 0, count: buffer.samples.count)
        for index in stride(from: 0, to: buffer.samples.count, by: 2) {
            let i = Double(buffer.samples[index])
            let q = Double(buffer.samples[index + 1])
            translated[index] = Float(i * translationCosine - q * translationSine)
            translated[index + 1] = Float(i * translationSine + q * translationCosine)
            let nextCosine = translationCosine * translationStepCosine
                - translationSine * translationStepSine
            translationSine = translationCosine * translationStepSine
                + translationSine * translationStepCosine
            translationCosine = nextCosine
            translationSamples += 1
            if translationSamples == 4_096 {
                let norm = hypot(translationCosine, translationSine)
                translationCosine /= norm
                translationSine /= norm
                translationSamples = 0
            }
        }
        return IQBuffer(
            samples: translated,
            sampleRate: buffer.sampleRate,
            centerFrequency: tunedFrequencyHz,
            firstSampleIndex: buffer.firstSampleIndex,
            discontinuity: buffer.discontinuity
        )
    }

    private func resetVFOTranslation() {
        vfoTunedFrequency = nil
        vfoReceiverCenterFrequency = nil
        vfoSampleRate = nil
        vfoNextSampleIndex = nil
        vfoHasIndexedSamples = false
        translationCosine = 1
        translationSine = 0
        translationStepCosine = 1
        translationStepSine = 0
        translationSamples = 0
    }

    private func configure(sampleRate: Double, mode: DemodulationMode) {
        if inputRate != sampleRate || currentMode != mode { resetWFMTracking() }
        inputRate = sampleRate
        currentMode = mode
        let intermediateRate = min(Self.intermediateSampleRate, sampleRate)
        discriminatorRate = mode == .wfm ? min(weakFM ? 240_000 : Self.wfmChannelSampleRate, sampleRate) : intermediateRate
        if mode != .wfm, sampleRate > 4_096_000 {
            let factor = min(max(Int((sampleRate / 384_000).rounded()), 2), 1_024)
            preDecimator = CICDecimator(factor: factor, inputRate: sampleRate)
        } else {
            preDecimator = nil
        }
        let channelInputRate = sampleRate / Double(preDecimator?.factor ?? 1)
        if mode == .wfm {
            // Select the translated station before squelch and nonlinear FM detection.
            // Keep the usual 80–120 kHz transition unless the listener requests a narrower IF.
            let transitionHz = weakFM ? 24_000.0 : 40_000.0
            channelFilter = weakFM || sampleRate > 240_000 ? PolyphaseComplexResampler(
                inputRate: sampleRate,
                outputRate: discriminatorRate,
                band: .init(cutoffHz: weakFM ? 58_000 : 100_000, minimumTapCount: Int(ceil(4 * sampleRate / transitionHz)))
            ) : nil
        } else {
            channelFilter = PolyphaseComplexResampler(
                inputRate: channelInputRate,
                outputRate: intermediateRate,
                band: .init(cutoffHz: min(20_000, sampleRate * 0.45))
            )
        }

        configureOutput(mode: mode, intermediateRate: intermediateRate)
    }

    private func configureOutput(mode: DemodulationMode, intermediateRate: Double) {
        wfmStereoDecoder = nil
        wfmStereoStatus = WFMStereoStatus()
        rdsTap = nil
        rdsState = RDSState()
        wfmDiscriminatorResampler = nil
        wfmHistory = (0, 0)
        wfmSquelchOpen = false
        audioTransition = nil
        weakPower = 0
        musicDiscriminator = MusicDiscriminator()
        rdsPower = 0
        weakPowerVariance = 0
        // Below the 70 kHz transition edge on either side, aliases can mimic a pilot.
        weakPilotMeter = weakFM && discriminatorRate >= 140_000
            ? WeakFMPilotMeter(sampleRate: discriminatorRate) : nil
        let band: PolyphaseComplexResampler.Bandpass
        switch mode {
        case .fm:
            band = .init(cutoffHz: min(12_500, intermediateRate * 0.45), minimumTapCount: 129)
        case .wfm:
            band = weakFM ? .init(cutoffHz: 5_000, minimumTapCount: 257)
                : .init(cutoffHz: min(20_000, intermediateRate * 0.45), minimumTapCount: 193)
        case .am, .sam, .dsb:
            band = .init(cutoffHz: min(10_000, intermediateRate * 0.45), minimumTapCount: 129)
        case .usb:
            band = .init(
                cutoffHz: min(1_700, intermediateRate * 0.225),
                centerHz: min(1_700, intermediateRate * 0.2),
                minimumTapCount: Int((10 * intermediateRate / 1_700).rounded(.up))
            )
        case .lsb:
            band = .init(
                cutoffHz: min(1_700, intermediateRate * 0.225),
                centerHz: -min(1_700, intermediateRate * 0.2),
                minimumTapCount: Int((10 * intermediateRate / 1_700).rounded(.up))
            )
        case .cw:
            band = .init(
                cutoffHz: min(250, intermediateRate * 0.225),
                centerHz: min(700, intermediateRate * 0.15),
                minimumTapCount: Int((6 * intermediateRate / 250).rounded(.up))
            )
        case .raw:
            return
        }
        outputFilter = PolyphaseComplexResampler(
            inputRate: weakFM ? discriminatorRate : intermediateRate,
            outputRate: Self.outputSampleRate,
            band: band
        )
        if mode == .wfm, intermediateRate == WFMStereoDecoder.inputSampleRate {
            rdsTap = RDSTap()
            if !weakFM { wfmStereoDecoder = WFMStereoDecoder() }
            if !weakFM && discriminatorRate > WFMStereoDecoder.inputSampleRate {
                wfmDiscriminatorResampler = PolyphaseComplexResampler(
                    inputRate: discriminatorRate,
                    outputRate: WFMStereoDecoder.inputSampleRate,
                    band: .init(cutoffHz: 45_000, minimumTapCount: discriminatorRate > 192_000 ? 257 : 129)
                )
            }
        }

        dcPreviousI = 0
        dcPreviousQ = 0
        dcOutputI = 0
        dcOutputQ = 0
        envelopePreviousInput = 0
        envelopePreviousOutput = 0
        audioPreviousInput = 0
        audioPreviousOutput = 0
        discriminatorPreviousI = 0
        discriminatorPreviousQ = 0
        deemphasisPreviousOutput = 0
        resetSAMTracking()
        resetNFMDetection()
        resetNFMTracking()
        audioDSP = audioConfiguration.flatMap { config in
            config.isPassthrough ? nil : AudioDSP(configuration: config)
        }
    }

    private struct MusicDiscriminator {
        private(set) var previous = SIMD2<Float>.zero
        private var older = SIMD2<Float>.zero
        private var lastFiltered = SIMD2<Float>.zero
        private var power: Float = 0

        private var rawPrevious = SIMD2<Float>.zero
        private var center = SIMD2<Float>.zero
        private var meanPower: Float = 0
        private var meanSquarePower: Float = 0
        private var correlation: Float = 0
        private var weight: Float = 0
        private var centerFraction: Float = 0
        private var coherence: Float = 0

        private var phaseStep: Float = 0
        private var first = SIMD2<Float>.zero
        private var second = SIMD2<Float>.zero

        mutating func centered(_ iq: SIMD2<Float>, tracking: Float, amount: Float) -> SIMD2<Float> {
            // Estimate the DC line and lag-one covariance over 50 ms. Normalize
            // the moments during startup so a retune does not require a warmup.
            let speed = tracking * 0.20
            weight += speed * (1 - weight)
            center += speed * (iq - center)
            let energy = iq.x * iq.x + iq.y * iq.y
            meanPower += speed * (energy - meanPower)
            meanSquarePower += speed * (energy * energy - meanSquarePower)
            correlation += speed * (iq.x * rawPrevious.x + iq.y * rawPrevious.y - correlation)
            rawPrevious = iq
            let linePower = (center.x * center.x + center.y * center.y) / weight
            centerFraction = linePower / max(meanPower, 1e-20)
            let lag = (correlation - linePower) / max(meanPower - linePower, 1e-20)
            // Filtered hiss alone is already correlated (~0.68 at 240 kS/s).
            // Track only excess coherence. A constant envelope or negligible
            // center line needs no correction, even on a sustained note.
            coherence = min(1, max(0, (lag - 0.695) * 33))
            let variance = meanSquarePower * weight / max(meanPower * meanPower, 1e-20) - 1
            let variation = min(1, max(0, (variance - 0.025) * 8))
            let line = min(1, max(0, (centerFraction - 0.045) * 12))
            return iq - amount * coherence * variation * line * center / max(0.05, weight)
        }

        mutating func process(
            _ current: SIMD2<Float>, depth: Float, tracking: Float, rateRatio: Float
        ) -> Float {
            let side = min(0.40, 0.20 + 0.25 * depth) * (rateRatio * rateRatio)
            let broad = side * (current + older) + (1 - 2 * side) * previous
            older = previous
            previous = current

            // Rotate both low-pass states by the predicted carrier advance.
            // This follows modulation instead of narrowing around a fixed tone.
            let c = cos(phaseStep), s = sin(phaseStep)
            func rotate(_ z: SIMD2<Float>) -> SIMD2<Float> {
                SIMD2(c * z.x - s * z.y, c * z.y + s * z.x)
            }
            // Widen the normalized passband at lower rates so note attacks
            // occupy a similar fraction of the tracking bandwidth in Hz.
            let alpha = 0.50 + 0.12 * max(0, depth - 0.65) + 0.4 * (1 - rateRatio)
            first = alpha * current + (1 - alpha) * rotate(first)
            second = alpha * first + (1 - alpha) * rotate(second)
            let filtered = broad + coherence * (second - broad)
            let cross = filtered.y * lastFiltered.x - filtered.x * lastFiltered.y
            let dot = filtered.x * lastFiltered.x + filtered.y * lastFiltered.y
            lastFiltered = filtered
            power += tracking * (filtered.x * filtered.x + filtered.y * filtered.y - power)
            let confidence = min(1, sqrt(cross * cross + dot * dot) / max(1e-12, depth * power))
            let angle = atan2(cross, dot)
            // Bound the predictor's response to phase slips. Scale back the
            // fade boost when tracking has restored the carrier's amplitude.
            phaseStep += (0.15 / rateRatio) * (min(1.4, max(-1.4, angle)) * confidence - phaseStep)
            let level = 1 - coherence * (0.43 * depth + min(0.25, centerFraction))
            return angle * confidence * (1 + 0.5 * depth) * level
        }
    }

    private func prepareSAMTracking(for buffer: IQBuffer) {
        var reset = buffer.discontinuity || samCenterFrequency != buffer.centerFrequency
        if let first = buffer.firstSampleIndex {
            if samHasIndexedSamples, let expected = samNextSampleIndex, first != expected {
                reset = true
            }
            samNextSampleIndex = first &+ UInt64(buffer.count)
            samHasIndexedSamples = true
        } else if samHasIndexedSamples {
            reset = true
            samNextSampleIndex = nil
            samHasIndexedSamples = false
        }
        if reset {
            samCarrierTracker.reset()
        }
        samCenterFrequency = buffer.centerFrequency
    }

    private func resetSAMTracking() {
        samCarrierTracker.reset()
        samCenterFrequency = nil
        samNextSampleIndex = nil
        samHasIndexedSamples = false
    }

    private func prepareNFMTracking(for buffer: IQBuffer) -> Bool {
        var gap = buffer.discontinuity
        if let centerFrequency = nfmCenterFrequency, centerFrequency != buffer.centerFrequency {
            gap = true
        }
        if let first = buffer.firstSampleIndex {
            if nfmHasIndexedSamples, let expected = nfmNextSampleIndex, first != expected {
                gap = true
            }
            nfmNextSampleIndex = first &+ UInt64(buffer.count)
            nfmHasIndexedSamples = true
        } else if nfmHasIndexedSamples {
            gap = true
            nfmNextSampleIndex = nil
            nfmHasIndexedSamples = false
        }
        nfmCenterFrequency = buffer.centerFrequency
        return gap
    }

    private func resetNFMTracking() {
        nfmCenterFrequency = nil
        nfmNextSampleIndex = nil
        nfmHasIndexedSamples = false
    }

    private func resetNFMDetection() {
        nfmDetector?.reset()
        nfmState = NFMState()
    }

    private func prepareWFMTracking(for buffer: IQBuffer) -> Bool {
        var gap = buffer.discontinuity
        if let centerFrequency = wfmCenterFrequency, centerFrequency != buffer.centerFrequency {
            gap = true
        }
        if let first = buffer.firstSampleIndex {
            if wfmHasIndexedSamples, let expected = wfmNextSampleIndex, first != expected {
                gap = true
            }
            wfmNextSampleIndex = first &+ UInt64(buffer.count)
            wfmHasIndexedSamples = true
        } else if wfmHasIndexedSamples {
            gap = true
            wfmNextSampleIndex = nil
            wfmHasIndexedSamples = false
        }
        wfmCenterFrequency = buffer.centerFrequency
        return gap
    }

    private func resetWFMTracking() {
        wfmCenterFrequency = nil
        wfmNextSampleIndex = nil
        wfmHasIndexedSamples = false
    }

    private func resetWFMStereo() {
        // Invalid input breaks continuity for the channel FIR and discriminator too.
        if currentMode == .wfm { reset() }
    }

    private func interleave(_ values: (real: [Float], imaginary: [Float])) -> [Float] {
        var samples = [Float](repeating: 0, count: values.real.count * 2)
        for index in values.real.indices {
            samples[index * 2] = values.real[index]
            samples[index * 2 + 1] = values.imaginary[index]
        }
        return samples
    }
}
