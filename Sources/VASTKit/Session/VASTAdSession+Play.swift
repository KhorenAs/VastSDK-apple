//
//  VASTAdSession+Play.swift
//  VASTSDK
//

import Foundation
import AVFoundation
import Network
import VideoToolbox
import VASTCore

#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension VASTAdSession {

    /// Plays every ad the response yielded, in order, then restores the host's
    /// content.
    ///
    /// A single ad failing does not end the break: §3.3.1 asks the player to
    /// substitute an unplayed stand-alone ad, and to move on to the next pod
    /// member when no substitute is left.
    @discardableResult
    public func play() async -> Outcome {
        // A second caller joins the break in flight instead of starting a rival
        // one. Returning its outcome keeps `play()` honest for both callers.
        if let running = activeBreak { return await running.value }
        // A `play` that was waiting behind a `load` the host has since stopped
        // must not start anything. `stop()` clears the schedule; this is what
        // notices.
        guard scheduler != nil else { return .failed(.undefined) }

        // `[weak self]` is defensive rather than load-bearing: a completed `Task`
        // does not retain its closure's captures, so storing it in `activeBreak`
        // is not a cycle — measured, not assumed. Weak keeps it true even if the
        // task is later made long-lived.
        let task = Task { @MainActor [weak self] () -> Outcome in
            guard let self else { return .failed(.undefined) }
            return await self.runBreak()
        }
        activeBreak = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                if self?.activeBreak == task { self?.stop() }
            }
        }
        if activeBreak == task { activeBreak = nil }
        return outcome
    }

    private func runBreak() async -> Outcome {
        guard var scheduler else { return .failed(.undefined) }

        let playback = VASTPlaybackController(player: player)
        activePlayback = playback
        playback.didObservePlaybackChange = { [weak self] isPlaying in
            self?.noteExternalPlayback(isPlaying: isPlaying)
        }
        transactionID = UUID().uuidString
        // Before anything plays: under `.suspended` the window has to be closed
        // while the content is still the thing in it, not after the creative has
        // already appeared there.
        pictureInPicture?.adBreakDidBegin()

        // And the host's own controls, for the same reason and one step closer:
        // the scrubber in the app is the one the viewer reaches first.
        playbackControls?.adBreakDidBegin(pictureInPicture: configuration.pictureInPicture)

        // Likewise the system transport: the seek controls have to be gone
        // before a creative is what they would be seeking.
        let nowPlaying = VASTNowPlayingController(policy: configuration.nowPlaying)
        self.nowPlaying = nowPlaying
        nowPlaying.adBreakDidBegin()
        defer {
            if configuration.restoresPlayerItem {
                // An abandoned break must not hand the content back *playing*:
                // the host is leaving, and resuming here is what kept the audio
                // going after the screen was dismissed.
                playback.restore(resumingPlayback: !playback.isAborted)
            }
            playback.invalidate()
            if activePlayback === playback { activePlayback = nil }
            pictureInPicture?.adBreakDidEnd()
            playbackControls?.adBreakDidEnd()
            nowPlaying.adBreakDidEnd()
            if self.nowPlaying === nowPlaying { self.nowPlaying = nil }
            self.scheduler = nil
            currentAd = nil
            canSkip = false
            timeUntilSkip = nil
            remainingTime = 0
            lastTick = nil
            currentMediaFile = nil
            delegate?.sessionDidFinishAllAds(self)
        }

        var lastOutcome: Outcome = .failed(.undefined)
        var index = 0

        while let queued = scheduler.next() {
            if Task.isCancelled || playback.isAborted { break }
            index += 1
            adPosition = AdPosition(index: index, total: scheduler.totalCount)

            // While this creative plays, start fetching the one after it. A pod
            // used to show a black gap per ad, because each one's readiness wait
            // began only once the one before it had finished.
            warmNextCreative(after: scheduler, using: playback)

            var outcome = await playOne(queued, using: playback)
            if case .failed = outcome, !Task.isCancelled, !playback.isAborted,
               let substitute = scheduler.substituteForFailure() {
                outcome = await playOne(substitute, using: playback)
            }
            lastOutcome = outcome
        }

        if !Task.isCancelled && !playback.isAborted { state = .finished(lastOutcome) }
        return lastOutcome
    }

    /// Warms the creative the pod will need next, if the response gave one.
    private func warmNextCreative(
        after scheduler: VASTPodScheduler,
        using playback: VASTPlaybackController
    ) {
        guard let upcoming = scheduler.peek() else { return }
        guard let file = VASTMediaFileSelector().candidates(
            from: upcoming.linear.mediaFiles,
            capabilities: playbackCapabilities(using: playback),
            policy: configuration.mediaSelectionPolicy
        ).first else { return }
        playback.prepare(mediaFile: file)
    }

    // MARK: - One ad

    private func playOne(_ ad: VASTAd, using playback: VASTPlaybackController) async -> Outcome {
        currentAd = ad
        currentMediaFile = nil
        resetComplianceReports()
        canSkip = false
        timeUntilSkip = ad.linear.resolvedSkipOffset()
        // Seed the countdown from <Duration> so the overlay reads the creative's
        // length while it buffers, instead of showing 0s.
        remainingTime = ad.linear.duration
        state = .loading
        lastTick = nil

        // The run owns verification and viewability, including fallback
        // reporting when the host has not installed an adapter.
        var engine = VASTTrackingEngine(ad: ad, measurementWillRun: true)
        let run = VASTMeasurementRun(session: self, ad: ad)
        measurementRun = run
        defer {
            finishMeasurement(run)
            activeClock = nil
            activeEngine = nil
            skipRequested = false
        }
        run.begin(surface: measurementSurface)
        guard !Task.isCancelled, !playback.isAborted else { return .failed(.mediaFileTimeout) }

        // §2.3: "nor should the media player play the Skippable Ad as a Linear
        // Ad (without skip controls)". A host that cannot offer the control is
        // told to expect a trafficking error, not handed a compliance breach.
        if ad.isSkippable, effectiveSkipPresentation == .unsupported {
            return fail(.trafficking, ad: ad, engine: &engine)
        }

        // Re-rank at playback. The surface or network may have changed since
        // warming. All startup attempts belong to this one measurement run.
        let policy = configuration.mediaSelectionPolicy
        let capabilities = playbackCapabilities(using: playback)
        let candidates = VASTMediaFileSelector().candidates(
            from: ad.linear.mediaFiles, capabilities: capabilities, policy: policy
        )
        let item: AVPlayerItem
        do {
            item = try await playback.begin(candidates: candidates, policy: policy, capabilities: capabilities) {
                currentMediaFile = $0
            }
        } catch {
            // The readiness wait also exits on stop, replacement or cancellation.
            // In that case no creative failed and the ad server is owed no error.
            guard !Task.isCancelled, !playback.isAborted else { return .failed(.mediaFileTimeout) }
            return fail(error as? VASTError ?? .mediaFileDisplayProblem, ad: ad, engine: &engine)
        }

        // The creative became playable, but the break may have been abandoned
        // while it loaded — in which case nothing should go on screen.
        if Task.isCancelled || playback.isAborted {
            return .failed(.mediaFileTimeout)
        }

        // Before the impression: the creative is ready, which is what `loaded`
        // means, and it happens whether or not the ad is ever seen.
        let clock: any iVASTClock
        let suppliedClock = configuration.clock
        let usesPlayerClock = suppliedClock == nil
        if let suppliedClock {
            clock = suppliedClock
        } else {
            let playerClock = VASTPlayerClock(player: player, adItem: item)
            playerClock.presentationLayer = { [weak self] in self?.videoLayer }
            clock = playerClock
        }
        activeClock = clock
        let loaded = engine.creativeDidLoad()
        publish(engine, beacons: loaded)
        guard !Task.isCancelled, !playback.isAborted else { return .failed(.mediaFileTimeout) }

        state = .playing
        verifyClickPath(for: ad)
        // A window that was already open raises no callback of its own, so the
        // policy is re-asked here rather than only on the way in.
        pictureInPicture?.adDidStart()
        // `<Duration>` rather than the player's: the item has only just become
        // playable, and the declared length is what the countdown is using too.
        nowPlaying?.adDidStart(ad, duration: ad.linear.duration)
        delegate?.session(self, didStart: ad, at: adPosition)
        guard !Task.isCancelled, !playback.isAborted else { return .failed(.mediaFileTimeout) }
        let observations = usesPlayerClock ? observePlayback(for: run) : []
        defer { observations.forEach { $0.invalidate() } }

        // The item reaching its end is the authoritative signal that the creative
        // is over. Watch time alone cannot be trusted for this: stalls are
        // deliberately excluded from it, so a single buffering hiccup would leave
        // the ad frozen on its last frame with nothing to end it.
        let endOfItem = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.measurementRun === run, var engine = self.activeEngine else { return }
                let beacons = engine.playbackDidReachEnd()
                self.publish(engine, beacons: beacons)
                self.activeClock?.stop()
            }
        }
        let itemFailure = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.measurementRun === run, var engine = self.activeEngine else { return }
                let beacons = engine.fail(.mediaFileDisplayProblem)
                self.publish(engine, beacons: beacons)
                self.activeClock?.stop()
            }
        }
        defer {
            NotificationCenter.default.removeObserver(endOfItem)
            NotificationCenter.default.removeObserver(itemFailure)
        }
        let playerTicks = usesPlayerClock ? clock.ticks() : nil
        playback.startPlayback()
        // Ending an unfinished stream takes the normal timeout path below.
        // Custom clocks own their timeline, including any simulated stalls.
        let watchdog = usesPlayerClock ? playback.watchForStall(timeout: Self.stallTimeout) {
            clock.stop()
        } : nil
        defer { watchdog?.cancel() }

        /// Wall-clock moment the playhead last moved, so a dead stream is
        /// abandoned instead of hanging the break.
        var lastAdvance = ProcessInfo.processInfo.systemUptime
        var lastPosition: TimeInterval = -1
        /// Why the creative ended, when the session decided it rather than the
        /// engine — a stall.
        var failure: VASTError?

        for await tick in playerTicks ?? clock.ticks() {
            guard !Task.isCancelled, let activeEngine, !activeEngine.isFinished else { break }
            var current = activeEngine
            lastTick = tick
            let beacons = current.advance(to: tick)
            engine = current

            // Never awaited. A beacon is a request to somebody else's server:
            // awaiting it here means one slow or unreachable tracking host stops
            // the playback loop dead — the countdown freezes, the skip control
            // never unlocks, and the ad can never end. Tracking is best-effort by
            // design, so it is dispatched and forgotten.
            publish(current, beacons: beacons)
            guard !Task.isCancelled, !playback.isAborted else { break }
            update(with: tick, ad: ad)
            if current.isFinished { break }
            // Covers the case where the system stopped playback and the
            // activation notification arrived before this loop was listening.
            playback.resumeIfNeeded()

            if usesPlayerClock { continue }
            if tick.adTime > lastPosition + 0.01 {
                lastPosition = tick.adTime
                lastAdvance = tick.wallClock
            } else if playback.isSuspendedBySystem || playback.isPausedByUser {
                // Backgrounded, audio-interrupted, or paused by the host: the
                // playhead is meant to be still, so the clock for "stuck" does
                // not run. Without the pause case a viewer who paused for longer
                // than `stallTimeout` had the ad written off as unplayable.
                lastAdvance = tick.wallClock
            } else if playback.wantsPlayback,
                      tick.wallClock - lastAdvance > Self.stallTimeout {
                let timedOut = current.playbackDidStall()
                publish(current, beacons: timedOut)
                failure = .mediaFileTimeout
                delegate?.session(self, didFail: .mediaFileTimeout, for: ad)
                break
            }
        }
        clock.stop()

        // End-of-item and skip can arrive between ticks. Always consult
        // the engine those callbacks updated rather than the last tick copy.
        engine = activeEngine ?? engine
        if !engine.isFinished, !Task.isCancelled, !playback.isAborted {
            let timeout = engine.fail(.mediaFileTimeout)
            publish(engine, beacons: timeout)
            failure = .mediaFileTimeout
            if usesPlayerClock { delegate?.session(self, didFail: .mediaFileTimeout, for: ad) }
        }
        let outcome = outcomeFor(engine, failure: failure)
        finishMeasurement(run)
        delegate?.session(self, didFinish: ad, outcome: outcome)
        return outcome
    }

    /// How long the playhead may sit still, while the player claims to be
    /// playing, before the creative is written off as unplayable (402).
    static let stallTimeout: TimeInterval = 10

    /// A skip beats everything, then a failure the session decided; otherwise
    /// the creative counts as completed only if the engine actually finished
    /// it, not merely because something played.
    private func outcomeFor(_ engine: VASTTrackingEngine, failure: VASTError?) -> Outcome {
        if skipRequested { return .skipped }
        if let failure { return .failed(failure) }
        guard engine.isFinished else { return .failed(.mediaFileTimeout) }
        return engine.didComplete ? .completed : .failed(.mediaFileDisplayProblem)
    }

    private func fail(
        _ error: VASTError,
        ad: VASTAd,
        engine: inout VASTTrackingEngine
    ) -> Outcome {
        let beacons = engine.fail(error)
        publish(engine, beacons: beacons)
        delegate?.session(self, didFail: error, for: ad)
        return .failed(error)
    }

    /// Hands beacons to the transport without waiting for them.
    ///
    /// Macros are substituted here rather than where each beacon is created: the
    /// values they need — playhead, muted state, which creative — belong to the
    /// session, and doing it in one place is what stops a `[ERRORCODE]` going out
    /// as the literal text `[ERRORCODE]`.
    func send(_ beacons: [VASTBeacon]) {
        guard !beacons.isEmpty else { return }
        notifyDelegate(of: beacons)
        let expanded = beacons.map(expandMacros)
        let transport = transport
        Task.detached { await transport.fire(expanded) }
    }

    /// Preserve the legacy beacon delegate. Only the measurement adapter
    /// receives semantic events when an XML tracking URL is absent.
    private func notifyDelegate(of beacons: [VASTBeacon]) {
        guard let delegate else { return }
        var last: VASTBeacon.Kind?
        for beacon in beacons {
            // Three `<Impression>` URLs are three beacons and one impression.
            if beacon.kind == last { continue }
            last = beacon.kind
            delegate.session(self, didReport: beacon.kind, for: currentAd)
        }
    }

    private func expandMacros(_ beacon: VASTBeacon) -> VASTBeacon {
        let capabilities = measurementCapabilities
        var context = VASTMacroExpander.Context(
            adPlayhead: lastTick?.adTime,
            assetURI: currentMediaFile?.url,
            // Everything below used to go out as "unknown" while the session knew
            // the answer perfectly well — which is most of what made a request
            // from this SDK look unattributable to an exchange.
            playerSize: surfacePixelSize,
            isMuted: lastTick?.isMuted,
            appBundle: Bundle.main.bundleIdentifier,
            verificationVendors: capabilities.vendors,
            omidPartner: capabilities.partner,
            host: configuration.macroValues,
            mediaMIMEType: currentMediaFile?.mimeType,
            transactionID: transactionID,
            executesOMID: capabilities.partner != nil
        )
        // Only an error beacon carries a code, and it is the code for *this*
        // failure — not the last one the session happened to see. `[REASON]`
        // works the same way: it belongs to the beacon, not to the session.
        switch beacon.kind {
        case .error(let error):
            context.errorCode = error
        case .verificationNotExecuted(let reason):
            context.verificationNotExecutedReason = reason
        default:
            break
        }
        return VASTBeacon(
            kind: beacon.kind,
            url: macros.expand(beacon.url, with: context),
            adID: beacon.adID
        )
    }

    /// The player's size in pixels, for `[PLAYERSIZE]`.
    ///
    /// The surface is the player area, so this is the size of the ad as the viewer
    /// sees it — which is the number an exchange is actually asking for. `nil`
    /// where the SDK was never handed a surface, because a guess here is a
    /// viewability signal the SDK has no business inventing.
    var surfacePixelSize: (width: Int, height: Int)? {
        let surface = videoView ?? attachedSurface
        let scale = surface.map(Self.surfaceScale) ?? videoLayer?.contentsScale ?? 1
        for bounds in [videoLayer?.bounds, videoView?.bounds, attachedSurface?.bounds].compactMap({ $0 }) {
            guard bounds.width > 1, bounds.height > 1,
                  let width = Int(exactly: (bounds.width * scale).rounded()),
                  let height = Int(exactly: (bounds.height * scale).rounded()),
                  width > 0, height > 0 else { continue }
            return (width, height)
        }
        return nil
    }

    /// Publishes the state SwiftUI and the delegate render from.
    private func update(with tick: VASTTick, ad: VASTAd) {
        let duration = tick.duration ?? ad.linear.duration
        remainingTime = max(0, duration - tick.adTime)
        delegate?.session(self, ad: ad, didProgressTo: tick.adTime, duration: duration)

        guard let unlockAt = ad.linear.resolvedSkipOffset() else {
            timeUntilSkip = nil
            return
        }
        let remainingUntilSkip = max(0, unlockAt - tick.adTime)
        timeUntilSkip = remainingUntilSkip > 0 ? remainingUntilSkip : nil

        if remainingUntilSkip <= 0, !canSkip {
            canSkip = true
            verifySkipSurface(for: ad)
            delegate?.session(self, skipDidBecomeAvailableFor: ad)
        }
    }

    /// Start the passive monitor at session creation so a path is normally
    /// available by playback. Unknown paths impose no data-saving preference.
    static let networkPath: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "VASTKit.networkPath"))
        return monitor
    }()

    private static let playbackCodecs: Set<String> = {
        var codecs = VASTMediaFileSelector.Capabilities.standardCodecs
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            codecs.formUnion(["hevc", "h265", "hev1", "hvc1"])
        }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
            codecs.formUnion(["av01", "av1"])
        }
        return codecs
    }()

    private func playbackCapabilities(using playback: VASTPlaybackController) -> VASTMediaFileSelector.Capabilities {
        var result = surfacePixelSize.map {
            VASTMediaFileSelector.Capabilities(width: $0.width, height: $0.height)
        } ?? Self.screenCapabilities()
        result.supportedCodecs = Self.playbackCodecs
        if configuration.mediaSelectionPolicy.automaticBandwidthDetection {
            result.observedBandwidth = playback.observedBandwidth
        }
        if configuration.mediaSelectionPolicy.dataSaver == .auto {
            result.isConstrained = Self.networkPath.currentPath.isConstrained
        }
        return result
    }

    private static func surfaceScale(of surface: PlatformView) -> CGFloat {
        #if os(macOS)
        surface.window?.backingScaleFactor ?? 2
        #else
        surface.window?.screen.scale ?? surface.traitCollection.displayScale
        #endif
    }

    private static func screenCapabilities() -> VASTMediaFileSelector.Capabilities {
        #if os(macOS)
        let screen = NSScreen.main
        let size = screen?.frame.size ?? CGSize(width: 1280, height: 720)
        let scale = screen?.backingScaleFactor ?? 1
        return VASTMediaFileSelector.Capabilities(width: Int(size.width * scale), height: Int(size.height * scale))
        #else
        let screen = UIScreen.main
        return VASTMediaFileSelector.Capabilities(
            width: Int(screen.bounds.width * screen.scale),
            height: Int(screen.bounds.height * screen.scale)
        )
        #endif
    }
}
