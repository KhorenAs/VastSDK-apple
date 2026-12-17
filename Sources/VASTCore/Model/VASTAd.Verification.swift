//
//  VASTAd.Verification.swift
//  VASTSDK
//

import Foundation

public extension VASTAd {

    /// One `<Verification>` from `<AdVerifications>` (§3.16): a measurement
    /// vendor asking to observe this ad.
    ///
    /// The SDK parses these and hands them over; it never executes them. Running
    /// verification code means the IAB Open Measurement SDK, which is licensed
    /// separately and lives outside this package — so what belongs here is the
    /// description of what was asked for, and enough detail to report honestly
    /// when nothing runs it.
    struct Verification: Sendable, Equatable {

        /// `<Verification vendor>`. Absent on responses that predate the attribute.
        public let vendor: String?
        public let resources: [Resource]
        /// `<VerificationParameters>` — opaque to everyone but the vendor.
        public let parameters: String?
        /// `<Tracking event="verificationNotExecuted">`. Owed when the vendor's
        /// code does not run, so the vendor can tell "unmeasured" from "unserved".
        public let notExecutedTrackers: [URL]

        public init(
            vendor: String?,
            resources: [Resource],
            parameters: String? = nil,
            notExecutedTrackers: [URL] = []
        ) {
            self.vendor = vendor
            self.resources = resources
            self.parameters = parameters
            self.notExecutedTrackers = notExecutedTrackers
        }

        /// First eligible HTTPS script. Keep other resources in the raw metadata.
        public var omidResource: Resource? {
            resources.first {
                $0.kind == .javaScript && $0.isOMID &&
                $0.url.scheme?.lowercased() == "https" && $0.url.host?.isEmpty == false &&
                $0.url.user == nil && $0.url.password == nil
            }
        }

        /// One `<JavaScriptResource>` or `<ExecutableResource>`.
        public struct Resource: Sendable, Equatable {

            public enum Kind: Sendable, Equatable {
                case javaScript
                /// Native vendor code. Nothing in this SDK can run one; it is
                /// modelled so the reason reported back is the true one.
                case executable
            }

            public let kind: Kind
            public let url: URL
            /// `omid` for Open Measurement. Other values exist and are not ours.
            public let apiFramework: String?
            /// `<JavaScriptResource browserOptional>`: whether the script can run
            /// outside a browser context. Defaults to false per §3.16.
            public let browserOptional: Bool
            /// `<ExecutableResource type>`, e.g. a platform identifier.
            public let type: String?

            public init(
                kind: Kind,
                url: URL,
                apiFramework: String? = nil,
                browserOptional: Bool = false,
                type: String? = nil
            ) {
                self.kind = kind
                self.url = url
                self.apiFramework = apiFramework
                self.browserOptional = browserOptional
                self.type = type
            }

            /// Ad servers are inconsistent about the case of `omid`.
            public var isOMID: Bool { apiFramework?.lowercased() == "omid" }
        }
    }
}

public extension VASTAd.Verification {

    /// Wire values for VAST 4.3 §3.17.4 verificationNotExecuted.
    enum NotExecutedReason: Int, Sendable, Equatable {
        /// Only an explicit publisher decision is a rejection.
        case rejected = 1
        /// Older adapters used this name when no integration was available.
        public static let notExecuted = Self.resourceNotSupported
        case resourceNotSupported = 2
        /// Report only an observed loading error or timeout.
        case resourceLoadError = 3
    }
}

extension VASTAd.Verification {
    package func failureBeacons(reason: NotExecutedReason, adID: String) -> [VASTBeacon] {
        var sent = Set<URL>()
        return notExecutedTrackers.filter { sent.insert($0).inserted }.map {
            VASTBeacon(kind: .verificationNotExecuted(reason), url: $0, adID: adID)
        }
    }
}
