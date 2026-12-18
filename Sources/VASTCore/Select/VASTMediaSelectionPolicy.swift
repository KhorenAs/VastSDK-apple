//
//  VASTMediaSelectionPolicy.swift
//  VASTSDK
//

/// Media preferences for a linear creative. Bitrates use decimal kbps and
/// dimensions use physical pixels, matching VAST MediaFile attributes.
public struct VASTMediaSelectionPolicy: Sendable, Equatable {
    public struct Resolution: Sendable, Equatable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public enum DataSaver: Sendable, Equatable {
        /// Follow Low Data Mode on the current network path.
        case auto
        case on
        case off
    }

    /// Prefer HLS, or prefer a single file when false.
    public var preferAdaptiveStreaming: Bool
    /// Use an existing player throughput observation when available.
    public var automaticBandwidthDetection: Bool
    /// Reject known progressive bitrates above this value and limit HLS.
    public var maximumBitrate: Int?
    /// Reject known progressive dimensions above these values and limit HLS.
    public var maximumResolution: Resolution?
    public var enableFallback: Bool
    /// Additional distinct URLs allowed if startup fails. Zero tries only the first.
    public var maximumFallbackAttempts: Int
    public var dataSaver: DataSaver

    public init(
        preferAdaptiveStreaming: Bool = true,
        automaticBandwidthDetection: Bool = true,
        maximumBitrate: Int? = nil,
        maximumResolution: Resolution? = nil,
        enableFallback: Bool = true,
        maximumFallbackAttempts: Int = 2,
        dataSaver: DataSaver = .auto
    ) {
        self.preferAdaptiveStreaming = preferAdaptiveStreaming
        self.automaticBandwidthDetection = automaticBandwidthDetection
        self.maximumBitrate = maximumBitrate
        self.maximumResolution = maximumResolution
        self.enableFallback = enableFallback
        self.maximumFallbackAttempts = maximumFallbackAttempts
        self.dataSaver = dataSaver
    }

    package func savesData(on capabilities: VASTMediaFileSelector.Capabilities) -> Bool {
        dataSaver == .on || (dataSaver == .auto && capabilities.isConstrained)
    }

    package func bitrateLimit(on capabilities: VASTMediaFileSelector.Capabilities) -> Int? {
        let limit = maximumBitrate.flatMap { $0 > 0 ? $0 : nil }
        return savesData(on: capabilities) ? min(limit ?? 1_500, 1_500) : limit
    }

    package func resolutionLimit(on capabilities: VASTMediaFileSelector.Capabilities) -> Resolution? {
        let limit = maximumResolution.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        guard savesData(on: capabilities) else { return limit }
        let portrait = capabilities.height > capabilities.width
        let width = portrait ? 480 : 854
        let height = portrait ? 854 : 480
        return Resolution(width: min(width, limit?.width ?? width), height: min(height, limit?.height ?? height))
    }
}
