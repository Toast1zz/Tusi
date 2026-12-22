import Foundation
import XCTest
@testable import Tusi

/// What real OpenAI-compatible services send that is legal, slightly off-spec, or an
/// error in disguise. Each case is a shape a known provider or gateway produces.
@MainActor
final class ProviderCompatibilityTests: IsolatedPersistenceTestCase {
    private var registry: TranslationProtocolRegistry!
    private let remote = APIConfig(baseURL: "https://example.com/v1", apiKey: "k", model: "m")

    override func setUp() async throws {
        let suite = "com.tusi.tests.compat.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        registry = TranslationProtocolRegistry(defaults: UserDefaults(suiteName: suite)!)
        TranslationService.protocolRegistryOverride = registry
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        TranslationService.sessionOverride = URLSession(configuration: configuration)
    }

    override func tearDown() async throws {
        TranslationService.sessionOverride?.invalidateAndCancel()
        TranslationService.sessionOverride = nil
        TranslationService.protocolRegistryOverride = nil
        MockURLProtocol.handler = nil
    }

    private func reply(_ body: String, status: Int = 200) {
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
    }

    private func translate(
        _ config: APIConfig? = nil,
        outputProtocol: TranslationOutputProtocol? = .plainText
    ) async throws -> String {
        var result = ""
        for try await piece in TranslationService.stream(
            text: "你好", target: .english, tone: .standard, extra: "",
            config: config ?? remote, outputProtocol: outputProtocol
        ) { result += piece }
        return result
    }

    private func failure(_ config: APIConfig? = nil) async -> Error? {
        do { _ = try await translate(config); return nil } catch { return error }
    }

