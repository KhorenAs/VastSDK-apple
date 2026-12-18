# Integrating video measurement

VASTKit owns playback and VAST HTTP tracking. The app owns the measurement
provider, platform support and permissions. This package contains no OM SDK,
service script or partner credentials. Use one adapter per session.

## Observe a break

Copy [MockMeasurementAdapter.swift](../Examples/Measurement/MockMeasurementAdapter.swift)
into a test target. Install the adapter on the main actor before loading a tag.

```swift
let session = VASTAdSession(player: player)
let observer = MockMeasurementAdapter()
session.measurement = observer
session.setMeasurementView(playerView, playerLayer: playerLayer, obstructions: [
    .init(view: skipButton, purpose: .videoControls, reason: "Skip ad")
])
try await session.load(tag: tagURL)
_ = await session.play()
let runs = observer.completedRuns
```

The mock records local events without claiming OMID support. For offline tests
supply an in-memory loader and transport. The session still sends the tag's VAST
trackers when using the default transport.

## Supply real views

Pass the UIView or NSView that displays the video and its AVPlayerLayer when
available. Call `setMeasurementView` again when the player or controls change.
The session stores weak references. `attach(to:)` creates a controls overlay.
Only explicitly listed controls are candidates for friendly obstructions.
Never classify the full overlay or a covering modal as friendly by default.

The [SwiftUI example](../Examples/Shared/PlayerLayerView.swift) registers the
underlying platform view and calls `clearMeasurementView(view)` on dismantle.
Dismantling an old view leaves its replacement intact. A SwiftUI overlay alone
cannot supply the video view. The [UIKit example](../Examples/UIKitDemo/AdBreakViewController.swift)
and [AppKit example](../Examples/AppKitDemo/AdBreakWindowController.swift) also
pass an individual skip control.

Handle each `updateSurface` by replacing stale view and obstruction registrations.
PiP clears the reported video and controls while its window is inaccessible.
Use `setMeasurementPlayerState` for host-managed transitions. The SDK reports
fullscreen, expand, collapse and coordinated PiP transitions. Missing views and
occlusion require a real measurement decision or an undetermined result.

## Connect a provider

Implement `iVASTAdMeasurement` on the main actor. Only return `isReady == true`
for an enabled platform and a usable, permitted integration. Return the real
partner name and version as `omidPartner`, for example `ExamplePartner/1.0`.
List supported vendor keys in `supportedVerificationVendors`. A nonempty list
restricts resource selection to those keys. An empty list leaves selection open.

Initial requests, wrapper hops and trackers read current capabilities. With a
ready partner, `[OMIDPARTNER]` carries the encoded partner, `[APIFRAMEWORKS]`
is `7` and `[VERIFICATIONVENDORS]` joins encoded keys with commas. Unavailable
values use `-1`. Vendor keys come from the adapter before any response arrives.
Set `session.measurementReportingEnabled = false` before loading a tag if policy
prohibits measurement. Disabling it during an ad closes the adapter, invalidates
its token and suppresses all further verification and viewability reports for
that creative. Re-enabling takes effect on the next creative. The default
transport makes one attempt per measurement result URL and never queues it.
Keep consent checks in the provider and transport for ordinary VAST traffic and
requests already in flight.

Every ready adapter receives one `begin(context)` per ad and one `finish()`.
The session captures that adapter for the ad. If readiness is withdrawn it
closes the adapter on the next transition. The session also closes on completion,
skip, error, cancellation or `stop()`. Stop the session when tearing down the
player. Keep provider calls short, handle provider errors locally and never
block playback on a script or network response.

Each context has a fresh `playbackID`, even for repeated VAST ad IDs. Capture
the context in callbacks. Its weak reference expires when the run ends. Use
`context.surface` at begin, then follow `updateSurface` for replacements.

### Media preparation in 2.1.0

