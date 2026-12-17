import Foundation
import SweetCookieKit

// gemini.google.com/usage 页面上的 5 小时和每周额度，和 Gemini CLI 的额度是两套。
nonisolated enum GeminiAppUsageFetcher {
    enum FetchError: LocalizedError, Equatable {
        case missingSession
        case sessionExpired
        case verificationRequired
        case rateLimited
        case unavailable
        case noWindows
        case requestFailed(Int)
        case parseFailed

        var errorDescription: String? {
            switch self {
            case .missingSession:
                AppLocalization.text(
                    "未找到 Gemini 应用的登录会话，请在浏览器登录 gemini.google.com/usage，或填写 Cookie",
                    "No Gemini app session found. Sign in at gemini.google.com/usage or paste its Cookie header."
                )
            case .sessionExpired:
                AppLocalization.text(
                    "Gemini 应用登录已失效，请在 gemini.google.com/usage 重新登录",
                    "Gemini app session expired. Sign in again at gemini.google.com/usage."
                )
            case .verificationRequired:
                AppLocalization.text(
                    "Google 要求进行浏览器验证，请在已登录的浏览器中打开 gemini.google.com/usage，然后刷新",
                    "Google requires browser verification. Open gemini.google.com/usage in your signed-in browser, then refresh."
                )
            case .rateLimited:
                AppLocalization.text("Gemini 应用用量请求过于频繁", "Gemini app usage is rate limited")
            case .unavailable:
                AppLocalization.text("Gemini 应用用量暂时不可用", "Gemini app usage is temporarily unavailable")
            case .noWindows:
                AppLocalization.text(
                    "当前 Google 账号没有 Gemini 应用额度窗口",
                    "This Google account reports no Gemini app usage windows."
                )
            case let .requestFailed(status):
                AppLocalization.text("Gemini 应用请求失败（HTTP \(status)）", "Gemini app request failed (HTTP \(status))")
            case .parseFailed:
                AppLocalization.text("Gemini 应用用量格式已变化，无法解析", "Gemini app usage response changed")
            }
        }
    }

    private static let domain = "gemini.google.com"
    private static let cookieDomains = ["gemini.google.com", "google.com"]
    // 来自 Gemini 网页 UsagePageQuery 的公开查询签名。
    private static let querySignature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="

    static var usageURL: URL { usageURL(prefix: "") }

    static func usageURL(prefix: String) -> URL {
        let variables = #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]},"includeUsageLimits":true}"#
        var components = URLComponents(string: "https://\(domain)\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery")!
        components.percentEncodedQueryItems = [
            URLQueryItem(name: "query_signature", value: encode(querySignature)),
            URLQueryItem(name: "variables", value: encode(variables)),
        ]
        return components.url!
    }

    enum ParseOutcome {
        case usage(ProviderUsage)
        /// viewer 为空：这个会话没登录。
        case signedOut
        /// 当前账号槽无权限（gRPC 7/16），换下一个 /u/N 再试。
        case slotDenied
    }

    struct Reply {
        var status: Int
        var location: String
        var body: String
    }

    // 默认账号被拒和 Cookie 失效返回同样的 7/16，所以同一个会话要依次试 /u/1..3。
    static let accountPrefixes = ["", "/u/1", "/u/2", "/u/3"]

    static func fetch(manualCookie: String?, session: URLSession, now: Date = Date()) async throws -> ProviderUsage {
        let manual = manualCookie?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let headers = manual.isEmpty ? automaticCookieHeaders() : [manual]
        // 不跟随重定向，才能分辨登录页和验证页。
        let requestSession = URLSession(
            configuration: session.configuration,
            delegate: GeminiAppRedirectGuard(),
            delegateQueue: nil
        )
        defer { requestSession.finishTasksAndInvalidate() }
        return try await fetch(headers: headers, now: now) { url, header in
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(header, forHTTPHeaderField: "Cookie")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("https://\(domain)/usage", forHTTPHeaderField: "Referer")
            let (data, response) = try await requestSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw FetchError.parseFailed }
            return Reply(
                status: http.statusCode,
                location: http.value(forHTTPHeaderField: "Location") ?? "",
                body: String(decoding: data, as: UTF8.self)
            )
        }
    }

    static func fetch(
        headers: [String],
        now: Date,
        send: (URL, String) async throws -> Reply
    ) async throws -> ProviderUsage {
        var rejected = false
        for header in headers {
            slots: for prefix in accountPrefixes {
                let reply = try await send(usageURL(prefix: prefix), header)
                if reply.location.range(of: #"^https://(www\.)?google\.com/sorry([/?#]|$)"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    throw FetchError.verificationRequired
                }
                if reply.location.range(of: #"^https://accounts\.google\.com(/|$)"#, options: [.regularExpression, .caseInsensitive]) != nil
                    || reply.status == 401 || reply.status == 403
                    || reply.status == 200 && reply.body.drop(while: \.isWhitespace).hasPrefix("<") {
                    break slots
                }
                if reply.status == 429 { throw FetchError.rateLimited }
                if reply.status >= 500 { throw FetchError.unavailable }
                guard reply.status == 200 else { throw FetchError.requestFailed(reply.status) }
                switch try parseOutcome(reply.body, now: now) {
                case let .usage(usage): return usage
                case .signedOut: break slots
                case .slotDenied: continue slots
                }
            }
            rejected = true
        }
        throw rejected ? FetchError.sessionExpired : FetchError.missingSession
    }

    /// 返回 nil 表示会话未登录；槽位被拒不是可用结果，按格式变化处理。
    static func parse(_ body: String, now: Date = Date()) throws -> ProviderUsage? {
        switch try parseOutcome(body, now: now) {
        case let .usage(usage): return usage
        case .signedOut: return nil
        case .slotDenied: throw FetchError.parseFailed
        }
    }

    private static func viewer(of entry: [String: Any]) -> Any? {
        (entry["data"] as? [String: Any])?["viewer"]
    }

    private static func errors(of entry: [String: Any]) -> [[String: Any]] {
        (entry["errors"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    private static func isDenied(_ error: [String: Any]) -> Bool {
        let code = ((error["extensions"] as? [String: Any])?["status"] as? [String: Any])?["code"] as? Int
        return code == 7 || code == 16
    }

    /// 额度在条件容器 if_can_see_usage_limits 下，旧的 viewer.rpcs 作兜底。
    private static func locatedUsage(_ viewer: Any?) -> (value: Any, nested: Bool)? {
        guard let fields = viewer as? [String: Any] else { return nil }
        if let limits = fields["if_can_see_usage_limits"] as? [String: Any],
           let value = (limits["rpcs"] as? [String: Any])?["getUsageInfo"] {
            return (value, true)
        }
        if let value = (fields["rpcs"] as? [String: Any])?["getUsageInfo"] { return (value, false) }
        return nil
    }

    /// 被拒的账号可能返回显式 null 的容器，并在该路径下报 7/16。
    private static func deniedNullContainer(_ entry: [String: Any]) -> Bool {
        guard let fields = viewer(of: entry) as? [String: Any],
              fields.keys.contains("if_can_see_usage_limits"),
              fields["if_can_see_usage_limits"] is NSNull else { return false }
        let denied = errors(of: entry).filter {
            let path = $0["path"] as? [String] ?? []
            return path.count >= 2 && path[0] == "viewer" && path[1] == "if_can_see_usage_limits"
        }
        return !denied.isEmpty && denied.allSatisfy(isDenied)
    }

    static func parseOutcome(_ body: String, now: Date) throws -> ParseOutcome {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(")]}'") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let results = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any] else {
            throw FetchError.parseFailed
        }
        let viewerEntries = results.compactMap { $0 as? [String: Any] }
            .filter { ($0["data"] as? [String: Any])?.keys.contains("viewer") == true }
        // 延迟返回的数据块里才有额度，先找带额度字段的块，再找「被拒的空容器」，最后取第一块。
        guard let entry = viewerEntries.first(where: { locatedUsage(viewer(of: $0)) != nil })
            ?? viewerEntries.first(where: deniedNullContainer)
            ?? viewerEntries.first else { throw FetchError.parseFailed }
        if viewer(of: entry) is NSNull { return .signedOut }
        guard let located = locatedUsage(viewer(of: entry)) else {
            if deniedNullContainer(entry) { return .slotDenied }
            throw FetchError.parseFailed
        }
        let rawUsage = located.value
        if rawUsage is NSNull {
            // 只有 getUsageInfo 自己报 7/16 才算槽位被拒，其他情况仍是格式变化。
            let expected = located.nested
                ? ["viewer", "if_can_see_usage_limits", "rpcs", "getUsageInfo"] : ["viewer", "rpcs", "getUsageInfo"]
            let usageErrors = errors(of: entry).filter { ($0["path"] as? [String]) == expected }
            guard !usageErrors.isEmpty, usageErrors.allSatisfy(isDenied) else { throw FetchError.parseFailed }
            return .slotDenied
        }
        guard let usage = rawUsage as? [String: Any],
              let pools = usage["pools"] as? [Any] else { throw FetchError.parseFailed }

        func window(_ type: String, id: String, label: String, minutes: Int) -> UsageWindow? {
            guard let pool = pools.compactMap({ $0 as? [String: Any] }).first(where: { $0["poolType"] as? String == type }),
                  let percent = (pool["percentageUsed"] as? NSNumber)?.doubleValue,
                  percent.isFinite, percent >= 0 else { return nil }
            let rawReset = (pool["gxu"] as? [String: Any])?["windowRefreshesAt"] as? String
            return UsageWindow(
                id: id, label: label, usedFraction: min(1, percent),
                resetsAt: rawReset.flatMap(parseDate), detail: nil, windowMinutes: minutes
            )
        }
        let windows = [
            window("GXU_FIVE_HOURLY", id: "gemini-app-5h", label: "5-hour", minutes: 300),
            window("GXU_WEEKLY", id: "gemini-app-weekly", label: "Weekly", minutes: 10080),
        ].compactMap { $0 }
        guard !windows.isEmpty else { throw FetchError.noWindows }
        return .usage(ProviderUsage(
            id: ProviderID(rawValue: "gemini"), state: .ready, windows: windows,
            balance: nil, plan: usage["subscriptionTier"] as? String == "TIER1" ? "Pro" : nil,
            details: [], updatedAt: now, message: nil
        ))
    }

    private static func automaticCookieHeaders() -> [String] {
        let client = BrowserCookieClient()
        let query = BrowserCookieQuery(domains: cookieDomains)
        let target = URL(string: "https://\(domain)/")!
        var headers: [String] = []
        for browser in Browser.defaultImportOrder {
            guard let sources = try? BrowserCookieAccess.records(matching: query, in: browser, client: client) else { continue }
            for source in sources {
                let cookies = BrowserCookieClient.makeHTTPCookies(source.records, origin: query.origin)
                if let header = QwenCloudUsageFetcher.cookieHeader(cookies, targetURL: target), !headers.contains(header) {
                    headers.append(header)
                }
            }
        }
        return headers
    }

    private static func parseDate(_ value: String) -> Date? {
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T"#, options: .regularExpression) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    private static func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

private nonisolated final class GeminiAppRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
