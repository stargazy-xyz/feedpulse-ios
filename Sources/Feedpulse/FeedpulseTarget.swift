import Foundation

/// 画面上の「該当箇所」。`context.auto.target`（feedpulse-web #106）の形に一致する。
///
/// SDK はヘッドレス。この値を顧客のフォームが submit に載せる。
public struct FeedpulseTarget: Codable, Equatable, Sendable {
    public enum Platform: String, Codable, Sendable {
        case web
        case ios
        case android
        case flutter
        case reactNative = "react-native"
    }

    public struct Rect: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var w: Double
        public var h: Double

        public init(x: Double, y: Double, w: Double, h: Double) {
            self.x = x
            self.y = y
            self.w = w
            self.h = h
        }
    }

    /// 既定は `.ios`。React Native ブリッジは `.reactNative` に差し替える。
    public var platform: Platform
    /// 画面名（`UIViewController` の型名、または顧客が渡した名前）。WebView 上のタップは http / https の URL。
    public var screen: String?
    /// 明示 ID（優先）。`accessibilityIdentifier` または `.feedpulseId(...)`。
    public var id: String?
    /// 自動取得したビュー階層パス（補助）。
    public var path: String?
    /// ウィンドウ座標系の frame（pt）。
    public var rect: Rect?
    /// accessibility label の先頭 N 文字。
    public var label: String?

    public init(
        platform: Platform = .ios,
        screen: String? = nil,
        id: String? = nil,
        path: String? = nil,
        rect: Rect? = nil,
        label: String? = nil
    ) {
        self.platform = platform
        self.screen = screen
        self.id = id
        self.path = path
        self.rect = rect
        self.label = label
    }

    /// JSON オブジェクト（`[String: Any]`）。RN などブリッジ用。nil のキーは含めない。
    public var jsonObject: [String: Any] {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return ["platform": platform.rawValue] }
        return object
    }

    /// JSON 文字列。キー順は固定。
    public var jsonString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
            return "{\"platform\":\"\(platform.rawValue)\"}"
        }
        return text
    }
}

// MARK: - 上限と正規化（id / screen / path は ingest の `MAX_TARGET_*`（shared/context.ts）と同じ値。超過した id・path・画面名は ingest が target ごと捨てるので、SDK は path と画面名を切り、id は省く）

public enum FeedpulseTargetLimits {
    public static let id = 128
    public static let screen = 512
    /// URL 形（`http(s)://`・`/` 始まり）の画面名の上限。ingest がマスク後に `screen` の長さへ切るので SDK では切らず、超過時は省く。
    public static let urlScreen = 2048
    public static let path = 512
    public static let defaultLabel = 100
    public static let maxLabel = 200
    /// rect の各値の絶対値上限。超えるときは SDK が rect を省く。
    public static let rectAbs = 1_000_000.0
}

enum TargetSanitizer {
    /// 制御文字を除去し、前後空白を落とし、UTF-16 長で `limit` 以内に切る。空は nil。
    static func text(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            $0.properties.generalCategory != .control
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, limit > 0 else { return nil }
        return truncate(cleaned, limit: limit)
    }

    /// 明示 ID。整えた値が上限を超えるときは nil（切り詰めると別の要素の ID と衝突しうる）。
    static func id(_ raw: String?) -> String? {
        text(raw, limit: .max).flatMap { $0.utf16.count <= FeedpulseTargetLimits.id ? $0 : nil }
    }

    /// 先頭から `limit`（UTF-16）以内。文字（grapheme）の途中では切らない。
    static func truncate(_ text: String, limit: Int) -> String {
        var units = 0
        var out = ""
        for ch in text {
            let n = String(ch).utf16.count
            if units + n > limit { break }
            units += n
            out.append(ch)
        }
        return out
    }

    /// 末尾（最も深い要素）を残して切る。切ったときは `…>` を前置する。
    static func tail(_ text: String, limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        let prefix = "…>"
        var out: [Character] = []
        var units = prefix.utf16.count
        for ch in text.reversed() {
            let n = String(ch).utf16.count
            if units + n > limit { break }
            units += n
            out.append(ch)
        }
        return prefix + String(out.reversed())
    }

    static func rect(_ r: FeedpulseTarget.Rect?) -> FeedpulseTarget.Rect? {
        guard let r, [r.x, r.y, r.w, r.h].allSatisfy({ $0.isFinite && abs($0) <= FeedpulseTargetLimits.rectAbs }),
              r.w >= 0, r.h >= 0 else { return nil }
        return .init(x: r.x.rounded(), y: r.y.rounded(), w: r.w.rounded(), h: r.h.rounded())
    }

    private static func isURLShaped(_ value: String) -> Bool {
        value.range(of: "^(/|https?://)", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func withinURLLimit(_ value: String) -> String? {
        value.utf16.count <= FeedpulseTargetLimits.urlScreen ? value : nil
    }

    /// 画面名。ingest の `sanitizeTargetScreen` と同じ扱いにする。
    /// - URL 形（`http://`・`https://`・`/` 始まり）は、ingest がセグメント数の一致でマスクしてから切るので切らずに返し、
    ///   `FeedpulseTargetLimits.urlScreen` を超えるときは nil。
    /// - それ以外は `text` で整えて切る。http / https 以外のスキーム形（`Checkout:Step2` など）は
    ///   ingest が target ごと捨てるので nil（呼び出し側は別の画面名へフォールバックする）。
    static func screen(_ raw: String?) -> String? {
        guard let raw else { return nil }
        // ingest が URL 形を判定するときと同じく、C0 制御文字と DEL を除いて trim した値で見る。
        let ingest = String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if isURLShaped(ingest) { return withinURLLimit(ingest) }
        guard let full = text(raw, limit: .max) else { return nil }
        // C1 制御文字などを除くと URL 形になる値も、切らずに URL 形として扱う。
        if isURLShaped(full) { return withinURLLimit(full) }
        let cleaned = truncate(full, limit: FeedpulseTargetLimits.screen)
        guard let colon = cleaned.firstIndex(of: ":") else { return cleaned }
        let scheme = cleaned[..<colon]
        let isSchemeShaped = scheme.first.map { $0.isASCII && $0.isLetter } == true
            && scheme.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }
        if isSchemeShaped, !["http", "https"].contains(scheme.lowercased()) { return nil }
        return cleaned
    }

    /// 全フィールドを上限内に正規化する。
    static func sanitize(_ t: FeedpulseTarget, labelLimit: Int = FeedpulseTargetLimits.defaultLabel) -> FeedpulseTarget {
        var out = t
        out.screen = screen(t.screen)
        out.id = id(t.id)
        out.path = t.path.flatMap { raw in
            let cleaned = text(raw, limit: .max)
            return cleaned.map { tail($0, limit: FeedpulseTargetLimits.path) }
        }
        out.rect = rect(t.rect)
        out.label = text(t.label, limit: min(max(labelLimit, 0), FeedpulseTargetLimits.maxLabel))
        return out
    }
}
