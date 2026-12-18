//
//  VASTPlaybackController.swift
//  VASTSDK
//

import Foundation
import AVFoundation
import VASTCore

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Owns the host's `AVPlayer` for the duration of an ad break.
///
/// Snapshots whatever was playing, swaps in the creative, and puts the original
/// item and position back afterwards. Seeking is not offered while an ad is on
/// screen: VAST defines no attribute that would ever permit it, and the tracking
/// engine treats a jump as unwatched time regardless.
@MainActor
final class VASTPlaybackController {

    /// How long a creative may take to become playable before it is written off.
    /// Generous, because a cold CDN edge on a slow connection is not a failure.
    nonisolated static let readinessTimeout: TimeInterval = 8

    private let player: AVPlayer

    private var hostItem: AVPlayerItem?
    private var hostTime: CMTime = .zero
    private var hostWasPlaying = false
    private var didSnapshot = false

    /// True from the moment the creative is asked to play until the break ends.
    /// Distinguishes "the ad should be running" from "the player happens to be
    /// stopped", which is the difference between resuming and doing nothing.
    private(set) var wantsPlayback = false
    /// True while the app is not frontmost, or audio is interrupted. The stall
    /// watchdog is suspended for that time: a backgrounded ad is not a broken one.
    private(set) var isSuspendedBySystem = false
    /// True while the ad is held paused on someone's behalf — the host through
    /// `VASTAdSession.pause()`, or a viewer through a control the SDK does not
    /// own, such as the one in the Picture in Picture window.
    ///
    /// `resumeIfNeeded()` re-issues playback on every tick because iOS leaves
    /// `rate` at 0 after backgrounding and never restarts on its own, so without
    /// this flag an ad the viewer paused was resumed within one tick. What tells
    /// the two apart is `timeControlStatus` rather than `rate` — see
    /// `observePlaybackStatus()`.
    private(set) var isPausedByUser = false

    /// Set when the break is being abandoned. Everything in flight has to notice:
    /// a `begin` still waiting for its creative would otherwise finish, call
    /// `play()`, and put an ad back on a player the host has already moved on from.
    private(set) var isAborted = false

    private var observers: [any NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?

    /// Playback started or stopped without this controller asking for it.
    ///
    /// Only that it happened; what it means is the session's to decide, because
    /// deciding needs what the session knows — whether an ad is on screen, and
    /// whether the Picture in Picture window is open, where a stop can only have
    /// come from the viewer.
    var didObservePlaybackChange: ((Bool) -> Void)?

    /// Assets warmed ahead of time, by URL.
    ///
    /// Held rather than discarded because the warming is only worth anything if
    /// the same asset is the one that plays: a second `AVURLAsset` for the same
    /// URL starts its metadata over.
    private var warmed: [URL: AVURLAsset] = [:]

    init(player: AVPlayer) {
        self.player = player
        observeSystemInterruptions()
        observePlaybackStatus()
    }

    /// Explicit teardown rather than `deinit`: observer tokens are not
    /// `Sendable`, so a nonisolated deinit cannot legally touch them under
    /// Swift 6 strict concurrency. The session calls this when the break ends.
    func invalidate() {
        wantsPlayback = false
        warmed.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        statusObservation?.invalidate()
        statusObservation = nil
        didObservePlaybackChange = nil
    }

    /// Starts fetching what the break will need next, while it plays what it has.
    ///
    /// Not prebuffering, and it would be dishonest to call it that: an
    /// `AVPlayerItem` does not buffer until it belongs to a player, and giving a
    /// second player one would double the bandwidth to hide a gap. What this does
    /// warm is the part the readiness wait actually spends — DNS, the TLS
    /// handshake, and the container's header — so the next creative starts from a
    /// connection that already exists.
    func prepare(mediaFile: VASTAd.MediaFile) {
        guard !isAborted, warmed[mediaFile.url] == nil else { return }
        let asset = AVURLAsset(url: mediaFile.url)
        warmed[mediaFile.url] = asset
        Task { _ = try? await asset.load(.isPlayable, .duration) }
    }

    /// The latest transfer rate observed by AVPlayer on this break or its
    /// interrupted content. Encoded media bitrate is not a throughput sample.
    var observedBandwidth: Int? {
        for item in [player.currentItem, hostItem].compactMap({ $0 }) {
            guard let events = item.accessLog()?.events else { continue }
            for event in events.reversed() {
                if let kbps = Self.observedKbps(event.observedBitrate) { return kbps }
            }
        }
        return nil
    }

    static func observedKbps(_ bitsPerSecond: Double) -> Int? {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return nil }
        return Int(exactly: max(1, (bitsPerSecond / 1_000).rounded(.down)))
    }