    private static func json(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(buffer, count: count)
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Streams that carry a good translation

    /// Azure OpenAI and GitHub Models open every stream with a content-filter report.
    func testMetadataChunkWithoutChoicesIsSkipped() async throws {
        reply("""
        data: {"choices":[],"created":0,"id":"","prompt_filter_results":[{"prompt_index":0}]}

        data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":null}]}

        data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """)
        let result = try await translate()
        XCTAssertEqual(result, "Hello")
    }

    /// Gateways disagree about the fields of `usage`; Tusi never reads them.
    func testUnusualUsageDoesNotDiscardTheTranslation() async throws {
        reply("""
        data: {"choices":[{"delta":{"content":"Hello"}}],"usage":{"total_tokens":"7"}}

        data: {"choices":[],"usage":{}}

        data: [DONE]

        """)
        let result = try await translate()
        XCTAssertEqual(result, "Hello")
    }

    /// Together answers "eos" where OpenAI answers "stop".
    func testProviderSpellingsOfANormalStopAreAccepted() async throws {
        for reason in ["stop", "eos", "eos_token", "stop_sequence", "end_turn", "STOP"] {
            reply(#"data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":"\#(reason)"}]}"# + "\n\n")
            let result = try await translate()
            XCTAssertEqual(result, "Hello", reason)
        }
    }

    func testAbnormalFinishReasonsStillFail() async {
        for reason in ["length", "error", "abort", "insufficient_system_resource"] {
            reply(#"data: {"choices":[{"delta":{"content":"Hel"},"finish_reason":"\#(reason)"}]}"# + "\n\n")
            let error = await failure()
            XCTAssertNotNil(error, reason)
        }
    }

    // MARK: - Errors that must say what went wrong

    func testStreamErrorShowsTheProvidersWordsWithoutAFakeStatus() async {
        for payload in [#"{"error":{"message":"upstream overloaded"}}"#, #"{"error":"upstream overloaded"}"#] {
            reply("data: \(payload)\n\n")
            let error = await failure()
            XCTAssertEqual(error?.localizedDescription, "upstream overloaded", payload)
        }
    }

    /// one-api and new-api serve their web page with status 200 when the base URL lacks
    /// `/v1`. Reported as a dropped connection, it was retried and never explained.
    func testWebPageWithStatus200PointsAtTheBaseURL() async {
        for page in ["<!doctype html><html><body>New API</body></html>", "<!DOCTYPE html>\n<html>", "<html lang=\"zh\">"] {
            for status in [200, 404] {
                reply(page, status: status)
                let error = await failure()
                XCTAssertEqual(error as? TranslationError, .webPage, "\(status) \(page)")
                XCTAssertEqual(error.map(FailureKind.classify), .configuration)
            }
        }
    }

    func testJSONErrorWithStatus200IsReportedAsItself() async {
        reply(#"{"error":{"message":"model not found"}}"#)
        let error = await failure()
        XCTAssertEqual(error?.localizedDescription, "model not found")
    }

    func testNonStreamBodyWithStatus200IsIncompatibleNotInterrupted() async {
        reply(#"{"ok":true}"#)
        let error = await failure()
        XCTAssertEqual(error as? TranslationError, .invalidResponse)
    }

    func testEmptyBodyIsStillAnInterruptedConnection() async {
        reply("")
        let error = await failure()
        XCTAssertEqual(error as? TranslationError, .truncatedStream)
    }

    func testHTTPErrorBodiesInOtherShapesAreReadable() async {
        for (body, expected) in [
            (#"{"error":"model 'x' not found"}"#, "model 'x' not found (HTTP 404)"),
            (#"{"detail":"Not Found"}"#, "Not Found (HTTP 404)"),
            (#"{"message":"no route"}"#, "no route (HTTP 404)"),
        ] {
            reply(body, status: 404)
            let error = await failure()
            XCTAssertEqual(error?.localizedDescription, expected)
        }
    }

    func testLongProviderErrorIsShortened() async throws {
        reply(#"{"error":{"message":"\#(String(repeating: "x", count: 5_000))"}}"#, status: 400)
        let error = await failure()
        let text = try XCTUnwrap(error).localizedDescription
        XCTAssertLessThan(text.count, 400)
    }

    // MARK: - Requests a model refuses

    /// OpenAI's reasoning models accept only the default temperature. The rejection must
    /// cost one retry, once, and must not be mistaken for missing structured output.
    func testRejectedTemperatureIsDroppedAndRemembered() async throws {
        var bodies: [[String: Any]] = []
        MockURLProtocol.handler = { request in
            let body = try Self.json(request)
            bodies.append(body)
            let rejected = body["temperature"] != nil
            let text = rejected
                ? #"{"error":{"message":"Unsupported value: 'temperature' does not support 0.3 with this model.","param":"temperature"}}"#
                : #"data: {"choices":[{"delta":{"content":"{\"translation\":\"Hello\"}"},"finish_reason":"stop"}]}"# + "\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: rejected ? 400 : 200, httpVersion: nil, headerFields: nil)!, Data(text.utf8))
        }
        let first = try await translate(outputProtocol: nil)
        XCTAssertEqual(first, "Hello")
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNotNil(bodies[1]["response_format"], "Structured output was never the problem")

        let second = try await translate(outputProtocol: nil)
        XCTAssertEqual(second, "Hello")
        XCTAssertEqual(bodies.count, 3, "The second translation must not repeat the rejected request")
    }

    func testRejectedTemperatureIsDroppedForPlainTextServicesToo() async throws {
        MockURLProtocol.handler = { request in
            let rejected = try Self.json(request)["temperature"] != nil
            let text = rejected ? #"{"error":{"message":"temperature is not supported"}}"#
                : #"data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}"# + "\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: rejected ? 400 : 200, httpVersion: nil, headerFields: nil)!, Data(text.utf8))
        }
        var config = remote
        config.outputProtocolPreference = .plainText
        let result = try await translate(config, outputProtocol: nil)
        XCTAssertEqual(result, "Hello")
    }

    /// FastAPI gateways reject an unknown request field with 422, not 400.
    func testStructuredOutputFallsBackOn422() async throws {
        MockURLProtocol.handler = { request in
            let rejected = try Self.json(request)["response_format"] != nil
            let text = rejected ? #"{"detail":"extra fields not permitted"}"#
                : #"data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}"# + "\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: rejected ? 422 : 200, httpVersion: nil, headerFields: nil)!, Data(text.utf8))
        }
        let result = try await translate(outputProtocol: nil)
        XCTAssertEqual(result, "Hello")
    }

    // MARK: - Reasoning models

    /// A model that is visibly thinking is not a server that went silent.
    func testReasoningKeepsTheRequestAlive() async throws {
        let original = TranslationService.firstTokenTimeout
        TranslationService.firstTokenTimeout = 0.4
        SlowStreamProtocol.chunks = (0..<6).map { index in
            index % 2 == 0
                ? #"data: {"choices":[{"delta":{"content":null,"reasoning_content":"hm"}}]}"# + "\n\n"
                : #"data: {"choices":[{"delta":{"content":"","reasoning":"hm"}}]}"# + "\n\n"
        } + [#"data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}"# + "\n\n"]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowStreamProtocol.self]
        TranslationService.sessionOverride = URLSession(configuration: configuration)
        defer { TranslationService.firstTokenTimeout = original }
        let result = try await translate()
        XCTAssertEqual(result, "Hello")
    }

    /// The consumer runs on the main actor. A stall there must not fail a fast stream.
    func testAStalledConsumerDoesNotFailAFastStream() async throws {
        let count = 2_000
        reply((0..<count).map { _ in #"data: {"choices":[{"delta":{"content":"a"}}]}"# + "\n\n" }.joined()
            + "data: [DONE]\n\n")
        var received = 0
        for try await piece in TranslationService.stream(
            text: "你好", target: .english, tone: .standard, extra: "", config: remote, outputProtocol: .plainText
        ) {
            if received == 0 { try await Task.sleep(for: .milliseconds(400)) }
            received += piece.count
        }
        XCTAssertEqual(received, count)
    }

    // MARK: - Local proxies

    /// one-api and LiteLLM run on this Mac and still want a key; Ollama has none to send.
    func testLocalServerGetsAKeyOnlyWhenThereIsOne() async throws {
        for (key, header) in [("sk-local", "Bearer sk-local"), ("", nil)] as [(String, String?)] {
            var seen: String?
            MockURLProtocol.handler = { request in
                seen = request.value(forHTTPHeaderField: "Authorization")
                let body = #"data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}"# + "\n\n"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            _ = try await translate(APIConfig(baseURL: "http://localhost:3000/v1", apiKey: key, model: "m"))
            XCTAssertEqual(seen, header)
        }
    }

    // MARK: - Nothing on disk

    /// The shared URL cache writes whole requests, key and source text included, to
    /// ~/Library/Caches in plain text.
    func testSessionsKeepNoCacheCookiesOrCredentials() {
        let configuration = TranslationService.makeSecureSession(
            timeoutIntervalForRequest: 1, timeoutIntervalForResource: 1
        ).configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
    }

    func testLeftoverRequestCacheIsDeletedAndNothingElse() throws {
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("tusi-cache-\(UUID().uuidString)")
        let own = caches.appendingPathComponent("com.tusi.app"), other = caches.appendingPathComponent("com.other.app")
        addTeardownBlock { try? FileManager.default.removeItem(at: caches) }
        for directory in [own.appendingPathComponent("fsCachedData"), other] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData/BODY", "keep.txt"] {
            try Data("x".utf8).write(to: own.appendingPathComponent(name))
        }
        try Data("x".utf8).write(to: other.appendingPathComponent("Cache.db"))

        TranslationService.removeLegacyRequestCache(in: caches, bundleID: "com.tusi.app")

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: own.path), ["keep.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent("Cache.db").path))
    }
}

/// Delivers its chunks 150 ms apart, like a model that thinks before it answers.
private final class SlowStreamProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var chunks: [String] = []
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // Without a content type URLSession holds back the first bytes to guess one.
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunks = Self.chunks
        DispatchQueue.global().async { [self] in
            for chunk in chunks where !stopped {
                Thread.sleep(forTimeInterval: 0.15)
                client?.urlProtocol(self, didLoad: Data(chunk.utf8))
            }
            if !stopped { client?.urlProtocolDidFinishLoading(self) }
        }
    }

    override func stopLoading() { stopped = true }
}
