import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// All mutable delivery and database state belongs to the serial worker.
final class Client: @unchecked Sendable {
    private let worker = DispatchQueue(label: "com.easyslo.ios", qos: .utility)
    private let reportSlots = DispatchSemaphore(value: 1000)
    private let dropLock = NSLock()
    private var ingressDrops = 0 // Protected by dropLock.
    private let endpoint: URL?
    private let directory: URL?
    private let configuration: URLSessionConfiguration?
    private let clock: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private lazy var encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private lazy var decoder = JSONDecoder()
    private lazy var timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var key: String?
    private var namespace: String?
    private var store: EventStore?
    private var session: URLSession?
    private var timer: DispatchSourceTimer?
    private var lifecycle: [NSObjectProtocol] = []
    private var diagnostics = SdkDiagnostics()
    private var installationID: String?
    private var generation = UUID()
    private var batchLimit = 50
    private var attempts = 0
    private var uploading = false
    private var appVersion = "unknown"
    private var osVersion = ""

    init(
        endpoint: URL? = URL(string: "https://easyslo.com/v1/ingest/batch"),
        directory: URL? = nil,
        configuration: URLSessionConfiguration? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1.5) }
    ) {
        self.endpoint = endpoint
        self.directory = directory
        self.configuration = configuration
        self.clock = clock
        self.jitter = jitter
    }

    deinit {
        timer?.cancel()
        session?.invalidateAndCancel()
        lifecycle.forEach(NotificationCenter.default.removeObserver)
    }

    func initialize(_ key: String, customerId: String?, namespace: String?) {
        worker.async {
            self.open(key, customerId: customerId, namespace: namespace)
        }
    }

    private func open(_ key: String, customerId: String?, namespace: String?) {
        guard matches(key, #"\Amslo_(live|test)_[a-f0-9]{64}\z"#),
              customerId.map(Self.validCustomerID) ?? true,
              namespace.map({ !$0.isEmpty && $0.utf8.prefix(257).count <= 256 }) ?? true,
              let endpoint else {
            diagnostics.initializationErrors += 1
            diagnostics.lastError = "invalid_configuration"
            return
        }
        if self.key == key, self.namespace == namespace {
            if let customerId { diagnostics.customerId = customerId }
            return
        }

        close()
        do {
            let manager = FileManager.default
            let folder = try directory ?? manager
                .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("com.easyslo.ios", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            if directory == nil {
                var localFolder = folder
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try localFolder.setResourceValues(attributes)
            }
            let scope = "\(endpoint.absoluteString):\(namespace == nil ? "key" : "namespace"):\(namespace ?? key)"
            let digest = SHA256.hash(data: Data(scope.utf8)).prefix(16)
                .map { String(format: "%02x", $0) }.joined()
            let store = try EventStore(file: folder.appendingPathComponent("\(digest).sqlite3"))
            let installationID = try store.customerID()
            let pending = try store.count()
            self.store = store
            self.installationID = installationID
            self.key = key
            self.namespace = namespace
            diagnostics.customerId = customerId ?? installationID
            diagnostics.pending = pending
            diagnostics.lastError = nil
            readMetadata()
            let transport = configuration ?? .ephemeral
            transport.timeoutIntervalForRequest = 15
            transport.timeoutIntervalForResource = 15
            transport.httpShouldSetCookies = false
            transport.urlCache = nil
            session = URLSession(configuration: transport, delegate: UploadDelegate(), delegateQueue: nil)
            startTriggers()
            drain()
        } catch {
            diagnostics.initializationErrors += 1
            diagnostics.storageErrors += 1
            diagnostics.lastError = "initialization_error"
        }
    }

    private func readMetadata() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String
        appVersion = String((build.map { "\(version)+\($0)" } ?? version).unicodeScalars.prefix(64))
        if appVersion.isEmpty { appVersion = "unknown" }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    }

    private func startTriggers() {
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.drain() }
        self.timer = timer
        timer.resume()
        #if canImport(UIKit)
        lifecycle = [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil) { [weak self] _ in
                self?.flush()
            }
        }
        #endif
    }

    func setCustomerId(_ id: String?) {
        worker.async {
            guard self.store != nil else {
                self.diagnostics.callsBeforeInitialization += 1
                return
            }
            guard id.map(Self.validCustomerID) ?? true else {
                self.diagnostics.invalidCalls += 1
                self.diagnostics.lastError = "invalid_customer_id"
                return
            }
            self.diagnostics.customerId = id ?? self.installationID
        }
    }

    private static func validCustomerID(_ id: String) -> Bool {
        matches(id, #"\A[A-Za-z0-9_.:@-]{1,128}\z"#)
    }

    func capture(_ eventKey: String, failure: Failure? = nil) {
        guard reportSlots.wait(timeout: .now()) == .success else {
            dropLock.lock()
            ingressDrops += 1
            dropLock.unlock()
            return
        }
        let date = clock()
        worker.async {
            defer { self.reportSlots.signal() }
            self.persist(eventKey, failure: failure, date: date)
        }
    }

    private func persist(_ eventKey: String, failure: Failure?, date: Date) {
        guard let store, let customerId = diagnostics.customerId else {
            diagnostics.callsBeforeInitialization += 1
            return
        }
        guard matches(eventKey, #"\A[A-Za-z0-9_.:-]{1,128}\z"#) else {
            diagnostics.invalidCalls += 1
            diagnostics.lastError = "invalid_event"
            return
        }
        let event = Event(id: UUID().uuidString.lowercased(), key: eventKey,
                          outcome: failure == nil ? "success" : "failure",
                          cause: failure?.cause, exceptionName: failure?.exceptionName, message: failure?.message,
                          occurredAt: date, appVersion: appVersion, osVersion: osVersion, customerId: customerId)
        do {
            let payload = String(decoding: try encoder.encode(event), as: UTF8.self)
            try expire(store)
            diagnostics.dropped += try store.append(EventStore.Row(id: event.id, payload: payload), at: date)
            diagnostics.pending = try store.count()
            if diagnostics.pending >= 50 { drain() }
        } catch {
            diagnostics.storageErrors += 1
            diagnostics.lastError = "storage_error"
        }
    }

    func flush() {
        worker.async { self.drain() }
    }

    private func drain(remaining: Int = 10) {
        guard !uploading, remaining > 0, let store, let session, let endpoint, let key,
              diagnostics.nextRetryAt.map({ $0 <= clock() }) ?? true else { return }

        do {
            try expire(store)
            let candidates = try store.read(limit: batchLimit)
            guard !candidates.isEmpty else { return }
            let batchID = UUID().uuidString.lowercased()
            let prefix = """
                {"schema_version":1,"batch_id":"\(batchID)","sent_at":"\(timestamp.string(from: clock()))","events":[
                """
            var body = Data(prefix.utf8)
            var ids: [String] = []
            for candidate in candidates {
                let separator = ids.isEmpty ? 0 : 1
                if body.count + candidate.payload.utf8.count + separator + 2 > 60 * 1024 { break }
                if separator == 1 { body.append(44) }
                body.append(contentsOf: candidate.payload.utf8)
                ids.append(candidate.id)
            }
            guard !ids.isEmpty else {
                retry("invalid_batch")
                return
            }
            body.append(contentsOf: "]}".utf8)

            var request = URLRequest(url: endpoint, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let activeGeneration = generation
            let sentIDs = ids
            guard let delegate = session.delegate as? UploadDelegate else { return }
            uploading = true
            delegate.send(request, via: session) { [weak self] data, response, error in
                guard let self else { return }
                self.worker.async {
                    guard self.generation == activeGeneration else { return }
                    self.uploading = false
                    self.handle(data, response: response as? HTTPURLResponse, failed: error != nil,
                                batchID: batchID, ids: sentIDs, remaining: remaining - 1)
                }
            }
        } catch {
            diagnostics.storageErrors += 1
            retry("storage_error")
        }
    }

    private func handle(
        _ data: Data?, response: HTTPURLResponse?, failed: Bool,
        batchID: String, ids: [String], remaining: Int
    ) {
        guard !failed, let response else {
            retry("network_error")
            return
        }
        let status = response.statusCode
        if status == 413, batchLimit > 1 {
            batchLimit /= 2
            drain(remaining: remaining)
            return
        }
        guard status == 200 else {
            retry("http_\(status)", after: response.value(forHTTPHeaderField: "Retry-After"),
                  pause: status == 401 || status == 403 ? 900 : nil)
            return
        }
        guard let data, data.count <= 128 * 1024,
              let batch = try? decoder.decode(BatchResponse.self, from: data),
              let results = batch.validated(for: batchID, ids: ids), let store else {
            retry("invalid_response")
            return
        }
        do {
            try store.remove(ids: ids)
            for result in results {
                switch result.status {
                case .accepted: diagnostics.accepted += 1
                case .duplicate: diagnostics.duplicates += 1
                case .rejected: diagnostics.rejected += 1
                }
            }
            diagnostics.pending = try store.count()
            diagnostics.lastError = nil
            diagnostics.nextRetryAt = nil
            attempts = 0
            drain(remaining: remaining)
        } catch {
            diagnostics.storageErrors += 1
            retry("storage_error")
        }
    }

    private func expire(_ store: EventStore) throws {
        let count = try store.expire(before: clock().addingTimeInterval(-7 * 24 * 60 * 60))
        diagnostics.expired += count
        diagnostics.pending = max(0, diagnostics.pending - count)
    }

    private func retry(_ reason: String, after header: String? = nil, pause: TimeInterval? = nil) {
        attempts = min(attempts + 1, 8)
        let delay = pause ?? pow(2, Double(attempts)) * jitter()
        let now = clock()
        let earliest = now.addingTimeInterval(delay)
        var serverDate = earliest
        if let header {
            if let seconds = Int(header), seconds >= 0 {
                serverDate = now.addingTimeInterval(Double(seconds))
            } else {
                let parser = DateFormatter()
                parser.locale = Locale(identifier: "en_US_POSIX")
                parser.timeZone = TimeZone(secondsFromGMT: 0)
                parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                serverDate = parser.date(from: header) ?? earliest
            }
        }
        diagnostics.retries += 1
        diagnostics.lastError = reason
        diagnostics.nextRetryAt = max(earliest, serverDate)
    }

    func snapshot() async -> SdkDiagnostics {
        await withCheckedContinuation { continuation in
            worker.async {
                var snapshot = self.diagnostics
                self.dropLock.lock()
                snapshot.dropped += self.ingressDrops
                self.dropLock.unlock()
                continuation.resume(returning: snapshot)
            }
        }
    }

    func dispose() {
        worker.async { self.close() }
    }

    private func close() {
        generation = UUID()
        uploading = false
        timer?.cancel()
        timer = nil
        session?.invalidateAndCancel()
        session = nil
        lifecycle.forEach(NotificationCenter.default.removeObserver)
        lifecycle.removeAll()
        store = nil
        key = nil
        namespace = nil
        installationID = nil
        diagnostics.pending = 0
        diagnostics.customerId = nil
        diagnostics.nextRetryAt = nil
        attempts = 0
        batchLimit = 50
    }
}

// One active upload per session. Keep all mutable state on the serial delegate queue.
private final class UploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var body = Data()
    private var overflow = false
    private var completion: (@Sendable (Data?, URLResponse?, Error?) -> Void)?

    func send(_ request: URLRequest, via session: URLSession,
              completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) {
        let task = session.dataTask(with: request)
        session.delegateQueue.addOperation {
            self.completion = completion
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !overflow else { return }
        guard data.count <= 128 * 1024 - body.count else {
            overflow = true
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion?(overflow ? nil : body, task.response, error)
        completion = nil
        body = Data()
        overflow = false
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
