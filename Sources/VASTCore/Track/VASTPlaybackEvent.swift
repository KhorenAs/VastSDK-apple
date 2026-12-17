import Foundation

/// One observed playback transition, independent of the number of tracking URLs.
public enum VASTPlaybackEvent: Equatable, Sendable {
    case loaded
    case impression
    case start(duration: TimeInterval, volume: Float)
    case firstQuartile, midpoint, thirdQuartile, complete
    case progress(TimeInterval)
    case pause, resume, bufferStart, bufferFinish
    case volumeChange(Float)
    case playerStateChange(VASTPlayerState)
    case clickThrough, skip
    case error(VASTError)
}

public enum VASTPlayerState: Equatable, Sendable {
    case normal, expanded, collapsed, fullscreen, minimized, pictureInPicture
}
