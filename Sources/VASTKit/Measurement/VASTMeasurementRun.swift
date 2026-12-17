import Foundation
import VASTCore

/// Live capabilities for requests and tracking macros. Never infer support from
/// the presence of a vendor in a response or the existence of an observer.
struct VASTMeasurementCapabilities: Sendable {
    let partner: String?
    let vendors: [String]

    @MainActor
    init(_ adapter: (any iVASTAdMeasurement)?) {
        guard let adapter, adapter.isReady, let value = adapter.omidPartner,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            partner = nil
            vendors = []
            return
        }
        partner = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen: Set<String> = []
        vendors = adapter.supportedVerificationVendors.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter {
            !$0.isEmpty && seen.insert($0).inserted
        }
    }
}

@MainActor
final class VASTMeasurementRun {
    let id = UUID()
    let ad: VASTAd
    private(set) var adapter: (any iVASTAdMeasurement)?
    private(set) var isCallingAdapter = false
    private(set) var resources: [Int: VASTAd.Verification.Resource] = [:]
    private weak var session: VASTAdSession?
    private var results: [Int: VASTVerificationResult] = [:]
    private var impressed = false
    private var began = false
    private var closed = false
    private var viewability: VASTViewability?
    private var playerState: VASTPlayerState

    init(session: VASTAdSession, ad: VASTAd) {
        self.session = session
        self.ad = ad
        guard session.measurementReportingEnabled else {
            closed = true
            playerState = .normal
            return
        }
        adapter = session.measurement?.isReady == true ? session.measurement : nil
        playerState = session.measurementSurface.playerState
        let capabilities = VASTMeasurementCapabilities(adapter)
        for (index, verification) in ad.adVerifications.enumerated() {
            let key = verification.vendor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard capabilities.partner != nil,
                  capabilities.vendors.isEmpty || capabilities.vendors.contains(key),
                  let resource = verification.omidResource else {
                results[index] = .failed(.resourceNotSupported)
                continue
            }
            resources[index] = resource
        }
    }

    /// Close a withdrawn adapter at the next transition. It cannot resume
    /// on a later tick or be replaced halfway through this ad.
    private func callAdapter(_ body: (any iVASTAdMeasurement) -> Void) {
        guard !closed, let adapter else { return }
        guard adapter.isReady else {
            self.adapter = nil
            if began { adapter.finish() }
            return
        }
        let wasCalling = isCallingAdapter
        isCallingAdapter = true
        defer { isCallingAdapter = wasCalling }
        body(adapter)
    }

    func begin(surface: VASTMeasurementSurface) {
        guard !began else { return }
        callAdapter { adapter in
            began = true
            adapter.begin(VASTMeasurementContext(run: self, surface: surface))
        }
    }

    func update(surface: VASTMeasurementSurface) {
        guard !closed else { return }
        callAdapter { $0.updateSurface(surface) }
        if surface.playerState != playerState {
            playerState = surface.playerState
            record(.playerStateChange(playerState))
        }
    }

    func record(_ event: VASTPlaybackEvent) {
        guard !closed else { return }
        if event == .impression {
            guard !impressed else { return }
            impressed = true
            for index in results.keys.sorted() {
                if case .failed(let reason) = results[index] { sendFailure(index, reason) }
            }
        }
        callAdapter { $0.recordPlayback(event) }
    }

    func reportVerification(at index: Int, result: VASTVerificationResult) {
        guard !closed, adapter?.isReady == true,
              resources[index] != nil, results[index] == nil else { return }
        results[index] = result
        if impressed, case .failed(let reason) = result { sendFailure(index, reason) }
    }

    private func sendFailure(_ index: Int, _ reason: VASTAd.Verification.NotExecutedReason) {
        guard !closed else { return }
        session?.send(ad.adVerifications[index].failureBeacons(reason: reason, adID: ad.id))
    }

    func reportViewability(_ result: VASTViewability) {
        guard !closed, impressed, viewability == nil else { return }
        viewability = result
        if result == .viewable { sendViewability(result) }
    }

    private func sendViewability(_ result: VASTViewability) {
        guard let asked = ad.viewableImpression else { return }
        let (kind, urls): (VASTBeacon.Kind, [URL]) = switch result {
        case .viewable: (.viewable, asked.viewable)
        case .notViewable: (.notViewable, asked.notViewable)
        case .undetermined: (.viewUndetermined, asked.viewUndetermined)
        }
        var seen: Set<URL> = []
        session?.send(urls.filter { seen.insert($0).inserted }.map {
            VASTBeacon(kind: kind, url: $0, adID: ad.id)
        })
    }

    var canReport: Bool { !closed }

    func disableReporting() {
        guard !closed else { return }
        closed = true
        let current = adapter
        adapter = nil
        if began { current?.finish() }
    }

    func finish() {
        guard !closed else { return }
        closed = true
        if impressed, viewability != .viewable {
            sendViewability(viewability ?? .undetermined)
        }
        if began { adapter?.finish() }
    }
}
