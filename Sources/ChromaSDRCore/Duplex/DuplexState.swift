public enum DuplexState: String, Sendable, Equatable {
    case idle
    case configured
    case transmitting
    case stopped
}

public enum DuplexKillSwitchStep: String, Sendable, Equatable {
    case cancelProducerAndWatchdog
    case cancelAndStopBuffers
    case destroyBlocksAndStream
    case disableDDS
    case applyMaximumAttenuation
    case destroyContext
}
