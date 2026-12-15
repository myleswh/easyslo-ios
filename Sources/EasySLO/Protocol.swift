import Foundation

struct Event: Encodable, Sendable {
    let id: String
    let key: String
    let outcome: String
    let cause: String?
    let exceptionName: String?
    let message: String?
    let occurredAt: Date
    let appVersion: String
    let osVersion: String
    let customerId: String

    private let platform = "ios"
    private let sdkVersion = "0.1.1"

    enum CodingKeys: String, CodingKey {
        case id = "event_id"
        case key = "event_key"
        case outcome, cause, message, platform
        case exceptionName = "exception_name"
        case occurredAt = "occurred_at"
        case appVersion = "app_version"
        case osVersion = "os_version"
        case customerId = "customer_id"
        case sdkVersion = "sdk_version"
    }
}

struct BatchResponse: Decodable {
    enum Status: String, Decodable {
        case accepted, duplicate, rejected
    }

    struct Result: Decodable {
        let event_id: String
        let status: Status
        let reason: String?
    }

    let batch_id: String
    let results: [Result]

    func validated(for batchID: String, ids: [String]) -> [Result]? {
        guard batch_id == batchID, ids.count == results.count,
              Set(ids) == Set(results.map(\.event_id)),
              results.allSatisfy({ $0.status != .rejected || $0.reason != nil }) else {
            return nil
        }
        return results
    }
}

struct Failure: Sendable {
    let cause: String
    let exceptionName: String?
    let message: String?

    init(error: Error?, statusCode: Int?, message: String?) {
        let urlError = error as? URLError
        if let statusCode, (400..<500).contains(statusCode) {
            cause = "HTTP_4XX"
        } else if let statusCode, (500..<600).contains(statusCode) {
            cause = "HTTP_5XX"
        } else if let urlError {
            switch urlError.code {
            case .timedOut:
                cause = "TIMEOUT"
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .secureConnectionFailed, .serverCertificateHasBadDate,
                 .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired, .dataNotAllowed, .internationalRoamingOff,
                 .callIsActive:
                cause = "NETWORK"
            default:
                cause = "OTHER"
            }
        } else {
            cause = "OTHER"
        }

        let name = urlError == nil ? error.map { String(describing: type(of: $0)) } : "URLError"
        exceptionName = name.flatMap {
            matches($0, #"\A[A-Za-z_$][A-Za-z0-9_$.,<>? ]{0,127}\z"#) ? $0 : nil
        }
        // Process a bounded prefix and stop at the first line break.
        let scalars = (message ?? "").unicodeScalars.prefix(1024).prefix {
            !CharacterSet.newlines.contains($0)
        }
        let short = String(String.UnicodeScalarView(scalars))
            .components(separatedBy: CharacterSet.whitespaces.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let bounded = String(String.UnicodeScalarView(short.unicodeScalars.prefix(20)))
            .trimmingCharacters(in: .whitespaces)
        self.message = bounded.isEmpty ? nil : bounded
    }
}

func matches(_ value: String, _ pattern: String) -> Bool {
    value.utf8.prefix(129).count <= 128 && value.range(of: pattern, options: .regularExpression) != nil
}
