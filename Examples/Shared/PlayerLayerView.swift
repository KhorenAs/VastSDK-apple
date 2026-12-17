//
//  PlayerLayerView.swift
//  VASTDemo
//

import SwiftUI
import AVFoundation
import VASTKit

/// A bare `AVPlayerLayer`, with no system controls of its own.
///
/// `VideoPlayer` and `AVPlayerViewController` bring Apple's transport controls,
/// which offer a scrubber. During an ad that scrubber is a problem: VAST has no
/// concept of seeking inside a linear creative, and the tracking engine treats
/// any jump as unwatched time. Owning the surface means the host decides when a
/// scrubber exists at all.
struct PlayerLayerView {
    let player: AVPlayer
    let session: VASTAdSession
    var gravity: AVLayerVideoGravity = .resizeAspect
    /// Handed the layer once it exists.
    ///
    /// Picture in Picture is built from an `AVPlayerLayer`, not from an
    /// `AVPlayer`, so a host that never exposes its layer cannot offer the window
    /// at all — and the SDK cannot be told about a window it is not offered.
    var onLayer: ((AVPlayerLayer) -> Void)?
}

#if os(macOS)

import AppKit

extension PlayerLayerView: NSViewRepresentable {

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.attach(player: player, gravity: gravity)
        view.measure(in: session)
        onLayer?(view.playerLayer)
        return view
    }

    func updateNSView(_ nsView: PlayerHostView, context: Context) {
        nsView.attach(player: player, gravity: gravity)
        nsView.measure(in: session)
    }

    static func dismantleNSView(_ view: PlayerHostView, coordinator: ()) {
        view.measurementSession?.clearMeasurementView(view)
    }
}

final class PlayerHostView: NSView {
    weak var measurementSession: VASTAdSession?

    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    func attach(player: AVPlayer, gravity: AVLayerVideoGravity) {
        playerLayer.player = player
        playerLayer.videoGravity = gravity
    }
}

#else

import UIKit

extension PlayerLayerView: UIViewRepresentable {

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.attach(player: player, gravity: gravity)
        view.measure(in: session)
        onLayer?(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerHostView, context: Context) {
        uiView.attach(player: player, gravity: gravity)
        uiView.measure(in: session)
    }

    static func dismantleUIView(_ view: PlayerHostView, coordinator: ()) {
        view.measurementSession?.clearMeasurementView(view)
    }
}

final class PlayerHostView: UIView {
    weak var measurementSession: VASTAdSession?

    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func attach(player: AVPlayer, gravity: AVLayerVideoGravity) {
        playerLayer.player = player
        playerLayer.videoGravity = gravity
    }
}

#endif

extension PlayerHostView {
    func measure(in session: VASTAdSession) {
        guard measurementSession !== session else { return }
        measurementSession?.clearMeasurementView(self)
        measurementSession = session
        session.setMeasurementView(self, playerLayer: playerLayer)
    }
}
