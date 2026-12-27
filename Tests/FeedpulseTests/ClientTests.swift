import XCTest
@testable import Feedpulse

@MainActor
final class ClientTests: XCTestCase {
    let contract = ContractTests()
    var formId: String { contract.formId }

    func harness(store: ConfigCacheStore? = nil, clock: TestClock = TestClock(), maxAttempts: Int = 3) -> ContractTests.Harness {
        contract.makeHarness(maxAttempts: maxAttempts, store: store, clock: clock)
    }

    func count(_ path: String) -> Int { contract.requests(path).count }

    // MARK: セッションのキャッシュ

    func testSessionIsCachedUntilNearExpiry() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh(force: true)
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 1)
        XCTAssertEqual(count("/v1/config"), 2)

        h.clock.advance(860)   // 期限(900)の 40 秒前: まだ有効
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 1)

        h.clock.advance(20)    // 期限の 20 秒前（余裕 30 秒を切る）→ 事前に更新
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 2)
    }

    func testConcurrentCallsShareOneSessionAcquisition() async throws {
        let h = harness()
        contract.serve()
        _ = try await h.client.refresh()
        let client = h.client
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask { try await client.refresh(force: true) }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(count("/v1/native/session"), 1)
    }

    // MARK: config のキャッシュ

    func testFreshCacheSkipsNetworkAndMaxAgeExpires() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        try await h.client.refresh()
        XCTAssertEqual(count("/v1/config"), 1)   // cache-control: max-age=60 の間は通信しない
        h.clock.advance(61)
        try await h.client.refresh()
        XCTAssertEqual(count("/v1/config"), 2)
    }

    func testFailureFallsBackToPreviousValue() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/config": { _ in .failure(.notConnectedToInternet) }])
        h.clock.advance(120)
        let forms = try await h.client.refresh()
        XCTAssertEqual(forms.first?.version, 3)
        XCTAssertTrue(h.client.isStale)
        XCTAssertNotNil(h.client.lastRefreshError)
        XCTAssertEqual(h.client.forms.count, 1)
        // 回復したら stale が消える
        contract.serve()
        try await h.client.refresh()
        XCTAssertFalse(h.client.isStale)
        XCTAssertNil(h.client.lastRefreshError)
    }

    /// 独自 provider が `FeedpulseError` 以外を投げても、前回値へフォールバックする。
    func testCustomAttestationProviderErrorFallsBackToCache() async throws {
        struct ProviderError: Error {}
        struct FailingProvider: FeedpulseAttestationProvider {
            let error: any Error & Sendable
            func payload(forChallenge challenge: String) async throws -> FeedpulseAttestationPayload { throw error }
            func accepted(_ payload: FeedpulseAttestationPayload) async {}
            func rejected(_ payload: FeedpulseAttestationPayload) async {}
        }
        let store = MemoryConfigStore()
        contract.serve()
        try await harness(store: store).client.refresh(force: true)

        func engine(_ error: any Error & Sendable) -> FeedpulseEngine {
            var configuration = FeedpulseConfiguration(publicKey: "pk_example", appId: "com.example.app")
            configuration.urlSession = makeMockSession()
            configuration.attestation = FailingProvider(error: error)
            return FeedpulseEngine(config: configuration, env: TestClock().environment(), store: store)
        }

        let result = try await engine(ProviderError()).loadConfig(force: true)
        XCTAssertTrue(result.isStale)
        guard case .attestationUnavailable = result.error else { return XCTFail("\(String(describing: result.error))") }

        for cancellation: any Error & Sendable in [CancellationError(), URLError(.cancelled)] {
            do {
                _ = try await engine(cancellation).loadConfig(force: true)
                XCTFail("キャンセルは前回値にフォールバックせず投げる")
            } catch {
                XCTAssertEqual(error as? FeedpulseError, .cancelled)
            }
        }
    }

    func testFailureWithoutCacheThrows() async {
        let h = harness(maxAttempts: 1)
        contract.serve(["/v1/config": { _ in .failure(.timedOut) }])
        do { try await h.client.refresh(); XCTFail() } catch {
            guard case .network = error as? FeedpulseError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(h.client.lastRefreshError.map { _ in true }, true)
    }

    func testPersistedCacheIsUsedAfterRelaunch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = URL(string: "https://ingest.example.test")!
        let store = FileConfigCacheStore(directory: dir, baseURL: url, publicKey: "pk_example")
        let first = harness(store: store)
        contract.serve()
        try await first.client.refresh()

        // 再起動相当: 新しいエンジンが同じディスクから読む。通信は失敗する。
        let second = harness(store: FileConfigCacheStore(directory: dir, baseURL: url, publicKey: "pk_example"))
        contract.serve(["/v1/native/challenge": { _ in .failure(.notConnectedToInternet) }])
        let cached = await second.engine.cachedConfig
        XCTAssertEqual(cached?.forms.first?.id, formId)
        XCTAssertNotEqual(FileConfigCacheStore(directory: dir, baseURL: url, publicKey: "pk_other").fileURL, store.fileURL)
        second.clock.advance(1000)
        let forms = try await second.client.refresh()   // 古い & 通信失敗 → 前回値
        XCTAssertEqual(forms.first?.id, formId)
        XCTAssertTrue(second.client.isStale)
    }

    func testCorruptCacheFileIsIgnored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileConfigCacheStore(directory: dir, baseURL: URL(string: "https://x.test")!, publicKey: "pk_a")
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.fileURL)
        XCTAssertNil(store.load())
    }

    func testCacheControlParsing() {
        XCTAssertEqual(CacheControl.maxAge("private, max-age=60"), 60)
        XCTAssertEqual(CacheControl.maxAge("max-age=0"), 0)
        XCTAssertEqual(CacheControl.maxAge(nil), 60)
        XCTAssertEqual(CacheControl.maxAge("no-store"), 60)
    }

    func testUnknownBlockTypeSurvivesRoundTrip() throws {
        let json = #"{"widget":{"a":[1,"x",null,true]},"forms":[{"id":"i","slug":"s","name":"n","type":"future","version":1,"definition":{"blocks":[{"id":"b","type":"hologram","label":"l","required":false}]}}]}"#
        let config = try JSONDecoder().decode(FeedpulseConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.forms[0].definition.blocks[0].type, .unknown("hologram"))
        let again = try JSONDecoder().decode(FeedpulseConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(again, config)
        XCTAssertTrue(config.forms[0].validate(["b": "anything"]).isValid)
    }

    // MARK: 再送

    func testNetworkErrorsRetryWithBackoffAndSameKey() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        var n = 0
        contract.serve(["/v1/submit": { _ in
            n += 1
            return n <= 2 ? .failure(.timedOut) : Contract.fixture("submit-ok").mockResponse()
        }])
        let sub = FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"])
        _ = try await h.client.submit(sub)
        XCTAssertEqual(count("/v1/submit"), 3)
        XCTAssertEqual(h.clock.sleeps, [0.25, 0.5])   // 0.5 * 2^(n-1) * (0.5 + random(=0) * 0.5)
        XCTAssertEqual(Set(contract.requests("/v1/submit").compactMap { $0.json?["idempotencyKey"] as? String }), [sub.idempotencyKey])
    }

    func testServerErrorExhaustsAttempts() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/submit": { _ in .json(503, ["error": "internal"]) }])
        do {
            try await h.client.submit(FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"]))
            XCTFail()
        } catch let error as FeedpulseError {
            XCTAssertEqual(error.apiCode, .internal)
            XCTAssertTrue(error.isRetryable)
        }
        XCTAssertEqual(count("/v1/submit"), 3)
    }

    func testClientErrorsAreNotRetried() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/submit": { _ in .json(413, ["error": "payload_too_large"]) }])
        do {
            try await h.client.submit(FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"]))
            XCTFail()
        } catch {
            XCTAssertEqual((error as? FeedpulseError)?.apiCode, .payloadTooLarge)
            XCTAssertFalse((error as? FeedpulseError)?.isRetryable ?? true)
        }
        XCTAssertEqual(count("/v1/submit"), 1)
    }

    func testNonContractErrorBodyBecomesInvalidResponse() async throws {
        let h = harness()
        contract.serve(["/v1/config": { _ in MockResponse(status: 502, body: Data("<html>".utf8)) }])
        do { try await h.client.refresh(); XCTFail() } catch {
            XCTAssertEqual(error as? FeedpulseError, .invalidResponse(status: 502))
        }
    }

    // MARK: submit の前処理

    func testUnknownFormLoadsConfigThenThrows() async {
        let h = harness()
        contract.serve()
        do {
            try await h.client.submit(FeedpulseSubmission(formId: "nope", values: [:]))
            XCTFail()
        } catch {
            XCTAssertEqual(error as? FeedpulseError, .unknownForm("nope"))
        }
        XCTAssertEqual(count("/v1/config"), 1)
        XCTAssertEqual(count("/v1/submit"), 0)
    }

    func testSubmitLoadsConfigOnDemand() async throws {
        let h = harness()
        contract.serve()
        try await h.client.submit(FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"]))
        XCTAssertEqual(count("/v1/config"), 1)
        XCTAssertEqual(count("/v1/submit"), 1)
        XCTAssertFalse(h.client.isSubmitting)
    }

    func testInvalidIdempotencyKeyRejectedLocally() async {
        let h = harness()
        contract.serve()
        do {
            try await h.client.submit(FeedpulseSubmission(formId: formId, values: [:], idempotencyKey: "short"))
            XCTFail()
        } catch {
            guard case .invalidArgument = error as? FeedpulseError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testGeneratedIdempotencyKeysMatchContractPatternAndAreUnique() {
        let keys = (0..<200).map { _ in FeedpulseSubmission.generateIdempotencyKey() }
        XCTAssertEqual(Set(keys).count, 200)
        for k in keys {
            XCTAssertTrue(FeedpulseSubmission.isValidIdempotencyKey(k), k)
            XCTAssertEqual(k.range(of: "^[A-Za-z0-9_-]{16,64}$", options: .regularExpression) != nil, true)
        }
        XCTAssertFalse(FeedpulseSubmission.isValidIdempotencyKey("has space 12345678"))
        XCTAssertFalse(FeedpulseSubmission.isValidIdempotencyKey(String(repeating: "a", count: 65)))
    }

    func testTargetOmittedWhenAllowTargetDisabled() async throws {
        func serve(allowTarget: Bool?) {
            contract.serve(["/v1/config": { _ in
                var body = Contract.fixture("config-ok").responseBody as! [String: Any]
                var forms = body["forms"] as! [[String: Any]]
                var definition = forms[0]["definition"] as! [String: Any]
                if let allowTarget {
                    definition["allowTarget"] = allowTarget
                } else {
                    definition.removeValue(forKey: "allowTarget")
                }
                forms[0]["definition"] = definition
                body["forms"] = forms
                return .json(200, body, headers: ["cache-control": "private, max-age=60"])
            }])
        }
        let target = FeedpulseTarget(screen: "Checkout", id: "pay", path: nil, label: "Pay")
        let values: [String: FeedpulseValue] = ["title": "t", "severity": "low"]
        for allowsTarget in [false, nil] as [Bool?] {
            serve(allowTarget: allowsTarget)
            let config = FeedpulseConfiguration(
                publicKey: "pk_example", baseURL: URL(string: "https://ingest.example.test")!, appId: "com.example.app",
                attestation: AppAttestProvider(service: FakeAppAttest(), keyStore: InMemoryKeyStore()),
                urlSession: makeMockSession(), sendsAutoContext: false)
            let client = FeedpulseClient(engine: FeedpulseEngine(config: config, env: TestClock().environment(), store: MemoryConfigStore()))
            try await client.refresh(force: true)
            try await client.submit(FeedpulseSubmission(formId: formId, values: values, target: target))
            let auto = (contract.requests("/v1/submit").last?.json?["context"] as? [String: Any])?["auto"] as? [String: Any]
            XCTAssertNil(auto?["target"], "allowTarget=\(String(describing: allowsTarget))")
        }
    }

    func testAutoContextCanBeDisabled() async throws {
        let attest = FakeAppAttest()
        let config = FeedpulseConfiguration(
            publicKey: "pk_example", baseURL: URL(string: "https://ingest.example.test")!, appId: "com.example.app",
            attestation: AppAttestProvider(service: attest, keyStore: InMemoryKeyStore()),
            urlSession: makeMockSession(), sendsAutoContext: false)
        let client = FeedpulseClient(engine: FeedpulseEngine(config: config, env: TestClock().environment(), store: MemoryConfigStore()))
        contract.serve()
        try await client.submit(FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"]))
        XCTAssertNil(contract.requests("/v1/submit")[0].json?["context"])
    }

    private func submitContext(
        bundle: (version: String?, build: String?) = (nil, nil),
        appVersion: String? = nil, appBuild: String? = nil, environment: String? = nil
    ) async throws -> [String: Any]? {
        let config = FeedpulseConfiguration(
            publicKey: "pk_example", baseURL: URL(string: "https://ingest.example.test")!, appId: "com.example.app",
            attestation: AppAttestProvider(service: FakeAppAttest(), keyStore: InMemoryKeyStore()),
            urlSession: makeMockSession(), sendsAutoContext: false,
            appVersion: appVersion, appBuild: appBuild, environment: environment)
        let env = TestClock().environment(bundleVersion: bundle)
        let client = FeedpulseClient(engine: FeedpulseEngine(config: config, env: env, store: MemoryConfigStore()))
        contract.serve()
        try await client.submit(FeedpulseSubmission(formId: formId, values: ["title": "t", "severity": "low"]))
        let req = contract.requests("/v1/submit")[0]
        if let json = req.json, json["context"] != nil {
            XCTAssertEqual(try Contract.violations(json, schema: "submit-request"), [])
        }
        return req.json?["context"] as? [String: Any]
    }

    func testAppContextUsesBundleVersion() async throws {
        let ctx = try await submitContext(bundle: ("1.1.0", "45"))
        let app = ctx?["app"] as? [String: Any]
        XCTAssertEqual(app?["version"] as? String, "1.1.0")
        XCTAssertEqual(app?["build"] as? String, "45")
        XCTAssertNil(app?["environment"])
        XCTAssertNil(app?["sdk"])
    }

    func testAppContextOverridesWin() async throws {
        let ctx = try await submitContext(
            bundle: ("1.1.0", "45"), appVersion: "2.0.0", appBuild: "99", environment: "staging")
        let app = ctx?["app"] as? [String: Any]
        XCTAssertEqual(app?["version"] as? String, "2.0.0")
        XCTAssertEqual(app?["build"] as? String, "99")
        XCTAssertEqual(app?["environment"] as? String, "staging")
    }

    func testAppContextOmittedWhenNothingKnown() async throws {
        let ctx = try await submitContext(bundle: (nil, "  "), appVersion: "")
        XCTAssertNil(ctx)
    }

    func testAppContextSendsOnlyPresentKeys() async throws {
        let ctx = try await submitContext(bundle: ("1.1.0", nil))
        let app = ctx?["app"] as? [String: Any]
        XCTAssertEqual(app?["version"] as? String, "1.1.0")
        XCTAssertNil(app?["build"])
    }

    func testAppContextBlankOverrideFallsBackToBundle() async throws {
        let ctx = try await submitContext(bundle: ("1.1.0", nil), appVersion: "  ")
        XCTAssertEqual((ctx?["app"] as? [String: Any])?["version"] as? String, "1.1.0")
    }

    func testAppContextTruncatesLongValues() async throws {
        let ctx = try await submitContext(appVersion: String(repeating: "1", count: 100))
        XCTAssertEqual(((ctx?["app"] as? [String: Any])?["version"] as? String)?.count, 64)
    }

    func testDevInsecureProviderSendsDevPayload() async throws {
        let config = FeedpulseConfiguration(
            publicKey: "pk_example", baseURL: URL(string: "https://ingest.example.test")!, appId: "com.example.app",
            attestation: DevInsecureAttestationProvider(), urlSession: makeMockSession())
        let client = FeedpulseClient(engine: FeedpulseEngine(config: config, env: TestClock().environment(), store: MemoryConfigStore()))
        contract.serve()
        try await client.refresh()
        let attestation = contract.requests("/v1/native/session")[0].json?["attestation"] as? [String: String]
        XCTAssertEqual(attestation, ["type": "dev_insecure"])
        XCTAssertEqual(try Contract.violations(contract.requests("/v1/native/session")[0].json!, schema: "native-session-request"), [])
    }

    func testErrorCodeRoundTrip() {
        for raw in ["invalid_json", "challenge_expired", "invalid_idempotency_key", "project_read_only", "internal", "not_found"] {
            XCTAssertEqual(FeedpulseErrorCode(rawValue: raw).rawValue, raw)
        }
        XCTAssertEqual(FeedpulseErrorCode(rawValue: "brand_new"), .unknown("brand_new"))
        XCTAssertEqual(FeedpulseErrorCode(rawValue: "brand_new").rawValue, "brand_new")
    }
}

final class ValidatorTests: XCTestCase {
    func block(_ type: FeedpulseBlockType, required: Bool = false, maxLength: Int? = nil, min: Double? = nil, max: Double? = nil,
               options: [String]? = nil, maxFiles: Int? = nil) -> FeedpulseBlock {
        FeedpulseBlock(id: "b", type: type, label: "L", required: required, maxLength: maxLength, min: min, max: max,
                       options: options?.map { FeedpulseOption(value: $0, label: $0) }, maxFiles: maxFiles)
    }

    func run(_ b: FeedpulseBlock, _ v: FeedpulseValue?) -> FeedpulseValidationResult {
        FormValidator.validate(blocks: [b], values: v.map { ["b": $0] } ?? [:])
    }

    func testRequiredAndEmpty() {
        XCTAssertEqual(run(block(.shortText, required: true), nil).errors["b"], .required)
        XCTAssertEqual(run(block(.shortText, required: true), "").errors["b"], .required)
        XCTAssertEqual(run(block(.shortText, required: true), "  \t ").errors["b"], .required)
        XCTAssertEqual(run(block(.checkbox, required: true, options: ["a"]), []).errors["b"], .required)
        XCTAssertTrue(run(block(.shortText), nil).isValid)
        XCTAssertTrue(run(block(.shortText), "   ").cleaned.isEmpty)
    }

    func testTextNormalizationAndLimits() {
        XCTAssertEqual(run(block(.shortText), " a\u{0}b\nc ").cleaned["b"], "abc")
        XCTAssertEqual(run(block(.longText), " a\nb\u{1} ").cleaned["b"], "a\nb")
        XCTAssertEqual(run(block(.shortText, maxLength: 3), "abcd").errors["b"], .tooLong)
        XCTAssertTrue(run(block(.shortText, maxLength: 3), "abc").isValid)
        XCTAssertEqual(run(block(.shortText), .text(String(repeating: "a", count: 201))).errors["b"], .tooLong)
        XCTAssertTrue(run(block(.longText), .text(String(repeating: "a", count: 5000))).isValid)
        XCTAssertEqual(run(block(.longText), .text(String(repeating: "a", count: 5001))).errors["b"], .tooLong)
        // UTF-16 長（JS の length と同じ）: 😀 は 2
        XCTAssertEqual(run(block(.shortText, maxLength: 1), "😀").errors["b"], .tooLong)
        XCTAssertEqual(run(block(.shortText), 3).errors["b"], .type)
    }

    func testEmail() {
        XCTAssertTrue(run(block(.email), " a@b.co ").isValid)
        XCTAssertEqual(run(block(.email), "a@b").errors["b"], .invalidEmail)
        XCTAssertEqual(run(block(.email), "a b@c.d").errors["b"], .invalidEmail)
        XCTAssertEqual(run(block(.email), .text(String(repeating: "a", count: 250) + "@b.cd")).errors["b"], .invalidEmail)
    }

    func testNumberAndRating() {
        XCTAssertEqual(run(block(.number, min: 1, max: 5), 6).errors["b"], .outOfRange)
        XCTAssertEqual(run(block(.number, min: 1, max: 5), 0.5).errors["b"], .outOfRange)
        XCTAssertTrue(run(block(.number, min: 1, max: 5), 2.5).isValid)
        XCTAssertEqual(run(block(.number), "1").errors["b"], .type)
        XCTAssertEqual(run(block(.number), .number(.nan)).errors["b"], .type)
        XCTAssertEqual(run(block(.rating, max: 5), 0).errors["b"], .outOfRange)
        XCTAssertEqual(run(block(.rating, max: 5), 6).errors["b"], .outOfRange)
        XCTAssertEqual(run(block(.rating, max: 5), 2.5).errors["b"], .type)
        XCTAssertTrue(run(block(.rating, max: 5), 5).isValid)
    }

    func testChoices() {
        XCTAssertEqual(run(block(.radio, options: ["a", "b"]), "c").errors["b"], .invalidOption)
        XCTAssertTrue(run(block(.select, options: ["a"]), "a").isValid)
        XCTAssertEqual(run(block(.checkbox, options: ["a", "b"]), ["a", "x"]).errors["b"], .invalidOption)
        XCTAssertEqual(run(block(.checkbox, options: ["a", "b"]), ["a", "a", "b"]).cleaned["b"], ["a", "b"])   // 重複除去
        XCTAssertEqual(run(block(.checkbox, options: ["a"]), "a").errors["b"], .type)
    }

    func testUploads() {
        let u1 = "6f1d2c3e-4a5b-4c6d-8e7f-0a1b2c3d4e5f", u2 = "0b9f1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c2d"
        XCTAssertTrue(run(block(.image, maxFiles: 2), [.list([u1, u2])].first).isValid)
        XCTAssertEqual(run(block(.image, maxFiles: 1), .list([u1, u2])).errors["b"], .tooManyFiles)
        XCTAssertEqual(run(block(.file, maxFiles: 2), .list(["nope"])).errors["b"], .invalidUpload)
        XCTAssertEqual(run(block(.file, maxFiles: 2), .list([u1, u1])).errors["b"], .invalidUpload)
        XCTAssertTrue(run(block(.file), .list([u1, u2])).isValid)   // maxFiles 未指定は個数を制限しない
    }

    func testMultipleErrorsAndOmittedUnknownKeys() {
        let blocks = [block(.shortText, required: true), FeedpulseBlock(id: "c", type: .email, label: "", required: true)]
        let r = FormValidator.validate(blocks: blocks, values: ["c": "bad", "ignored": "x"])
        XCTAssertEqual(r.errors, ["b": .required, "c": .invalidEmail])
        XCTAssertNil(r.cleaned["ignored"])
    }
}

@MainActor
final class ReviewFixTests: XCTestCase {
    let contract = ContractTests()

    func harness(store: ConfigCacheStore? = nil, clock: TestClock = TestClock(), maxAttempts: Int = 3) -> ContractTests.Harness {
        contract.makeHarness(maxAttempts: maxAttempts, store: store, clock: clock)
    }

    func count(_ path: String) -> Int { contract.requests(path).count }

    func testRetryAfterSupportsHttpDatesAndRejectsInvalidValues() {
        let bodies = [Data(), Data("{\"error\":\"rate_limited\"}".utf8)]
        for body in bodies {
            func decode(_ value: String) -> FeedpulseAPIError? {
                let response = HTTPResponse(status: 429, headers: [
                    "date": "Sun, 06 Nov 1994 08:49:37 GMT",
                    "retry-after": value,
                ], body: body)
                if case .api(let error) = APIErrorDecoder.decode(response) { return error }
                return nil
            }
            XCTAssertEqual(decode("Sun, 06 Nov 1994 08:50:37 GMT")?.retryAfter, 60)
            XCTAssertEqual(decode("Sunday, 06-Nov-94 08:50:37 GMT")?.retryAfter, 60)
            XCTAssertEqual(decode("Sun Nov  6 08:50:37 1994")?.retryAfter, 60)
            XCTAssertEqual(decode("Sun, 06 Nov 1994 08:48:37 GMT")?.retryAfter, 0)
            XCTAssertEqual(decode(" 30 ")?.retryAfter, 30)
            for value in ["-1", "1.5", "NaN", "inf", "invalid"] {
                XCTAssertNil(decode(value)?.retryAfter)
            }
        }
    }

    func testNonJSONRateLimitIsRetriedWithRetryAfter() async throws {
        let h = contract.makeHarness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/submit": { _ in
            MockResponse(status: 429, headers: ["Retry-After": "2"], body: Data("<html>busy</html>".utf8))
        }])
        do {
            try await h.client.submit(FeedpulseSubmission(formId: contract.formId, values: ["title": "t", "severity": "low"]))
            XCTFail()
        } catch let error as FeedpulseError {
            guard case .api(let api) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(api.code, .rateLimited)
            XCTAssertEqual(api.retryAfter, 2)
            XCTAssertTrue(error.isRetryable)
        }
        XCTAssertEqual(contract.requests("/v1/submit").count, 3)
    }

    func testQuotaExceededIsNotRetried() async throws {
        let h = contract.makeHarness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/submit": { _ in .json(429, ["error": "quota_exceeded"]) }])
        do { try await h.client.submit(FeedpulseSubmission(formId: contract.formId, values: ["title": "t", "severity": "low"])); XCTFail() }
        catch { XCTAssertEqual((error as? FeedpulseError)?.apiCode, .quotaExceeded) }
        XCTAssertEqual(contract.requests("/v1/submit").count, 1)
    }

    func testFreshCacheValidationFailureDoesNotRefetchConfig() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let configsBefore = contract.requests("/v1/config").count
        do {
            try await h.client.submit(FeedpulseSubmission(formId: contract.formId, values: ["severity": "urgent"]))
            XCTFail()
        } catch FeedpulseError.validation {
        }
        XCTAssertEqual(contract.requests("/v1/config").count, configsBefore)
        XCTAssertTrue(contract.requests("/v1/submit").isEmpty)
    }

    func testSubmitRefetchesConfigOnceWhenStaleCacheFailsValidation() async throws {
        let store = MemoryConfigStore()
        let clock = TestClock()
        let h0 = harness(store: store, clock: clock)
        contract.serve()
        try await h0.client.refresh(force: true)
        var cached = store.load()!
        var config = cached.config
        var form = config.forms[0]
        let blocks = form.definition.blocks.map { block -> FeedpulseBlock in
            guard block.id == "severity" else { return block }
            return FeedpulseBlock(
                id: block.id, type: block.type, label: block.label, required: block.required,
                maxLength: block.maxLength, min: block.min, max: block.max,
                options: [FeedpulseOption(value: "low", label: "低")], maxFiles: block.maxFiles, maxTotalBytes: block.maxTotalBytes
            )
        }
        form.definition = FeedpulseFormDefinition(allowTarget: form.definition.allowTarget, blocks: blocks)
        config.forms[0] = form
        cached.config = config
        store.save(cached)
        clock.advance(61)
        let h = harness(store: store, clock: clock)
        let configsBeforeSubmit = contract.requests("/v1/config").count
        try await h.client.submit(FeedpulseSubmission(formId: contract.formId, values: ["title": "t", "severity": "high"]))
        XCTAssertEqual(count("/v1/submit"), 1)
        XCTAssertEqual(contract.requests("/v1/config").count - configsBeforeSubmit, 1)
        let severityOptions = h.client.forms.first?.definition.blocks
            .first(where: { $0.id == "severity" })?.options?.map(\.value)
        XCTAssertEqual(severityOptions, ["low", "high"])
    }

    private func serve(_ server: GatedConfigServer) {
        contract.serve(["/v1/config": { _ in server.respond() }])
    }

    private func waitForConfigRequests(_ n: Int, on server: GatedConfigServer) async throws {
        for _ in 0..<1000 where server.assigned < n { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(server.assigned, n)
    }

    func testConcurrentRefreshWithEmptyCacheDoesNotThrowWhenOlderResponseArrivesFirst() async throws {
        let store = MemoryConfigStore()
        let h = harness(store: store)
        let server = GatedConfigServer([GatedConfigServer.config(version: 2), GatedConfigServer.config(version: 9)])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(1)
        let older = try await first.value
        server.release(2)
        let newer = try await second.value
        XCTAssertEqual(older.first?.version, 2)
        XCTAssertEqual(newer.first?.version, 9)
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertNil(h.client.lastRefreshError)
        XCTAssertEqual(store.load()?.config.forms.first?.version, 9)
    }

    func testConcurrentFirstSubmitsDoNotThrowCancelled() async throws {
        let h = harness()
        let server = GatedConfigServer([GatedConfigServer.config(version: 2), GatedConfigServer.config(version: 9)])
        serve(server)
        let submission = { FeedpulseSubmission(formId: self.contract.formId, values: ["title": "t", "severity": "low"]) }
        let first = Task { try await h.client.submit(submission()) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.submit(submission()) }
        try await waitForConfigRequests(2, on: server)
        server.release(1)
        _ = try await first.value
        server.release(2)
        _ = try await second.value
        XCTAssertEqual(count("/v1/submit"), 2)
    }

    func testPublishingAnOlderResultLateDoesNotRollBack() {
        let h = harness()
        func result(version: Int, revision: UInt, error: FeedpulseError? = nil) -> FeedpulseEngine.ConfigResult {
            let config = try! JSONDecoder().decode(FeedpulseConfig.self, from: GatedConfigServer.config(version: version).body)
            return .init(config: config, isStale: error != nil, error: error, revision: revision)
        }
        h.client.publish(result(version: 9, revision: 2))
        h.client.publish(result(version: 2, revision: 1, error: .network("old")))
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertFalse(h.client.isStale)
        XCTAssertNil(h.client.lastRefreshError)
    }

    func testConcurrentConfigFetchesIgnoreOlderResponse() async throws {
        let store = MemoryConfigStore()
        let h = harness(store: store)
        let server = GatedConfigServer([GatedConfigServer.config(version: 2), GatedConfigServer.config(version: 9)])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(2)
        _ = try await second.value
        server.release(1)
        let older = try await first.value
        XCTAssertEqual(older.first?.version, 9)
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertEqual(store.load()?.config.forms.first?.version, 9)
    }

    func testRetriedConfigFetchCountsFromWhenItWasResent() async throws {
        let store = MemoryConfigStore()
        let h = harness(store: store)
        let server = GatedConfigServer([.json(503, ["error": "internal"]), GatedConfigServer.config(version: 2), GatedConfigServer.config(version: 9)])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(1)
        try await waitForConfigRequests(3, on: server)
        server.release(2)
        _ = try await second.value
        server.release(3)
        _ = try await first.value
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertEqual(store.load()?.config.forms.first?.version, 9)
    }

    func testDiscardedOlderResponseKeepsNewerFailure() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([
            GatedConfigServer.config(version: 2), GatedConfigServer.config(version: 9), .json(400, ["error": "bad_request"]),
        ])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        let third = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(3, on: server)
        server.release(2)
        _ = try await second.value
        server.release(3)
        _ = try await third.value
        XCTAssertTrue(h.client.isStale)
        server.release(1)
        let older = try await first.value
        XCTAssertEqual(older.first?.version, 9)
        XCTAssertTrue(h.client.isStale)
        XCTAssertNotNil(h.client.lastRefreshError)
    }

    func testOlderSuccessArrivingAfterNewerFailureStaysStale() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([GatedConfigServer.config(version: 9), .json(400, ["error": "bad_request"])])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(2)
        _ = try await second.value
        server.release(1)
        _ = try await first.value
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertTrue(h.client.isStale)
        XCTAssertNotNil(h.client.lastRefreshError)
    }

    func testOlderFailureWithoutCacheDoesNotReplaceNewerError() async throws {
        let h = harness()
        let server = GatedConfigServer([.json(400, ["error": "older"]), .json(400, ["error": "newer"])])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(2)
        do { _ = try await second.value; XCTFail() } catch {}
        server.release(1)
        do {
            _ = try await first.value
            XCTFail()
        } catch FeedpulseError.api(let e) {
            XCTAssertEqual(e.code, .unknown("older"))
        }
        guard case .api(let latest) = h.client.lastRefreshError else { return XCTFail("\(String(describing: h.client.lastRefreshError))") }
        XCTAssertEqual(latest.code, .unknown("newer"))
    }

    func testLateOlderResponseDoesNotRestoreFailureClearedByCacheHit() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([GatedConfigServer.config(version: 9), .json(400, ["error": "bad_request"])])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(2)
        _ = try await second.value
        XCTAssertTrue(h.client.isStale)
        try await h.client.refresh()
        XCTAssertFalse(h.client.isStale)
        server.release(1)
        _ = try await first.value
        XCTAssertFalse(h.client.isStale)
        XCTAssertNil(h.client.lastRefreshError)
    }

    private func emptyResult(revision: UInt) -> FeedpulseEngine.ConfigResult {
        var config = try! JSONDecoder().decode(FeedpulseConfig.self, from: GatedConfigServer.config(version: 1).body)
        config.forms = []
        return .init(config: config, isStale: false, error: nil, revision: revision)
    }

    func testCancelledRefreshIsNotOverwrittenByEarlierResult() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([GatedConfigServer.config(version: 9)])
        serve(server)
        let task = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch {}
        server.release(1)
        // 最初の取得（revision 1）より後、キャンセルより前に作られた結果が遅れて公開される。
        h.client.publish(emptyResult(revision: 2))
        XCTAssertEqual(h.client.lastRefreshError, .cancelled)
        XCTAssertFalse(h.client.forms.isEmpty)
    }

    func testCachedFormsLoadedAfterAFetchResultDoNotReplaceIt() async throws {
        let store = MemoryConfigStore()
        contract.serve()
        try await harness(store: store).client.refresh()
        let h = harness(store: store)
        // init が起こしたキャッシュ読み込みより先に公開する。
        h.client.publish(emptyResult(revision: 1))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.client.forms.isEmpty)
    }

    /// 先に送った要求 A を保留したまま、後の要求 B をキャンセルする。
    private func cancelLaterRefresh(_ h: ContractTests.Harness, server: GatedConfigServer) async throws
        -> Task<[FeedpulseForm], Error> {
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        second.cancel()
        do { _ = try await second.value; XCTFail() } catch {}
        XCTAssertEqual(h.client.lastRefreshError, .cancelled)
        return first
    }

    func testEarlierRequestSucceedingAfterCancelKeepsCancelReason() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([
            GatedConfigServer.config(version: 9), GatedConfigServer.config(version: 10), GatedConfigServer.config(version: 11),
        ])
        let first = try await cancelLaterRefresh(h, server: server)
        server.release(1)
        _ = try await first.value
        XCTAssertEqual(h.client.forms.first?.version, 9)
        XCTAssertEqual(h.client.lastRefreshError, .cancelled)
        server.release(2)
        // キャンセルより後に送った要求が成功すれば消える。
        server.release(3)
        try await h.client.refresh(force: true)
        XCTAssertNil(h.client.lastRefreshError)
    }

    func testEarlierRequestFailingAfterCancelKeepsCancelReason() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([.json(400, ["error": "bad_request"]), GatedConfigServer.config(version: 10)])
        let first = try await cancelLaterRefresh(h, server: server)
        server.release(1)
        _ = try await first.value
        XCTAssertTrue(h.client.isStale)
        XCTAssertEqual(h.client.lastRefreshError, .cancelled)
        server.release(2)
    }

    func testEarlierRequestFailingWithoutCacheAfterCancelKeepsCancelReason() async throws {
        let h = harness()
        let server = GatedConfigServer([.json(400, ["error": "bad_request"]), GatedConfigServer.config(version: 10)])
        let first = try await cancelLaterRefresh(h, server: server)
        server.release(1)
        do { _ = try await first.value; XCTFail() } catch {}
        XCTAssertEqual(h.client.lastRefreshError, .cancelled)
        server.release(2)
    }

    func testCacheHitAfterCancelClearsCancelReason() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([GatedConfigServer.config(version: 9), GatedConfigServer.config(version: 10)])
        let first = try await cancelLaterRefresh(h, server: server)
        try await h.client.refresh()
        XCTAssertNil(h.client.lastRefreshError)
        server.release(1)
        _ = try await first.value
        XCTAssertNil(h.client.lastRefreshError)
        server.release(2)
    }

    func testMockDoesNotNotifyAfterStopLoading() {
        final class Spy: NSObject, URLProtocolClient, @unchecked Sendable {
            private let lock = NSLock()
            private var stopped = false
            private var late = 0
            var lateCalls: Int { lock.lock(); defer { lock.unlock() }; return late }
            func markStopped() { lock.lock(); stopped = true; lock.unlock() }
            private func record() { lock.lock(); if stopped { late += 1 }; lock.unlock() }
            func urlProtocol(_ p: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) { record() }
            func urlProtocol(_ p: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) { record() }
            func urlProtocol(_ p: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) { record() }
            func urlProtocol(_ p: URLProtocol, didLoad data: Data) { record() }
            func urlProtocolDidFinishLoading(_ p: URLProtocol) { record() }
            func urlProtocol(_ p: URLProtocol, didFailWithError error: Error) { record() }
            func urlProtocol(_ p: URLProtocol, didReceive challenge: URLAuthenticationChallenge) { record() }
            func urlProtocol(_ p: URLProtocol, didCancel challenge: URLAuthenticationChallenge) { record() }
        }
        // 停止してから解放する場合と、停止と解放が競合する場合。
        for iteration in 0..<200 {
            let gate = DispatchSemaphore(value: 0)
            MockURLProtocol.reset { _ in
                var response = MockResponse.json(200, [:] as [String: Any])
                response.gate = gate
                return response
            }
            let spy = Spy()
            let loading = MockURLProtocol(
                request: URLRequest(url: URL(string: "https://ingest.example.test/v1/config")!), cachedResponse: nil, client: spy)
            loading.startLoading()
            if iteration % 2 == 0 {
                loading.stopLoading()
                spy.markStopped()
                gate.signal()
            } else {
                gate.signal()
                loading.stopLoading()
                spy.markStopped()
            }
            Thread.sleep(forTimeInterval: 0.002)
            XCTAssertEqual(spy.lateCalls, 0, "iteration \(iteration)")
            if spy.lateCalls > 0 { break }
        }
    }

    func testOlderConfigFetchFailureDoesNotMarkNewerResultStale() async throws {
        let h = harness()
        contract.serve()
        try await h.client.refresh()
        let server = GatedConfigServer([.json(400, ["error": "bad_request"]), GatedConfigServer.config(version: 9)])
        serve(server)
        let first = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(1, on: server)
        let second = Task { try await h.client.refresh(force: true) }
        try await waitForConfigRequests(2, on: server)
        server.release(2)
        _ = try await second.value
        server.release(1)
        let older = try await first.value
        XCTAssertEqual(older.first?.version, 9)
        XCTAssertFalse(h.client.isStale)
        XCTAssertNil(h.client.lastRefreshError)
    }

    func testNewlyPublishedFormRefetchesDespiteFreshCache() async throws {
        let h = contract.makeHarness()
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/config": { _ in
            var body = Contract.fixture("config-ok").responseBody as! [String: Any]
            var forms = body["forms"] as! [[String: Any]]
            var second = forms[0]; second["id"] = "11111111-2222-4333-8444-555555555555"; forms.append(second)
            body["forms"] = forms
            return .json(200, body, headers: ["cache-control": "private, max-age=60"])
        }])
        try await h.client.submit(FeedpulseSubmission(formId: "11111111-2222-4333-8444-555555555555", values: ["title": "t", "severity": "low"]))
        XCTAssertEqual(contract.requests("/v1/config").count, 1)
    }

    func testInvalidStoredKeyIsRecreatedInSameCall() async throws {
        final class Failing: AppAttestServing, @unchecked Sendable {
            var isSupported = true
            func generateKey() async throws -> String { "bmV3S2V5" }
            func attestKey(_ k: String, clientDataHash: Data) async throws -> Data { Data("a".utf8) }
            func generateAssertion(_ k: String, clientDataHash: Data) async throws -> Data { throw NSError(domain: "com.apple.devicecheck.error", code: 3) }
        }
        let store = InMemoryKeyStore("b2xk")
        let p = AppAttestProvider(service: Failing(), keyStore: store)
        let payload = try await p.payload(forChallenge: String(repeating: "A", count: 48))
        XCTAssertEqual(payload, .attestation(keyId: "bmV3S2V5", attestation: "YQ=="))
        XCTAssertNil(store.load())
    }

    func testJSWhitespaceTrim() {
        let b = FeedpulseBlock(id: "b", type: .shortText, label: "", required: true)
        XCTAssertEqual(FormValidator.validate(blocks: [b], values: ["b": "\u{FEFF}"]).errors["b"], .required)
        XCTAssertEqual(FormValidator.validate(blocks: [b], values: ["b": "\u{FEFF}x\u{3000}"]).cleaned["b"], "x")
    }

    // MARK: レビュー指摘の回帰

    func testSessionCacheSurvivesFastDeviceClock() async throws {
        // 端末時計がサーバーより 1000 秒進んでいても、取得時点からの相対時間で判定する。
        let h = harness(clock: TestClock(Date(timeIntervalSince1970: 1_700_001_000)))
        contract.serve()
        try await h.client.refresh(force: true)
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 1)
        h.clock.advance(880)
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 2)
    }

    func testSessionLifetimeUsesServerDateHeader() async throws {
        let h = harness()
        // サーバー時刻（Date）は 1_700_000_600。expiresAt（1_700_000_900）まで残り 300 秒。
        contract.serve(["/v1/native/session": { _ in
            .json(200, ["session": "aaa.bbb.ccc", "expiresAt": 1_700_000_900], headers: ["date": "Tue, 14 Nov 2023 22:23:20 GMT"])
        }])
        try await h.client.refresh(force: true)
        h.clock.advance(250)   // 残り 50 秒: まだ有効
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 1)
        h.clock.advance(30)    // 残り 20 秒（余裕 30 秒を切る）→ 取り直す
        try await h.client.refresh(force: true)
        XCTAssertEqual(count("/v1/native/session"), 2)
    }

    func testTransientAssertionFailureKeepsStoredKey() async throws {
        final class Flaky: AppAttestServing, @unchecked Sendable {
            var isSupported = true
            func generateKey() async throws -> String { "bmV3S2V5" }
            func attestKey(_ k: String, clientDataHash: Data) async throws -> Data { Data("a".utf8) }
            func generateAssertion(_ k: String, clientDataHash: Data) async throws -> Data {
                throw NSError(domain: "com.apple.devicecheck.error", code: 0)   // unknownSystemFailure
            }
        }
        let store = InMemoryKeyStore("b2xk")
        let p = AppAttestProvider(service: Flaky(), keyStore: store)
        do {
            _ = try await p.payload(forChallenge: String(repeating: "A", count: 48))
            XCTFail("投げられるはず")
        } catch FeedpulseError.attestationUnavailable {
        }
        XCTAssertEqual(store.load(), "b2xk")
    }

    func testUnknownFormAfterFailedRefetchReportsNetworkError() async throws {
        let h = contract.makeHarness(maxAttempts: 1)
        contract.serve()
        try await h.client.refresh()
        contract.serve(["/v1/config": { _ in .failure(.notConnectedToInternet) }])
        do {
            _ = try await h.engine.form(id: "11111111-2222-4333-8444-555555555555")
            XCTFail("投げられるはず")
        } catch FeedpulseError.unknownForm {
            XCTFail("通信失敗を unknownForm にしてはいけない")
        } catch {}
    }

    func testCorruptTTLCacheIsNotTreatedAsFresh() async throws {
        let store = MemoryConfigStore()
        let h0 = contract.makeHarness(store: store)
        contract.serve()
        try await h0.client.refresh()
        var cached = store.load()!
        for ttl in [-5, Double.nan] {
            cached.ttl = ttl
            let mem = MemoryConfigStore(); mem.save(cached)
            let h = contract.makeHarness(store: mem)
            _ = try await h.engine.loadConfig(force: false)   // trap しない
        }
    }

    func testFileCacheDiscardsInvalidTTL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileConfigCacheStore(directory: dir, baseURL: URL(string: "https://x.test")!, publicKey: "pk")
        let config = try JSONDecoder().decode(FeedpulseConfig.self, from: JSONSerialization.data(withJSONObject: Contract.fixture("config-ok").responseBody))
        store.save(CachedConfig(config: config, fetchedAt: Date(), ttl: 60))
        XCTAssertNotNil(store.load())
        store.save(CachedConfig(config: config, fetchedAt: Date(), ttl: -1))
        XCTAssertNil(store.load())
    }
}
