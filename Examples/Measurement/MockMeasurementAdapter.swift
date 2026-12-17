import VASTCore
import VASTKit

/// A local observer for integration tests. It has no OM partner, never
/// advertises OMID and never loads vendor resources or sends network traffic.
@MainActor
final class MockMeasurementAdapter: iVASTAdMeasurement {
    private(set) var context: VASTMeasurementContext?
    private(set) var surface: VASTMeasurementSurface?
    private(set) var events: [VASTPlaybackEvent] = []
    private(set) var completedRuns: [[VASTPlaybackEvent]] = []

    func begin(_ context: VASTMeasurementContext) {
        self.context = context
        surface = context.surface
        events = []
    }

    func updateSurface(_ surface: VASTMeasurementSurface) {
        self.surface = surface
    }

    func recordPlayback(_ event: VASTPlaybackEvent) {
        events.append(event)
    }

    func finish() {
        completedRuns.append(events)
        context = nil
        surface = nil
    }
}
