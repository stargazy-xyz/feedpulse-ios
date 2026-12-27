import Foundation

/// 通信とキャッシュの本体。UI 状態は持たない（`FeedpulseClient` が公開する）。
actor FeedpulseEngine {
    struct ConfigResult {
        var config: FeedpulseConfig
        /// 通信に失敗して前回値を返した。
        var isStale: Bool
        /// 前回値を返した理由。
        var error: FeedpulseError?
        /// 結果を作った順（大きいほど新しい）。キャッシュは新しい方へしか進まないので、公開の新旧もこれで比べる。
        var revision: UInt
    }

    private let config: FeedpulseConfiguration
    private let transport: Transport
    private let sessions: SessionManager
    private let store: ConfigCacheStore
    private let env: FeedpulseEnvironment
    private var cache: CachedConfig?
    /// config の要求を送るたびに増える番号（再送も数える）。応答の新旧はこの番号で比べる。
    /// 同時に送信中の要求がサーバーで処理される順は分からないので、送信順を新旧とみなす。
    private var configSendCount: UInt = 0
    /// キャッシュへ反映した応答の番号。これより前に送った要求の応答は反映しない。
    private var appliedConfigSend: UInt = 0
    private var configResultCount: UInt = 0

    init(config: FeedpulseConfiguration, env: FeedpulseEnvironment = .init(), store: ConfigCacheStore? = nil) {
        let urlSession: URLSession
        if let s = config.urlSession { urlSession = s } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = config.requestTimeout
            urlSession = URLSession(configuration: c)
        }
        let transport = Transport(session: urlSession, baseURL: config.baseURL, timeout: config.requestTimeout)
        self.config = config
        self.env = env
        self.transport = transport
        self.sessions = SessionManager(transport: transport, config: config, env: env)
        let store = store ?? FileConfigCacheStore(directory: config.cacheDirectory, baseURL: config.baseURL, publicKey: config.publicKey)
        self.store = store
        self.cache = store.load()
    }

    var cachedConfig: FeedpulseConfig? { cache?.config }

    private var retrier: Retrier {
        Retrier(maxAttempts: config.maxAttempts, maxRetryAfterWait: config.maxRetryAfterWait, env: env)
    }

    // MARK: config

    /// 項目定義を返す。鮮度内のキャッシュがあれば通信しない（`force` なら必ず通信する）。
    /// 通信に失敗したら前回値を返し、前回値も無いときだけ投げる。
    func loadConfig(force: Bool) async throws -> ConfigResult {
        if !force, let cache, Self.isFresh(cache, now: env.now()) {
            return makeResult(cache.config)
        }
        let appliedAtStart = appliedConfigSend
        var sent: UInt = 0
        do {
            let response = try await authorized(method: "GET", path: configPath) {
                configSendCount += 1
                sent = configSendCount
            }
            if sent < appliedConfigSend, let cache {
                return makeResult(cache.config)
            }
            guard let decoded = try? JSONDecoder().decode(FeedpulseConfig.self, from: response.body) else {
                throw FeedpulseError.invalidResponse(status: response.status)
            }
            let fresh = CachedConfig(config: decoded, fetchedAt: env.now(), ttl: CacheControl.maxAge(response.headers["cache-control"]))
            appliedConfigSend = sent
            cache = fresh
            store.save(fresh)
            return makeResult(decoded)
        } catch let error as FeedpulseError {
            if case .cancelled = error { throw error }
            guard let cache else { throw error }
            // この取得の間に、より後に送った要求の応答が反映されていれば、前回値ではなく最新値。
            if appliedConfigSend > max(sent, appliedAtStart) {
                return makeResult(cache.config)
            }
            return makeResult(cache.config, staleBecause: error)
        }
    }

    private func makeResult(_ config: FeedpulseConfig, staleBecause error: FeedpulseError? = nil) -> ConfigResult {
        configResultCount += 1
        return .init(config: config, isStale: error != nil, error: error, revision: configResultCount)
    }

    /// ttl が負・NaN のキャッシュ（壊れたファイル）は鮮度内として扱わない。
    private static func isFresh(_ cache: CachedConfig, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(cache.fetchedAt)
        return elapsed >= 0 && elapsed < cache.ttl
    }

    private var configPath: String {
        var c = URLComponents()
        c.path = "/v1/config"
        c.queryItems = [URLQueryItem(name: "pk", value: config.publicKey)]
        return c.string ?? "/v1/config"
    }

    /// 送信先の項目定義。キャッシュに無ければ 1 回だけ取得する。
    func form(id: String) async throws -> FeedpulseForm {
        if let f = cache?.config.forms.first(where: { $0.id == id }) { return f }
        // キャッシュが鮮度内でも、無いフォームは公開されたばかりかもしれないので 1 回だけ取り直す。
        let result = try await loadConfig(force: true)
        guard let f = result.config.forms.first(where: { $0.id == id }) else {
            // 通信に失敗して前回値に戻っただけなら、フォームが無いとは言えない。通信エラーを返して再試行できるようにする。
            if result.isStale, let error = result.error { throw error }
            throw FeedpulseError.unknownForm(id)
        }
        return f
    }

    /// 手元のキャッシュが `cache-control` の鮮度内か（無い・TTL 切れは偽）。
    func hasFreshCachedConfig() -> Bool {
        guard let cache else { return false }
        return Self.isFresh(cache, now: env.now())
    }

    // MARK: submit

    private struct SubmitBody: Encodable {
        struct Context: Encodable {
            var auto: Auto?
            var app: AppContext?
            var custom: [String: FeedpulseCustomValue]?
            var identity: String?
        }
        struct Auto: Encodable {
            var os: String?
            var locale: String?
            var timezone: String?
            var target: FeedpulseTarget?
        }
        var formId: String
        var idempotencyKey: String
        var fields: [String: FeedpulseValue]
        var context: Context?
    }

    private struct SubmitResponse: Decodable { var id: String }

    /// 検証済みの値を送る。再送（ネットワークエラー・429・5xx）は同じ冪等キーで行う。
    func submit(
        _ submission: FeedpulseSubmission, fields: [String: FeedpulseValue], identity: String?,
        sendsTarget: Bool
    ) async throws -> FeedpulseReceipt {
        var auto = SubmitBody.Auto()
        if config.sendsAutoContext {
            let a = env.autoContext()
            auto.os = a.os; auto.locale = a.locale; auto.timezone = a.timezone
        }
        if sendsTarget {
            auto.target = submission.target.map { TargetSanitizer.sanitize($0) }
        }
        let hasAuto = auto.os != nil || auto.target != nil
        let app = AppContext.resolve(config: config, bundle: env.bundleVersion())
        let context = SubmitBody.Context(
            auto: hasAuto ? auto : nil,
            app: app.isEmpty ? nil : app,
            custom: submission.custom.isEmpty ? nil : submission.custom,
            identity: identity
        )
        let hasContext = context.auto != nil || context.app != nil || context.custom != nil || context.identity != nil
        let body = try JSONEncoder().encode(SubmitBody(
            formId: submission.formId, idempotencyKey: submission.idempotencyKey,
            fields: fields, context: hasContext ? context : nil
        ))
        let response = try await authorized(method: "POST", path: "/v1/submit", body: body)
        guard let decoded = try? JSONDecoder().decode(SubmitResponse.self, from: response.body) else {
            throw FeedpulseError.invalidResponse(status: response.status)
        }
        return FeedpulseReceipt(id: decoded.id)
    }

    // MARK: 認証付きリクエスト

    /// Bearer を付けて送る。再送（ネットワークエラー・429・5xx）はこの 1 リクエストだけに掛ける
    /// （セッション取得は `SessionManager` が自分で再送するので、二重に掛けない）。
    /// `invalid_session` なら 1 回だけセッションを取り直して同じ内容を送り直す。
    /// `willSend` は送信（再送を含む）の直前に呼ぶ。
    private func authorized(
        method: String, path: String, body: Data? = nil, willSend: () -> Void = {}
    ) async throws -> HTTPResponse {
        var token = try await sessions.token()
        var refreshed = false
        while true {
            do {
                return try await retrier.run {
                    willSend()
                    let response = try await self.transport.send(
                        method: method, path: path,
                        headers: ["X-FeedPulse-Platform": "ios", "Authorization": "Bearer \(token)"],
                        body: body
                    )
                    if response.isSuccess { return response }
                    throw APIErrorDecoder.decode(response)
                }
            } catch FeedpulseError.api(let e) where e.code == .invalidSession && !refreshed {
                refreshed = true
                await sessions.invalidate(token)
                token = try await sessions.token()
            }
        }
    }
}
