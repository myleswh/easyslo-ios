import Foundation

/// Reports completed operations to EasySLO.
public enum EasySlo {
    private static let client = Client()

    /// Schedules initialization. Call once at startup and continue launching the app immediately.
    /// Reports submitted afterward wait in order for local setup on the SDK worker.
    /// Reuse a queue namespace across key rotations within the same project and environment.
    public static func initialize(
        _ key: String,
        customerId: String? = nil,
        queueNamespace: String? = nil
    ) {
        client.initialize(key, customerId: customerId, namespace: queueNamespace)
    }

    /// Schedules one successful outcome for a stable event key.
    public static func success(_ eventKey: String) {
        client.capture(eventKey)
    }

    /// Schedules one failure. An explicit HTTP 4xx or 5xx status takes precedence.
    /// Captures up to 200 Unicode scalars of the error's first line of text.
    /// Supply a non-sensitive `message` to override that text.
    public static func failure(_ eventKey: String, _ error: Error, statusCode: Int? = nil, message: String? = nil) {
        client.capture(eventKey, failure: Failure(error: error, statusCode: statusCode, message: message))
    }

    /// Schedules a failure for an HTTP response that the app treats as unsuccessful.
    public static func failure(_ eventKey: String, statusCode: Int, message: String? = nil) {
        client.capture(eventKey, failure: Failure(error: nil, statusCode: statusCode, message: message))
    }

    /// Reports a failed URLSession response. Supply only a buffered body approved for telemetry.
    public static func failure(_ eventKey: String, response: HTTPURLResponse, body: Data? = nil) {
        failure(eventKey, statusCode: response.statusCode,
                message: Failure.responseMessage(body, contentType: response.value(forHTTPHeaderField: "Content-Type")))
    }

    /// Sets the ID for future events. Pass nil to restore the generated installation ID.
    public static func setCustomerId(_ id: String?) {
        client.setCustomerId(id)
    }

    /// Requests best-effort delivery and returns immediately. Active backoff still applies.
    public static func flush() {
        client.flush()
    }

    /// Reads local counters and the current customer ID without blocking the calling thread.
    public static func diagnostics() async -> SdkDiagnostics {
        await client.snapshot()
    }

    /// Stops delivery and closes the queue after previously scheduled reports are written.
    public static func dispose() {
        client.dispose()
    }
}

/// Local counters for the current SDK session.
public struct SdkDiagnostics: Sendable {
    /// Events confirmed as accepted by EasySLO.
    public internal(set) var accepted = 0
    /// Events previously received by EasySLO.
    public internal(set) var duplicates = 0
    /// Events rejected by EasySLO.
    public internal(set) var rejected = 0
    /// Reports discarded to keep the queue bounded.
    public internal(set) var dropped = 0
    /// Reports removed after the seven-day retention period.
    public internal(set) var expired = 0
    /// Reports waiting for delivery.
    public internal(set) var pending = 0
    /// Delivery attempts deferred by errors.
    public internal(set) var retries = 0
    /// Local storage failures.
    public internal(set) var storageErrors = 0
    /// Calls made with invalid event keys or customer IDs.
    public internal(set) var invalidCalls = 0
    /// Initialization failures.
    public internal(set) var initializationErrors = 0
    /// Reports or customer ID changes called before an SDK session is active.
    public internal(set) var callsBeforeInitialization = 0
    /// A short code for the latest SDK error.
    public internal(set) var lastError: String?
    /// The earliest time the SDK can attempt delivery again.
    public internal(set) var nextRetryAt: Date?
    /// The customer ID used for future events.
    public internal(set) var customerId: String?
}
