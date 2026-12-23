# Receiver and transmitter gaps

This source review compares ChromaSDR on December 24, 2026 with workflows in other SDR applications. The priorities reflect the effect on reception, reproducibility and operator control. See [validation](validation.md) for measured results. The checks below describe how to verify future changes.

## First priority

### Account for missing samples

The [I/Q queue](../Sources/ChromaSDRHardware/DeviceStreamState.swift#L69) assigns indices after the driver delivers samples. A continuous index can therefore hide losses upstream. In [one loaded run](validation.md#in-band-tracking-and-packed-text), the best alignment of a known sequence shifted about 1.9 seconds with no indexed gap. This observation alone cannot explain the 1.5-second symbol miss.

The app now reports [elapsed sample pace](../Sources/ChromaSDRApp/ReceiverPacing.swift#L60) in the [fundamental listener](../Sources/RTLOscillatorPack/FundamentalListener.swift#L89). Where available, compare [SoapySDR timestamps](../Sources/ChromaSDRHardware/SoapySDR.swift#L446) only when the [time flag](https://github.com/pothosware/SoapySDR/blob/master/include/SoapySDR/Constants.h) is set and surface [transmit stream status](https://github.com/pothosware/SoapySDR/blob/master/include/SoapySDR/Device.h#L398-L420). Inject a missing driver block, a queue eviction and a slow callback separately. Report each independently and leave unknown loss counts unspecified.

### Replay the same signal through the same decoder

The [player](../Sources/ChromaSDRApp/RecordingPlayer.swift#L376) offers six decoders. [Retuning](../Sources/ChromaSDRApp/RecordingPlayer.swift#L837) changes monitored audio, while its I/Q decoders still receive the original stream. The [live processor](../Sources/ChromaSDRFeatures/ReceiverProcessor.swift#L1193) also feeds VFO audio to Morse, DTMF and POCSAG decoders. [SDR++](https://github.com/AlexandreRouma/SDRPlusPlus/blob/master/source_modules/file_source/src/main.cpp) registers a file as a receiver source. Route playback through the live channel and decoder path. Verify identical events from one off-center recording, including after a seek that resets decoder state.

## Next priorities

| Operator task | Current limit | Suggested acceptance check |
| --- | --- | --- |
| Record a narrow channel for a long pass | [I/Q recording](../Sources/ChromaSDRApp/ReceiverSession.swift#L1799) takes the full input. [SigMF](../Sources/ChromaSDRFeatures/SigMF/SigMF.swift#L99) supports one capture. [SDRangel](https://github.com/f4exb/sdrangel/blob/master/plugins/channelrx/sigmffilesink/readme.md) shifts and decimates channel recordings. | Save a selected VFO at a lower rate. Reopen a two-capture file and restore frequency at the correct sample boundary. |
| Keep two audio channels separate | [Dual VFO mode](../Sources/ChromaSDRCore/VFO.swift#L57) supports two demodulators up to 3.2 MS/s. Recording and streaming follow the selected output. [RTLSDR-Airband](https://github.com/rtl-airband/RTLSDR-Airband/wiki/Configuring-channels-for-multichannel-mode) routes channels independently. | Send two tones to separate WAV or UDP outputs. Change the selected VFO and confirm both destinations retain their original tones. |
| Schedule a bounded I/Q capture | The [control API](../Sources/ChromaSDRApp/ReceiverControlAPIAdapter.swift#L48) starts audio recording. [Scripts](../Sources/ChromaSDRScripting/ScriptCommand.swift#L6) can capture I/Q. [Gqrx](https://github.com/gqrx-sdr/gqrx/blob/master/resources/remote-control.txt#L35-L59) exposes a distinct I/Q command. | Start a timed capture for one receiver through local control. Cancel it and verify a readable file and unchanged operation on another receiver. |
| Add a decoder without rebuilding the app | [Native tools](../Sources/ChromaSDRApp/NativeTools.swift#L163) receive spectrum bins. [SDRangel](https://github.com/f4exb/sdrangel/blob/master/sdrbase/plugin/plugininterface.h#L146-L170) supports channel sink plugins. | Offer opt-in, versioned read-only samples. Load a slow decoder, verify bounded buffering and uninterrupted audio, then remove it. |
| Receive a generated RTTY message | The [transmitter](../Sources/ChromaSDRCore/Duplex/TXRTTYKey.swift) generates RTTY. A matching receiver would allow a local round trip, as in [SDRangel's RTTY demodulator](https://github.com/f4exb/sdrangel/blob/master/plugins/channelrx/demodrtty/readme.md). | Decode a generated recording with letters, figures and reversed mark and space. Repeat with a small frequency offset. |
| Measure adjacent channel interference | The [sensing panel](../Sources/AnalysisPack/SensingPanel.swift#L295) reports occupied bandwidth. Its [occupancy grid](../Sources/AnalysisPack/ReceiverSensing.swift#L78) uses fixed 25 kHz channels. [SDRangel](https://www.sdrangel.org/) measures adjacent channel power. | Select channel spacing and measure a known adjacent tone relative to the main channel, then repeat at a second spacing. |