The session chooses a rendition using the registered player layer or view.
Each creative gets a single measurement context across all
[preparation attempts](../README.md#media-quality-and-startup-fallback).
Only the item that becomes ready triggers `loaded`. At that point the
selection is final, even before the first frame. If every URL fails to
prepare, the session reports one creative failure and finishes the context
without an impression. A substitute ad starts its own context.

### Event order

The adapter receives `recordPlayback` once per observed transition regardless
of tracker count. A 20-second ad playing through at 1× produces the following
events even with no tracking URLs.

| When | Event |
| --- | --- |
| Media ready | `loaded` |
| First video frame | `impression`, then `start(duration:volume:)` |
| 5, 10 and 15 seconds of continuous playback | `firstQuartile`, `midpoint`, `thirdQuartile` |
| Full coverage or item end within one final sample of full coverage | `complete` |

A positive rate alone cannot trigger an impression. The default clock checks
the active ad item during playback and the registered layer's readiness for
display. Without a layer it checks display-timed AVPlayerItemVideoOutput frame
availability. Neither signal establishes viewability. A seek to the end or 97%
progress alone cannot complete the ad.

The stream also carries `pause`, `resume`, `bufferStart`, `bufferFinish`,
`volumeChange` (effective player volume from 0 to 1), `playerStateChange`,
`clickThrough`, `skip`, `error` and requested progress offsets. Handle terminal
events before releasing provider resources in `finish()`. Cancellation closes
the run without manufacturing a completion.

### Verification

For each entry in `context.selectedResources` use the index to read the
matching `context.verifications[index]`, including its opaque parameters.
Selection takes the first eligible HTTPS OMID JavaScript resource per entry.
Identical vendor names can occur several times. Send a confirmed result through
the captured context, for example `context.reportVerification(at: index,
result: .failed(.resourceLoadError))`. Use `.executed` only when known.
Starting a provider session alone proves no individual result.

| VAST 4.3 reason | Result |
| --- | --- |
| 1 | `.rejected` for explicit publisher rejection |
| 2 | `.resourceNotSupported` for an unavailable adapter, unsupported vendor or missing eligible resource |
| 3 | `.resourceLoadError` for an observed load error or timeout |

The first result wins per index. Unsupported entries receive reason 2
automatically. No load failure is inferred from silence. The session sends
each distinct `verificationNotExecuted` URL for that entry once at impression
or when a later failure is reported, with its own `[REASON]`. After finish,
callbacks cannot affect the next ad.

### Viewability

After impression, use `context.reportViewability(.viewable)` at a verified
threshold or pass a captured token to
`session.reportViewability(.viewable, playbackID: id)`. Only report
`.notViewable` once the measurement is final. The first result wins.
The session sends `Viewable` immediately and `NotViewable` or
`ViewUndetermined` at finish. Without a decision the result is undetermined.
Only the chosen group's URLs fire. No frame means no viewability result.

## Migrating from 1.8.4

| Existing integration | Action |
| --- | --- |
| `record(_:)` | The default bridge still forwards the original event vocabulary. Implement `recordPlayback(_:)` for the full stream. |
| Adapter with no partner | It remains a local observer. Explicitly opt into readiness when declaring a partner. An explicitly unready adapter receives no begin or events. |
| `reportVerificationNotExecuted` | Use only from a synchronous adapter callback. Move asynchronous reports to the indexed context method. |
| Custom `VASTTick` clock | Supply `hasRenderedFrame` from actual presentation evidence. The legacy initializer defaults to false. Pass buffering and effective volume as available. |
| Exhaustive `VASTBeacon.Kind` switches | Add `.viewable` and `.notViewable` alongside `.viewUndetermined`. |
| Exhaustive `NotExecutedReason` switches | Handle `.rejected` explicitly. The legacy `.notExecuted` value aliases `.resourceNotSupported` (2). |

The updated public enum cases can break exhaustive switches at compile time.
These source changes first shipped in 2.0.0. After adapting the affected call
sites, set the SwiftPM dependency to `from: "2.1.0"`.
