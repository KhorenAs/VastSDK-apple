//
//  VASTMediaFileSelector.swift
//  VASTSDK
//

import Foundation

/// Picks the `<MediaFile>` best suited to the current device.
///
/// Explicit limits and decoder support determine eligibility. Network and
/// surface preferences rank the alternatives within a single creative.
public struct VASTMediaFileSelector: Sendable {

    public struct Capabilities: Sendable {
        /// Container types the player can decode. Files outside this set are
        /// rejected outright — playing them would produce error 403 anyway.
        public var supportedMIMETypes: Set<String>
        public var width: Int
        public var height: Int
        /// Soft ceiling in kbps. Higher-bitrate files rank lower but stay eligible.
        public var preferredBitrate: Int?
        /// `false` on platforms without an HLS-capable pipeline.
        public var supportsStreaming: Bool
        /// Latest measured network throughput in kbps. Unknown until observed.
        public var observedBandwidth: Int?
        public var isConstrained = false
        /// Lowercase RFC 6381 codec families supported by the player.
        public var supportedCodecs = Capabilities.standardCodecs

        public init(
            supportedMIMETypes: Set<String> = Capabilities.appleDefaults,
            width: Int,
            height: Int,
            preferredBitrate: Int? = nil,
            supportsStreaming: Bool = true
        ) {
            self.supportedMIMETypes = supportedMIMETypes
            self.width = width
            self.height = height
            self.preferredBitrate = preferredBitrate
            self.supportsStreaming = supportsStreaming
        }

        /// Common AVC, MPEG-4 and audio declarations. VASTKit adds newer
        /// codecs when the device has the corresponding decoder.
        public static let standardCodecs: Set<String> = [
            "avc1", "avc3", "avc", "h264", "mp4v", "mpeg4", "mp4a", "aac", "ac-3", "ec-3",
        ]

        /// What AVFoundation will play without extra work.
        public static let appleDefaults: Set<String> = [
            "video/mp4", "video/quicktime", "video/x-m4v", "video/3gpp",
            "application/x-mpegurl", "application/vnd.apple.mpegurl",
        ]
    }

    public init() {}

    /// - Throws: `VASTError.noSupportedMediaFile` (403) when nothing is playable.
    public func select(
        from files: [VASTAd.MediaFile],
        capabilities: Capabilities
    ) throws -> VASTAd.MediaFile {
        guard let first = candidates(from: files, capabilities: capabilities).first else {
            throw VASTError.noSupportedMediaFile
        }
        return first
    }

    /// Ordered, URL-distinct attempts for one creative, including the first.
    /// A stable sort leaves equal candidates in document order.
    public func candidates(
        from files: [VASTAd.MediaFile],
        capabilities: Capabilities,
        policy: VASTMediaSelectionPolicy = .init()
    ) -> [VASTAd.MediaFile] {
        let resolution = policy.resolutionLimit(on: capabilities)
        let width = Double(max(1, min(capabilities.width, resolution?.width ?? Int.max)))
        let height = Double(max(1, min(capabilities.height, resolution?.height ?? Int.max)))
        var ceilings = [capabilities.preferredBitrate, policy.bitrateLimit(on: capabilities)]
            .compactMap { $0 }.filter { $0 > 0 }.map(Double.init)
        if policy.automaticBandwidthDetection, let kbps = capabilities.observedBandwidth, kbps > 0 {
            ceilings.append(Double(kbps) * 0.8)
        }
        let ceiling = ceilings.min()
        var ranked = files.compactMap { file -> (file: VASTAd.MediaFile, tier: Int, cost: Double)? in
            let type = file.containerType
            guard capabilities.supportedMIMETypes.contains(type),
                  capabilities.supportsStreaming || (file.delivery != .streaming && !file.isHLS),
                  file.supportsCodecs(in: capabilities.supportedCodecs)
            else { return nil }
            if !file.isHLS {
                if let max = policy.maximumBitrate, max > 0,
                   [file.bitrate, file.maxBitrate, file.minBitrate].contains(where: { ($0 ?? 0) > max }) {
                    return nil
                }
                if let max = policy.maximumResolution, max.width > 0, max.height > 0,
                   (file.width ?? 0) > max.width || (file.height ?? 0) > max.height {
                    return nil
                }
            }

            let tier = file.isHLS == policy.preferAdaptiveStreaming ? 0 : 2
            let cost = cost(file, width: width, height: height, ceiling: ceiling)
            return (file, tier + (file.isHLS || type == "video/mp4" ? 0 : 1), cost)
        }.sorted { ($0.tier, $0.cost) < ($1.tier, $1.cost) }

        // Alternative masters often share a failure mode. Reserve the first
        // retry for the best independent MP4, even with a one-retry budget.
        if let first = ranked.first?.file, first.isHLS,
           let index = ranked.firstIndex(where: { $0.file.containerType == "video/mp4" && $0.file.url != first.url }),
           index > 1 {
            let fallback = ranked.remove(at: index)
            ranked.insert(fallback, at: 1)
        }

        var seen = Set<URL>()
        var result: [VASTAd.MediaFile] = []
        let additional = policy.enableFallback ? max(0, policy.maximumFallbackAttempts) : 0
        for candidate in ranked where seen.insert(candidate.file.url).inserted {
            result.append(candidate.file)
            if result.count > additional { break }
        }
        return result
    }

    private func cost(_ file: VASTAd.MediaFile, width: Double, height: Double, ceiling: Double?) -> Double {
        var score = file.url.scheme?.lowercased() == "http" ? 0.25 : 0
        // A master playlist's dimensions and bitrate describe no single fixed
        // stream. AVPlayer selects the variant under the supplied limits.
        guard !file.isHLS else { return score }

        if let w = file.width, let h = file.height, w > 0, h > 0 {
            let x = Double(w) / width
            let y = Double(h) / height
            // Aspect fit scales by the more constrained axis. Prefer a file
            // filling the surface and penalize upscaling more than downscaling.
            let ratio = max(x, y)
            score += ratio >= 1 ? ratio - 1 : (1 - ratio) * 2
            score += 1 - min(x, y) / ratio
        } else {
            score += 0.5
        }

        if let ceiling, let bitrate = effectiveBitrate(file) {
            score += max(0, bitrate / ceiling - 1) * 2
        }
        return score
    }

    private func effectiveBitrate(_ file: VASTAd.MediaFile) -> Double? {
        if let value = file.bitrate, value > 0 { return Double(value) }
        let range = [file.minBitrate, file.maxBitrate].compactMap { $0 }.filter { $0 > 0 }
        return range.isEmpty ? nil : range.map(Double.init).reduce(0, +) / Double(range.count)
    }
}

extension VASTAd.MediaFile {
    fileprivate var containerType: String {
        String(mimeType.prefix { $0 != ";" }).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    package var isHLS: Bool {
        containerType == "application/x-mpegurl" || containerType == "application/vnd.apple.mpegurl"
    }

    fileprivate func supportsCodecs(in supported: Set<String>) -> Bool {
        var hints = [codec].compactMap { $0 }
        for parameter in mimeType.split(separator: ";").dropFirst() {
            let parts = parameter.split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "codecs" {
                hints.append(String(parts[1]))
            }
        }
        return hints.allSatisfy { hint in
            hint.lowercased().split(separator: ",").allSatisfy { value in
                let token = value.trimmingCharacters(in: CharacterSet(charactersIn: " \"'\r\n\t"))
                    .replacingOccurrences(of: "h.26", with: "h26")
                let family = String(token.prefix { $0 != "." })
                return token.isEmpty || supported.contains(family)
            }
        }
    }
}
