import Foundation
import Combine

/// Feedpulse のヘッドレスクライアント。SwiftUI からは `@ObservedObject` / `@StateObject` / `@EnvironmentObject` で使える。
///
/// ```swift
/// let client = Feedpulse.configure(publicKey: "pk_...")
/// try await client.refresh()
/// let form = client.forms[0]
/// let result = form.validate(["title": "ログインできない"])
/// let receipt = try await client.submit(FeedpulseSubmission(formId: form.id, values: result.cleaned))
/// ```
@MainActor
public final class FeedpulseClient: ObservableObject {
    /// 項目定義（キャッシュを含む）。`refresh()` で更新される。
    @Published public private(set) var forms: [FeedpulseForm] = []
    @Published public private(set) var widget: [String: FeedpulseJSONValue] = [:]
    @Published public private(set) var isRefreshing = false
    /// `forms` が通信に失敗したときの前回値か。
    @Published public private(set) var isStale = false
    /// 直近の `refresh()` が失敗した理由（成功すると nil）。
    @Published public private(set) var lastRefreshError: FeedpulseError?
    @Published public private(set) var isSubmitting = false
    /// `identify(_:)` でトークンを渡してあるか。
    @Published public private(set) var isIdentified = false

    private let engine: FeedpulseEngine
    private var identityToken: String?
    private var submittingCount = 0
    private var refreshingCount = 0
    private var publishedRevision: UInt = 0
    /// 直近のキャンセル時点で送っていた要求の数。
    private var cancelledSendCount: UInt = 0

    public convenience init(configuration: FeedpulseConfiguration) {
        self.init(engine: FeedpulseEngine(config: configuration))
    }

    init(engine: FeedpulseEngine) {
        self.engine = engine
        Task { [weak self] in await self?.loadCachedForms() }
    }

    private func loadCachedForms() async {
        // 読み込みを待つ間に取得結果が公開されていたら、そちらを残す。
        guard let cached = await engine.cachedConfig, publishedRevision == 0 else { return }
        forms = cached.forms
        widget = cached.widget
    }

    // MARK: 項目定義

    /// 項目定義を取得して `forms` を更新する。鮮度内のキャッシュがあれば通信しない（`force: true` で必ず通信）。
    /// 通信に失敗しても前回値があれば前回値を返し（`isStale == true`、`lastRefreshError` に理由）、前回値が無いときだけ投げる。
    @discardableResult
    public func refresh(force: Bool = false) async throws -> [FeedpulseForm] {
        refreshingCount += 1
        isRefreshing = true
        defer {
            refreshingCount -= 1
            isRefreshing = refreshingCount > 0
        }
        do {
            let result = try await engine.loadConfig(force: force)
            publish(result)
            return result.config.forms
        } catch let error as FeedpulseError {
            // 投げる失敗も順序を守って公開する。後から送った要求の結果があればそちらを優先する。
            let latest = await engine.latestConfigState()
            publish(config: latest.config, error: latest.error, revision: latest.revision, send: latest.send)
            // 呼び出し側のキャンセルは取得の成否ではないので、そのまま理由にする。
            if case .cancelled = error {
                lastRefreshError = error
                cancelledSendCount = latest.sendCount
            }
            throw error
        }
    }

    /// 取得結果を公開する。呼び出し元の再開が前後しても、公開済みより古い結果では巻き戻さない。
    func publish(_ result: FeedpulseEngine.ConfigResult) {
        publish(config: result.config, error: result.error, revision: result.revision, send: result.send)
    }

    private func publish(config: FeedpulseConfig?, error: FeedpulseError?, revision: UInt, send: UInt) {
        guard revision > publishedRevision else { return }
        publishedRevision = revision
        if let config {
            forms = config.forms
            widget = config.widget
            isStale = error != nil
        }
        // キャンセルより前に送った要求の完了では、キャンセル理由を消さない。
        if lastRefreshError != .cancelled || send > cancelledSendCount { lastRefreshError = error }
    }

    public func form(id: String) -> FeedpulseForm? { forms.first { $0.id == id } }
    public func form(slug: String) -> FeedpulseForm? { forms.first { $0.slug == slug } }

    // MARK: 身元確認

    /// 顧客のバックエンドが `sk_` で署名した身元確認トークン（JWT）を渡す。以降の送信の `context.identity` にそのまま載る。
    /// SDK は検証しない。トークンはメモリにだけ保持し、永続化しない。`nil` か空文字で解除する。
    /// 期限切れ（発行から 1 時間）で送信が `identity_invalid` になったら、新しいトークンを渡し直す。
    public func identify(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        identityToken = (trimmed?.isEmpty ?? true) ? nil : trimmed
        isIdentified = identityToken != nil
    }

    // MARK: 送信

    /// 送信する。検証 → セッション取得 → `POST /v1/submit`。
    ///
    /// - 項目定義に照らしてクライアント側で検証し、失敗なら通信せず `FeedpulseError.validation` を投げる。
    /// - ネットワークエラー・429・5xx は同じ冪等キーで自動再送する（429 は `Retry-After` を尊重）。
    /// - それでも失敗したら、**同じ `FeedpulseSubmission`（同じ冪等キー）で再度呼ぶ**と二重に保存されない。
    @discardableResult
    public func submit(_ submission: FeedpulseSubmission) async throws -> FeedpulseReceipt {
        guard FeedpulseSubmission.isValidIdempotencyKey(submission.idempotencyKey) else {
            throw FeedpulseError.invalidArgument("idempotencyKey must match ^[A-Za-z0-9_-]{16,64}$")
        }
        for (key, value) in submission.custom {
            if case .number(let n) = value, !n.isFinite { throw FeedpulseError.invalidArgument("custom[\(key)] is not finite") }
        }
        submittingCount += 1
        isSubmitting = true
        defer {
            submittingCount -= 1
            isSubmitting = submittingCount > 0
        }
        var form = try await engine.form(id: submission.formId)
        var validation = form.validate(submission.values)
        if !validation.isValid, !(await engine.hasFreshCachedConfig()) {
            let refreshed = try await engine.loadConfig(force: true)
            publish(refreshed)
            if let latest = refreshed.config.forms.first(where: { $0.id == submission.formId }) {
                form = latest
                validation = latest.validate(submission.values)
            }
        }
        guard validation.isValid else { throw FeedpulseError.validation(validation.errors) }
        return try await engine.submit(
            submission, fields: validation.cleaned, identity: identityToken, sendsTarget: form.definition.sendsTarget
        )
    }
}
