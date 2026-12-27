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
    private let sdkVersion = "0.1.3"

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
        self.message = Self.shortMessage(message)
            ?? Self.shortMessage(error.map { String(describing: $0) })
    }

    private static func shortMessage(_ value: String?) -> String? {
        guard let value else { return nil }
        let prefix = String(decoding: value.utf16.prefix(1024), as: UTF16.self)
        let scalars = prefix.unicodeScalars.prefix {
            ![0x0A, 0x0D, 0x2028, 0x2029].contains($0.value)
        }
        let short = String(String.UnicodeScalarView(scalars))
            .replacingOccurrences(of: #"[\u0000-\u0020\u007F-\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000\uFEFF]+"#,
                                  with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let bounded = String(String.UnicodeScalarView(short.unicodeScalars.prefix(200)))
            .trimmingCharacters(in: .whitespaces)
        return bounded.isEmpty ? nil : bounded
    }

    static func responseMessage(_ body: Data?, contentType: String?) -> String? {
        guard let body, body.count <= 16 * 1024 else { return nil }
        if let fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            for key in ["message", "detail", "error_description", "title", "error"] {
                if let message = shortMessage(fields[key] as? String) { return message }
            }
            if let error = fields["error"] as? [String: Any] {
                for key in ["message", "detail", "description", "title"] {
                    if let message = shortMessage(error[key] as? String) { return message }
                }
            }
            return nil
        }
        guard contentType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased() == "text/plain",
            let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.contains(where: \.isNewline),
            !text.hasPrefix("<"), !text.hasPrefix("["), !text.hasPrefix("{") else { return nil }
        return shortMessage(text)
    }
}

func matches(_ value: String, _ pattern: String) -> Bool {
    value.utf8.prefix(129).count <= 128 && value.range(of: pattern, options: .regularExpression) != nil
}