    /// One active-time budget per creative. Leave time for remaining alternatives
    /// on a stall. A quick rejection carries its unused time to the next URL.
    struct ReadinessBudget {
        private(set) var remaining = VASTPlaybackController.readinessTimeout
        private(set) var allowance: TimeInterval = 0

        mutating func beginAttempt(attemptsLeft: Int) {
            allowance = remaining / Double(max(1, attemptsLeft))
        }

        mutating func spend(_ elapsed: TimeInterval) {
            remaining = max(0, remaining - elapsed)
            allowance = max(0, allowance - elapsed)
        }
    }

    func begin(mediaFile: VASTAd.MediaFile) async throws -> AVPlayerItem {
        try await begin(candidates: [mediaFile], policy: .init(), capabilities: .init(width: 0, height: 0)) { _ in }
    }

    /// Only readiness failures advance to another URL. By the time the caller
    /// publishes loaded, arms tracking or starts playback, the choice is final.
    func begin(
        candidates: [VASTAd.MediaFile],
        policy: VASTMediaSelectionPolicy,
        capabilities: VASTMediaFileSelector.Capabilities,
        onAttempt: (VASTAd.MediaFile) -> Void
    ) async throws -> AVPlayerItem {
        guard !candidates.isEmpty else { throw VASTError.noSupportedMediaFile }
        var budget = ReadinessBudget()
        for (index, file) in candidates.enumerated() {
            guard !isAborted, !Task.isCancelled, budget.remaining > 0 else { throw VASTError.mediaFileTimeout }
            budget.beginAttempt(attemptsLeft: candidates.count - index)
            let start = DispatchTime.now().uptimeNanoseconds
            onAttempt(file)
            let item = prepareItem(file, policy: policy, capabilities: capabilities)
            budget.spend(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            do {
                try await waitUntilPlayable(item, budget: &budget)
                return item
            } catch {
                guard !isAborted, !Task.isCancelled, index + 1 < candidates.count else { throw error }
            }
        }
        throw VASTError.mediaFileTimeout
    }

    private func prepareItem(
        _ mediaFile: VASTAd.MediaFile,
        policy: VASTMediaSelectionPolicy,
        capabilities: VASTMediaFileSelector.Capabilities
    ) -> AVPlayerItem {
        // An activation or interruption callback can arrive while waiting for
        // readiness. Keep it from starting the item before its observers exist.
        wantsPlayback = false
        snapshotHostIfNeeded()
        // A pause belongs to the creative it was made on. This one is about to be
        // asked to play, so a pause left over from the one before — skipped while
        // paused, say — would only leave `resumeIfNeeded()` refusing to restart it
        // after the app comes back, frozen while the session says `.playing`.
        isPausedByUser = false

        // The warmed asset if there is one, and taken rather than copied: a pod
        // does not play the same creative twice, and holding every asset for the
        // length of the break would hold every creative's memory with it.
        let asset = warmed.removeValue(forKey: mediaFile.url) ?? AVURLAsset(url: mediaFile.url)
        let item = AVPlayerItem(asset: asset)
        if mediaFile.isHLS {
            Self.applyStreamingLimits(to: item, policy: policy, capabilities: capabilities)
        }
        player.pause()
        player.replaceCurrentItem(with: item)
        return item
    }

    static func applyStreamingLimits(
        to item: AVPlayerItem,
        policy: VASTMediaSelectionPolicy,
        capabilities: VASTMediaFileSelector.Capabilities
    ) {
        if let limit = policy.bitrateLimit(on: capabilities) {
            item.preferredPeakBitRate = Double(limit) * 1_000
        }
        if let size = policy.resolutionLimit(on: capabilities) {
            item.preferredMaximumResolution = CGSize(width: size.width, height: size.height)
        }
    }

    /// Waits for the item to become playable, or gives up.
    ///
    /// Deliberately polls `status` instead of awaiting a KVO publisher. The
    /// publisher form hung indefinitely here: if the item settles before the
    /// async sequence is subscribed, the transition is simply never delivered and
    /// the whole ad break stops with the creative never appearing. Polling cannot
    /// miss an edge, and the deadline means it cannot hang either.
    private func waitUntilPlayable(_ item: AVPlayerItem, budget: inout ReadinessBudget) async throws {
        while true {
            switch item.status {
            case .readyToPlay:
                return
            case .failed:
                throw Self.error(for: item)
            default:
                // Time spent in the background does not count against the
                // deadline; the item simply is not being decoded then.
                guard budget.allowance > 0 else { throw VASTError.mediaFileTimeout }
                let start = DispatchTime.now().uptimeNanoseconds
                let suspended = isSuspendedBySystem
                try? await Task.sleep(nanoseconds: UInt64(min(0.05, budget.allowance) * 1e9))
                if !suspended && !isSuspendedBySystem {
                    budget.spend(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
                }
            }
            if Task.isCancelled || isAborted { throw VASTError.mediaFileTimeout }
        }
    }

    /// Maps AVFoundation's failure onto the code an ad server understands.
    private static func error(for item: AVPlayerItem) -> VASTError {
        guard let urlError = item.error as? URLError else {
            // A supported container the pipeline still could not render.
            return .mediaFileDisplayProblem
        }
        switch urlError.code {
        case .fileDoesNotExist, .badURL, .unsupportedURL, .resourceUnavailable:
            return .mediaFileNotFound
        case .timedOut:
            return .mediaFileTimeout
        default:
            return .mediaFileNotFound
        }
    }

    // MARK: - System interruptions

    /// Re-issues playback after the system took it away.
    ///
    /// iOS stops decoding video when the app leaves the foreground and does not
    /// resume on return — `rate` is simply left at 0. Without this the creative
    /// sits frozen on screen for the rest of the break, and because the playhead
    /// never moves again the ad can never end on its own either.
    private func observeSystemInterruptions() {
        #if os(macOS)
        let activated = NSApplication.didBecomeActiveNotification
        let deactivated = NSApplication.didResignActiveNotification
        #else
        let activated = UIApplication.didBecomeActiveNotification
        let deactivated = UIApplication.willResignActiveNotification
        #endif

        observers.append(NotificationCenter.default.addObserver(
            forName: deactivated, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isSuspendedBySystem = true }
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: activated, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSuspendedBySystem = false
                self?.resumeIfNeeded()
            }
        })

        #if !os(macOS)
        // A phone call or another app taking the audio session stops playback
        // the same way, and likewise never restarts it.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            // Read the payload here, on the delivery queue: `Notification` is not
            // `Sendable`, so only the extracted value may cross into the actor.
            let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                switch type {
                case .began:
                    self?.isSuspendedBySystem = true
                case .ended:
                    self?.isSuspendedBySystem = false
                    self?.resumeIfNeeded()
                default:
                    break
                }
            }
        })
        #endif
    }

    /// Watches `timeControlStatus`, which is what makes this possible at all.
    ///
    /// A rate of zero is buffering and pausing at the same time, so from `rate`
    /// alone the SDK could not tell a viewer's pause from a slow segment — and
    /// guessing wrong either drops a §3.14.1 `pause` or invents one on every
    /// stall. That is why pausing had to be *stated* through the session. The
    /// status separates the two cases the rate conflates:
    /// `.waitingToPlayAtSpecifiedRate` is the buffer, `.paused` is somebody's
    /// decision — and a decision the session did not make is one worth reporting.
    private func observePlaybackStatus() {
        statusObservation = player.observe(
            \.timeControlStatus, options: [.new]
        ) { [weak self] _, change in
            guard let status = change.newValue else { return }
            // Hopped rather than assumed: KVO is delivered on whichever thread
            // changed the value, and `AVPlayer` does not promise that is the
            // main one.
            Task { @MainActor in self?.noteTimeControl(status) }
        }
    }

    private func noteTimeControl(_ status: AVPlayer.TimeControlStatus) {
        // The actor hop may outlive an item swap or a host pause. A stale
        // playing notification must never reverse a more recent pause.
        guard wantsPlayback, !isAborted, player.timeControlStatus == status else { return }
        switch status {
        case .playing:
            didObservePlaybackChange?(true)
        case .paused:
            // Ours, and reported when it was made. Reporting it twice would put
            // two `pause` events on one pause.
            guard !isPausedByUser else { return }
            didObservePlaybackChange?(false)
        case .waitingToPlayAtSpecifiedRate:
            break
        @unknown default:
            break
        }
    }

    /// Arm automatic resumption only after the session has registered this
    /// creative's clock and terminal notifications.
    func startPlayback() {
        guard !isAborted else { return }
        wantsPlayback = true
        resumeIfNeeded()
    }

    /// Restarts playback if the ad should be running and nothing else stopped it.
    func resumeIfNeeded() {
        guard wantsPlayback, !isAborted, !isSuspendedBySystem, !isPausedByUser,
              player.rate == 0
        else { return }
        player.play()
    }

    /// Media-time observers can stop delivering ticks during a network stall.
    /// Sample the actual playhead independently until this creative is over.
    func watchForStall(
        timeout: TimeInterval,
        onStall: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            let interval = UInt64(min(0.5, timeout) * 1_000_000_000)
            var lastAdvance = ProcessInfo.processInfo.systemUptime
            var lastPosition = self?.player.currentTime().seconds ?? 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: interval) }
                catch { return }
                guard let self, self.wantsPlayback, !self.isAborted else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let position = self.player.currentTime().seconds
                if self.isPausedByUser || self.isSuspendedBySystem ||
                    (position.isFinite && (!lastPosition.isFinite || abs(position - lastPosition) > 0.01)) {
                    lastAdvance = now
                    lastPosition = position
                } else if now - lastAdvance >= timeout {
                    onStall()
                    return
                }
            }
        }
    }

    /// Holds the ad where it is until `resumeByUser()`.
    func pauseByUser() {
        isPausedByUser = true
        player.pause()
    }

    func resumeByUser() {
        isPausedByUser = false
        resumeIfNeeded()
    }

    /// Abandons the break immediately: stop asking for playback, stop the sound,
    /// and make anything still waiting give up.
    func abort() {
        isAborted = true
        wantsPlayback = false
        player.pause()
    }

    /// Records what the host was playing, once per ad break rather than per ad,
    /// so a pod restores the content the viewer actually came for.
    private func snapshotHostIfNeeded() {
        guard !didSnapshot else { return }
        didSnapshot = true
        hostItem = player.currentItem
        hostTime = player.currentTime()
        hostWasPlaying = player.rate > 0
        player.pause()
    }

    /// Puts the host's content back exactly where it was interrupted.
    ///
    /// - Parameter resumingPlayback: pass `false` when the host is leaving rather
    ///   than watching on. Restoring the item and then playing it is how an
    ///   abandoned break kept making noise after the screen was dismissed.
    func restore(resumingPlayback: Bool = true) {
        wantsPlayback = false
        defer { didSnapshot = false }
        guard didSnapshot else { return }

        let item = hostItem
        let time = hostTime
        let resume = hostWasPlaying && resumingPlayback

        hostItem = nil
        hostTime = .zero
        hostWasPlaying = false

        player.pause()
        player.replaceCurrentItem(with: item)
        guard item != nil else { return }
        player.seek(to: time) { [weak player] _ in
            guard resume else { return }
            // AVPlayer does not promise a main-actor seek completion.
            Task { @MainActor [weak player] in player?.play() }
        }
    }
    
}
