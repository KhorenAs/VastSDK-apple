import AVFoundation
import VASTCore

extension VASTAdSession {
    /// Register the video-bearing view. Hosts can change it without restarting
    /// the ad. Pass nil on dismantle. All UI references are weak.
    public func setMeasurementView(
        _ view: PlatformView?,
        playerLayer: AVPlayerLayer? = nil,
        obstructions: [VASTMeasurementObstruction] = []
    ) {
        videoView = view
        videoLayer = view == nil ? nil : playerLayer
        measurementObstructions = view == nil ? [] : obstructions
        refreshMeasurementSurface()
    }

    /// Dismantling an older SwiftUI view must not detach its replacement.
    public func clearMeasurementView(_ view: PlatformView) {
        guard videoView === view else { return }
        setMeasurementView(nil)
    }

    /// For host-managed transitions that do not have a VAST operation tracker.
    public func setMeasurementPlayerState(_ newState: VASTPlayerState) {
        guard measurementPlayerState != newState else { return }
        measurementPlayerState = newState
        refreshMeasurementSurface()
    }

    /// Use the captured token, including when two consecutive ads have the same id.
    public var measurementPlaybackID: UUID? {
        measurementRun?.canReport == true ? measurementRun?.id : nil
    }

    public func reportViewability(_ result: VASTViewability, playbackID: UUID) {
        guard let run = measurementRun, run.id == playbackID else { return }
        run.reportViewability(result)
    }

    var measurementSurface: VASTMeasurementSurface {
        var surface = VASTMeasurementSurface()
        surface.playerState = isInPictureInPicture ? .pictureInPicture : measurementPlayerState
        guard surface.playerState != .pictureInPicture else { return surface }
        surface.videoView = videoView
        surface.controlsOverlay = suppressesAdUI ? nil : attachedSurface
        surface.obstructions = measurementObstructions.filter { $0.view != nil && $0.view !== videoView }
        return surface
    }

    func refreshMeasurementSurface() {
        measurementRun?.update(surface: measurementSurface)
    }

    /// Publish transitions even for an empty beacon array. Adapter callbacks
    /// can synchronously stop the session, so keep this batch tied to its run.
    func publish(_ engine: VASTTrackingEngine, beacons: [VASTBeacon]) {
        activeEngine = engine
        if let run = measurementRun {
            for event in engine.playbackEvents { run.record(event) }
        }
        send(beacons)
    }

    func finishMeasurement(_ run: VASTMeasurementRun) {
        guard measurementRun === run else { return }
        run.finish()
        if measurementRun === run { measurementRun = nil }
    }

    var measurementCapabilities: VASTMeasurementCapabilities {
        guard measurementReportingEnabled else { return VASTMeasurementCapabilities(nil) }
        if let run = measurementRun { return VASTMeasurementCapabilities(run.adapter) }
        return VASTMeasurementCapabilities(measurement)
    }

    /// Tag requests and wrapper hops can occur before an ad exists. Recheck
    /// capabilities before every hop in case the host withdrew permission.
    func makeResolver() -> VASTTagResolver {
        let loader = VASTMeasurementLoader(base: resourceLoader) { [weak self] url in
            guard let self else { throw SessionError.stopped }
            let capabilities = self.measurementCapabilities
            return self.macros.expandMeasurementRequest(url, with: .init(
                verificationVendors: capabilities.vendors,
                omidPartner: capabilities.partner,
                executesOMID: capabilities.partner != nil
            ))
        }
        return VASTTagResolver(loader: loader, maxDepth: configuration.maxWrapperDepth,
                               timeout: configuration.wrapperTimeout)
    }
}

private struct VASTMeasurementLoader: iVASTResourceLoader {
    let base: any iVASTResourceLoader
    let expand: @MainActor @Sendable (URL) throws -> URL

    func loadVAST(from url: URL, timeout: TimeInterval) async throws -> String {
        let request = try await expand(url)
        return try await base.loadVAST(from: request, timeout: timeout)
    }
}

extension VASTAdSession {
    /// Time observers may stop firing during a stall. Observe the actual player
    /// state as well, bound to this run so queued KVO callbacks cannot leak.
    func observePlayback(for run: VASTMeasurementRun) -> [NSKeyValueObservation] {
        let volumeChanged: @Sendable () -> Void = { [weak self, weak run] in
            Task { @MainActor in
                guard let self, let run, self.measurementRun === run,
                      var engine = self.activeEngine else { return }
                engine.volumeChanged(self.player.isMuted ? 0 : self.player.volume)
                self.publish(engine, beacons: [])
            }
        }
        return [
            player.observe(\.volume, options: [.new]) { _, _ in volumeChanged() },
            player.observe(\.isMuted, options: [.new]) { _, _ in volumeChanged() },
            player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak run] _, change in
                guard let value = change.newValue else { return }
                Task { @MainActor in
                    guard let self, let run, self.measurementRun === run,
                          var engine = self.activeEngine else { return }
                    engine.bufferingChanged(value == .waitingToPlayAtSpecifiedRate)
                    self.publish(engine, beacons: [])
                }
            }
        ]
    }
}
