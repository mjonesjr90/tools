/// Whether the agent can inject input, and why not. The body of the `inputStatus` control message,
/// and what an `InputSink` reports about itself.
public struct InputStatus: Sendable, Equatable, Codable {
    /// Why input is off. Stored as a string so a reason added later still decodes.
    public struct Reason: RawRepresentable, Sendable, Hashable, Codable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The agent lacks the Accessibility permission.
        public static let accessibilityDenied = Reason(rawValue: "accessibilityDenied")
        /// "Allow control" is switched off on the Mac.
        public static let disabled = Reason(rawValue: "disabled")

        public init(from decoder: any Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    /// False means the session is view-only; `reason` says why.
    public var enabled: Bool
    public var reason: Reason?
    /// A password field has focus on the Mac.
    public var secureInput: Bool?
    /// The Mac's screen is locked.
    public var locked: Bool?
    /// The Mac's double-click interval, for the client's click counting.
    public var doubleClickMs: Int?

    public init(
        enabled: Bool, reason: Reason? = nil, secureInput: Bool? = nil, locked: Bool? = nil, doubleClickMs: Int? = nil
    ) {
        self.enabled = enabled
        self.reason = reason
        self.secureInput = secureInput
        self.locked = locked
        self.doubleClickMs = doubleClickMs
    }
}

/// The name the design gives the control message body.
public typealias InputStatusMessage = InputStatus

extension Capabilities {
    /// The feature flag both sides list when they speak the input stream.
    public static let inputFeature = "input"
}
