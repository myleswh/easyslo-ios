import Foundation
import XCTest
import SQLite3
@testable import EasySLO

final class EasySLOTests: XCTestCase {
    func testRepairsQueueBeforeEviction() throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("queue.db")
        let store = try EventStore(file: file)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE totals SET events=10001", nil, nil, nil), SQLITE_OK)
        for id in ["one", "two"] {
            XCTAssertEqual(try store.append(.init(id: id, payload: "{}"), at: Date()), 0)
        }
        XCTAssertEqual(try store.count(), 2)
    }

    func testFailureBucketsAndStatusPrecedence() {
        let timeout = URLError(.timedOut)
        let network = URLError(.cannotFindHost)
        let cancelled = URLError(.cancelled)
        let cases: [(Error, Int?, String)] = [
            (timeout, 399, "TIMEOUT"),
            (timeout, 400, "HTTP_4XX"),
            (network, 499, "HTTP_4XX"),
            (cancelled, 500, "HTTP_5XX"),
            (timeout, 599, "HTTP_5XX"),
            (network, 600, "NETWORK"),
            (cancelled, nil, "OTHER"),
            (NSError(domain: "app", code: NSURLErrorTimedOut), nil, "OTHER"),
            (NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), nil, "TIMEOUT"),
            (URLError(.secureConnectionFailed), nil, "NETWORK"),
            (URLError(.networkConnectionLost), nil, "NETWORK"),
        ]
        for (error, status, expected) in cases {
            let failure = Failure(error: error, statusCode: status, message: "HTTP 503 timeout")
            XCTAssertEqual(failure.cause, expected, "\(error) status \(String(describing: status))")
        }
    }

    func testFailureClassificationAndMessage() {
        XCTAssertEqual(Failure(error: URLError(.timedOut), statusCode: nil, message: nil).cause, "TIMEOUT")
        XCTAssertEqual(Failure(error: URLError(.notConnectedToInternet), statusCode: 404, message: nil).cause, "HTTP_4XX")
        XCTAssertEqual(Failure(error: URLError(.dnsLookupFailed), statusCode: nil, message: nil).cause, "NETWORK")
        XCTAssertEqual(Failure(error: CancellationError(), statusCode: nil, message: nil).cause, "OTHER")
        XCTAssertEqual(Failure(error: nil, statusCode: 503, message: "  too   many items\nbody").message, "too many items")
        let body = Data(#"{"error":{"detail":"Cart expired"}}"#.utf8)
        XCTAssertEqual(Failure.responseMessage(body, contentType: "application/problem+json"), "Cart expired")
        XCTAssertNil(Failure.responseMessage(Data("<html>Error</html>".utf8), contentType: "text/plain"))
        let error = DescribedError(description: "  Checkout\t\u{0}unavailable\u{2028}private details")
        XCTAssertEqual(Failure(error: error, statusCode: nil, message: nil).message, "Checkout unavailable")
        XCTAssertEqual(Failure(error: error, statusCode: nil, message: "  \n").message, "Checkout unavailable")
        XCTAssertEqual(Failure(error: error, statusCode: nil, message: "Safe override").message, "Safe override")
        let emoji = String(repeating: "🍏", count: 200)
        XCTAssertEqual(Failure(error: DescribedError(description: emoji + "extra"), statusCode: nil, message: nil).message, emoji)
        XCTAssertEqual(Failure(error: nil, statusCode: 500, message: emoji + "extra").message, emoji)
    }

    private struct DescribedError: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { "Private localized text" }
    }

    func testSQLiteRetainsIdentityAndExpiresEvents() throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("events.sqlite3")
        let now = Date()
        let id = try writeQueue(file, now)
        let reopened = try EventStore(file: file)
        XCTAssertEqual(try reopened.customerID(), id)
        XCTAssertEqual(try reopened.read(limit: 50).map(\.id), ["old", "new"])
        XCTAssertEqual(try reopened.expire(before: now.addingTimeInterval(-60)), 1)
        XCTAssertEqual(try reopened.read(limit: 50).map(\.id), ["new"])
        try reopened.remove(ids: ["new"])
        XCTAssertEqual(try reopened.count(), 0)
    }

    func testOnlyCompleteAcknowledgementsPermitRemoval() throws {
        let decoder = JSONDecoder()
        let incomplete = Data(#"{"batch_id":"b","results":[{"event_id":"1","status":"accepted"}]}"#.utf8)
        XCTAssertNil(try decoder.decode(BatchResponse.self, from: incomplete).validated(for: "b", ids: ["1", "2"]))
        let repeated = Data(#"{"batch_id":"b","results":[{"event_id":"1","status":"accepted"},{"event_id":"1","status":"duplicate"}]}"#.utf8)
        XCTAssertNil(try decoder.decode(BatchResponse.self, from: repeated).validated(for: "b", ids: ["1", "2"]))
        let rejectedWithoutReason = Data(#"{"batch_id":"b","results":[{"event_id":"1","status":"rejected"}]}"#.utf8)
        XCTAssertNil(try decoder.decode(BatchResponse.self, from: rejectedWithoutReason).validated(for: "b", ids: ["1"]))
        let complete = Data(#"{"batch_id":"b","results":[{"event_id":"2","status":"rejected","reason":"invalid"},{"event_id":"1","status":"duplicate"}]}"#.utf8)
        let batch = try decoder.decode(BatchResponse.self, from: complete)
        XCTAssertNil(batch.validated(for: "wrong", ids: ["1", "2"]))
        XCTAssertEqual(batch.validated(for: "b", ids: ["1", "2"])?.map(\.status), [.rejected, .duplicate])
    }

    func testStartupQueuesReportsAndRetriesTheSameEventIDs() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockIngest.self]
        let clock = ManualClock()
        let client = Client(directory: folder, configuration: configuration, clock: { clock.now }, jitter: { 1 })
        let key = "mslo_test_" + String(repeating: "a", count: 64)
        client.capture("too_early")
        client.initialize(key, customerId: "customer_1", namespace: "test")
        client.capture("checkout")
        client.capture("checkout", failure: Failure(error: URLError(.timedOut), statusCode: nil, message: "timeout"))
        client.capture("invalid\n")
        let ready = await client.snapshot()
        XCTAssertEqual(ready.customerId, "customer_1")
        XCTAssertEqual(ready.callsBeforeInitialization, 1)
        XCTAssertEqual(ready.invalidCalls, 1)
        XCTAssertEqual(ready.pending, 2)
        XCTAssertEqual(MockIngest.state.requests.count, 0)

        client.flush()
        let failed = try await waitFor(client) { $0.retries == 1 }
        XCTAssertEqual(failed.pending, 2)
        XCTAssertEqual(failed.lastError, "http_429")
        XCTAssertEqual(failed.nextRetryAt, clock.now.addingTimeInterval(20))
        client.flush()
        _ = await client.snapshot()
        XCTAssertEqual(MockIngest.state.requests.count, 1)

        clock.advance(20)
        client.flush()
        let delivered = try await waitFor(client) { $0.accepted == 1 && $0.duplicates == 1 }
        XCTAssertEqual(delivered.pending, 0)
        XCTAssertNil(delivered.lastError)
        let requests = MockIngest.state.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let last = try XCTUnwrap(requests.last)
        XCTAssertEqual(first.authorization, "Bearer \(key)")
        XCTAssertEqual(first.path, "/v1/ingest/batch")
        XCTAssertEqual(first.events, last.events)
        XCTAssertEqual(first.events.count, 2)
        let success = try XCTUnwrap(first.events.first { $0["outcome"] == "success" })
        let failure = try XCTUnwrap(first.events.first { $0["outcome"] == "failure" })
        XCTAssertEqual(success["platform"], "ios")
        XCTAssertNotNil(success["os_version"]?.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression))
        XCTAssertEqual(failure["os_version"], success["os_version"])
        XCTAssertEqual(success["sdk_version"], "0.1.3")
        XCTAssertEqual(success["event_key"], "checkout")
        XCTAssertEqual(success["customer_id"], "customer_1")
        XCTAssertNil(success["cause"])
        XCTAssertEqual(failure["cause"], "TIMEOUT")
        XCTAssertEqual(failure["message"], "timeout")
        XCTAssertEqual(failure["exception_name"], "URLError")

        client.setCustomerId(nil)
        let generated = await client.snapshot().customerId
        XCTAssertNotNil(generated.flatMap(UUID.init(uuidString:)))
        client.dispose()
        client.initialize("mslo_test_" + String(repeating: "b", count: 64), customerId: nil, namespace: "test")
        let rotated = await client.snapshot().customerId
        XCTAssertEqual(rotated, generated)
        client.dispose()
        _ = await client.snapshot()
    }

    private func writeQueue(_ file: URL, _ now: Date) throws -> String {
        let store = try EventStore(file: file)
        _ = try store.append(.init(id: "old", payload: "{}"), at: now.addingTimeInterval(-1000))
        _ = try store.append(.init(id: "new", payload: "{}"), at: now)
        return try store.customerID()
    }

    private func temporaryDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func waitFor(
        _ client: Client, _ ready: (SdkDiagnostics) -> Bool
    ) async throws -> SdkDiagnostics {
        for _ in 0..<250 {
            let snapshot = await client.snapshot()
            if ready(snapshot) { return snapshot }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw URLError(.timedOut)
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date()

    var now: Date { lock.withLock { time } }

    func advance(_ interval: TimeInterval) {
        lock.withLock { time.addTimeInterval(interval) }
    }
}

private final class MockIngest: URLProtocol, @unchecked Sendable {
    struct Request {
        let path: String
        let authorization: String?
        let events: [[String: String]]
    }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [Request] = []

        var requests: [Request] { lock.withLock { received } }

        func record(_ request: Request) -> Int {
            lock.withLock {
                received.append(request)
                return received.count
            }
        }
    }

    static let state = State()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url,
                  let batch = try JSONSerialization.jsonObject(with: readBody()) as? [String: Any],
                  let id = batch["batch_id"] as? String,
                  let events = batch["events"] as? [[String: String]] else { throw URLError(.cannotDecodeContentData) }
            let count = Self.state.record(Request(path: url.path,
                                                  authorization: request.value(forHTTPHeaderField: "Authorization"),
                                                  events: events))
            let status = count == 1 ? 429 : 200
            let results = events.enumerated().map { index, event in
                ["event_id": event["event_id"] ?? "", "status": index == 0 ? "accepted" : "duplicate"]
            }
            let body = try JSONSerialization.data(withJSONObject: ["batch_id": id, "results": results])
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                 headerFields: count == 1 ? ["Retry-After": "20"] : nil) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func readBody() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw URLError(.cannotDecodeContentData) }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw URLError(.cannotDecodeContentData) }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
