import Foundation

/// Timing and peak level for a finite burst or one block of a continuous stream.
public struct TXWaveform: Sendable, Equatable {
    public let id: UUID
    public let sampleRate: Double
    public let peakDBFS: Double
    public let durationSeconds: Double

    public init(
        id: UUID = UUID(),
        sampleRate: Double,
        peakDBFS: Double = -10,
        durationSeconds: Double = 0.1
    ) {
        self.id = id
        self.sampleRate = sampleRate
        self.peakDBFS = peakDBFS
        self.durationSeconds = durationSeconds
    }
}

public struct TransmitConfiguration: Sendable, Equatable {
    public let id: UUID
    public let device: DeviceDescriptor
    public let sessionID: UUID
    public let loHz: Double
    public let sampleRate: Double
    public let bandwidthHz: Double
    public let attenuationDB: Double
    public let externalAttenuationDB: Double?
    public let antenna: String?
    public let waveform: TXWaveform

    public init(
        id: UUID = UUID(),
        device: DeviceDescriptor,
        sessionID: UUID = UUID(),
        loHz: Double,
        sampleRate: Double,
        bandwidthHz: Double,
        attenuationDB: Double = -40,
        externalAttenuationDB: Double? = nil,
        waveform: TXWaveform,
        antenna: String? = nil
    ) {
        self.id = id
        self.device = device
        self.sessionID = sessionID
        self.loHz = loHz
        self.sampleRate = sampleRate
        self.bandwidthHz = bandwidthHz
        self.attenuationDB = attenuationDB
        self.externalAttenuationDB = externalAttenuationDB
        self.waveform = waveform
        self.antenna = antenna
    }
}
