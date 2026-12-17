//
//  VASTTick.swift
//  VASTSDK
//

import Foundation

/// One observation of the ad playhead.
///
/// The tracking engine never asks a player for the time — time is pushed in.
/// That makes every rule below (quartiles, seek rejection, asset-swap detection)
/// a pure function of two consecutive ticks, and therefore unit-testable without
/// AVFoundation, a media file, or real elapsed time.
public struct VASTTick: Sendable, Equatable {

    /// Playhead inside the ad creative.
    public let adTime: TimeInterval
    /// Duration reported by the player; falls back to `<Duration>` when unknown.
    public let duration: TimeInterval?
    /// `0` while paused/stalled. Quartiles only count at normal speed (§3.14.1).
    public let rate: Float
    /// Monotonic wall clock, used to tell natural playback from a seek.
    public let wallClock: TimeInterval
    /// `false` once the host swapped the player's item out from under the ad.
    public let itemIsOurs: Bool
    public let isMuted: Bool
    /// True once this creative has produced a video frame for presentation.
    /// Custom clocks must provide this evidence, even when rate is positive.
    public let hasRenderedFrame: Bool
    public let isBuffering: Bool
    /// Effective volume of this player after muting, in 0...1.
    public let volume: Float

    /// Legacy clocks do not provide frame evidence. Upgrade to the initializer
    /// below to report impressions and presentation milestones.
    public init(
        adTime: TimeInterval,
        duration: TimeInterval?,
        rate: Float,
        wallClock: TimeInterval,
        itemIsOurs: Bool = true,
        isMuted: Bool = false
    ) {
        self.init(adTime: adTime, duration: duration, rate: rate, wallClock: wallClock,
                  itemIsOurs: itemIsOurs, isMuted: isMuted, hasRenderedFrame: false)
    }

    public init(
        adTime: TimeInterval,
        duration: TimeInterval?,
        rate: Float,
        wallClock: TimeInterval,
        itemIsOurs: Bool = true,
        isMuted: Bool = false,
        hasRenderedFrame: Bool,
        isBuffering: Bool = false,
        volume: Float = 1
    ) {
        self.adTime = adTime
        self.duration = duration
        self.rate = rate
        self.wallClock = wallClock
        self.itemIsOurs = itemIsOurs
        self.isMuted = isMuted
        self.hasRenderedFrame = hasRenderedFrame
        self.isBuffering = isBuffering
        self.volume = isMuted || !volume.isFinite ? 0 : min(1, max(0, volume))
    }
}
