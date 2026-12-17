import Foundation
import VASTCore

/// One host-owned adapter. The player provides observations and sends VAST
/// trackers. Verification resources are executed only by the external adapter.
@MainActor
public protocol iVASTAdMeasurement: AnyObject {
    func begin(_ context: VASTMeasurementContext)
    func record(_ event: VASTMeasurementEvent)
    func finish()

    /// Re-evaluated before each tag request and ad. An observer can collect
    /// semantic events without claiming that it executes OMID resources.
    var isReady: Bool { get }
    var omidPartner: String? { get }
    var supportedVerificationVendors: [String] { get }

    /// Called once per transition even if the response contains no corresponding URL.
    /// Default implementation translates to the original record(_:) API.
    func recordPlayback(_ event: VASTPlaybackEvent)
    func updateSurface(_ surface: VASTMeasurementSurface)
}

public extension iVASTAdMeasurement {
    // Legacy event-only observers can still receive playback transitions.
    // A declared OM partner must opt in to readiness explicitly.
    var isReady: Bool { omidPartner == nil }
    var omidPartner: String? { nil }
    var supportedVerificationVendors: [String] { [] }
    func updateSurface(_ surface: VASTMeasurementSurface) {}
    func record(_ event: VASTMeasurementEvent) {}

    func recordPlayback(_ event: VASTPlaybackEvent) {
        switch event {
        case .impression: record(.impression)
        case let .start(duration, volume): record(.start(duration: duration, isMuted: volume == 0))
        case .firstQuartile: record(.quartile(.firstQuartile))
        case .midpoint: record(.quartile(.midpoint))
        case .thirdQuartile: record(.quartile(.thirdQuartile))
        case .complete: record(.quartile(.complete))
        case .progress(let offset): record(.progress(offset))
        case .pause: record(.pause)
        case .resume: record(.resume)
        case .skip: record(.skipped)
        case .clickThrough: record(.clicked)
        case .error(let error): record(.failed(error))
        case .loaded, .bufferStart, .bufferFinish, .volumeChange, .playerStateChange: break
        }
    }
}

/// The result of the host's independent viewability measurement.
public enum VASTViewability: Sendable, Equatable {
    case viewable, notViewable, undetermined
}

public enum VASTVerificationResult: Sendable, Equatable {
    case executed
    case failed(VASTAd.Verification.NotExecutedReason)
}

/// The host explicitly identifies individual controls. An overlay covering
/// the whole video is never implicitly classified as a friendly obstruction.
@MainActor
public struct VASTMeasurementObstruction {
    public enum Purpose: Sendable { case videoControls, closeAd, notVisible, other }
    public private(set) weak var view: PlatformView?
    public let purpose: Purpose
    public let reason: String?

    public init(view: PlatformView, purpose: Purpose, reason: String? = nil) {
        self.view = view
        self.purpose = purpose
        self.reason = reason
    }
}

@MainActor
public struct VASTMeasurementSurface {
    public internal(set) weak var videoView: PlatformView?
    public internal(set) weak var controlsOverlay: PlatformView?
    public internal(set) var obstructions: [VASTMeasurementObstruction] = []
    public internal(set) var playerState: VASTPlayerState = .normal
}

/// Callbacks are bound to one playback instance, even in a pod with repeated ad IDs.
@MainActor
public struct VASTMeasurementContext {
    public let playbackID: UUID
    public let ad: VASTAd
    public var verifications: [VASTAd.Verification] { ad.adVerifications }
    public let surface: VASTMeasurementSurface
    public var adView: PlatformView? { surface.videoView }

    /// One selected JavaScript resource per eligible Verification, indexed in
    /// the merged adVerifications array. Identical vendor strings can repeat.
    public let selectedResources: [Int: VASTAd.Verification.Resource]
    private weak var run: VASTMeasurementRun?

    public init(ad: VASTAd, adView: PlatformView?) {
        playbackID = UUID()
        self.ad = ad
        self.surface = VASTMeasurementSurface(videoView: adView)
        selectedResources = [:]
    }

    init(run: VASTMeasurementRun, surface: VASTMeasurementSurface) {
        playbackID = run.id
        ad = run.ad
        self.surface = surface
        selectedResources = run.resources
        self.run = run
    }

    public func reportVerification(at index: Int, result: VASTVerificationResult) {
        run?.reportVerification(at: index, result: result)
    }

    public func reportViewability(_ result: VASTViewability) {
        guard let run, run.adapter?.isReady == true else { return }
        run.reportViewability(result)
    }
}

/// Original event vocabulary, retained for existing adapters.
public enum VASTMeasurementEvent: Sendable, Equatable {
    case impression
    case start(duration: TimeInterval, isMuted: Bool)
    case quartile(VASTAd.TrackingEvent)
    case progress(TimeInterval)
    case pause
    case resume
    case skipped
    case clicked
    case failed(VASTError)
}
