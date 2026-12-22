import Foundation

nonisolated enum SakanaUsageError: LocalizedError, Equatable {
    case missingCookie
    case loginRequired
    case apiError(Int)
    case parseFailed(String)
    case missingCredentials
    case missingAPIKey
    case apiKeyRejected
    case rateLimited
    case usageUnavailable(Int)
    case usageFailed(Int)
    case usageParseFailed

    var errorDescription: String? {
        switch self {
        case .missingCookie:
            AppLocalization.text("缺少 Sakana Cookie 标头", "Missing Sakana cookie header")
        case .loginRequired:
            AppLocalization.text("需要登录 Sakana", "Sakana login is required")
        case let .apiError(status):
            AppLocalization.text("Sakana 账单请求失败（HTTP \(status)）", "Sakana billing failed (HTTP \(status))")
        case let .parseFailed(message):
            AppLocalization.text("无法解析 Sakana 账单页面：\(message)", "Failed to parse Sakana billing page: \(message)")
        case .missingCredentials:
            AppLocalization.text("缺少 Sakana Cookie 标头或 API Key", "Missing Sakana cookie header or API key")
        case .missingAPIKey:
            AppLocalization.text("缺少 Sakana API Key", "Missing Sakana API key")
        case .apiKeyRejected:
            AppLocalization.text("Sakana API Key 无效或已过期", "Sakana API key is invalid or expired")
        case .rateLimited:
            AppLocalization.text("Sakana 用量接口请求过于频繁", "Sakana usage API rate limit reached")
        case let .usageUnavailable(status):
            AppLocalization.text(
                "Sakana 用量接口暂不可用（HTTP \(status)）", "Sakana usage API is unavailable (HTTP \(status))")
        case let .usageFailed(status):
            AppLocalization.text("Sakana 用量请求失败（HTTP \(status)）", "Sakana usage API failed (HTTP \(status))")
        case .usageParseFailed:
            AppLocalization.text("无法解析 Sakana 用量数据", "Failed to parse Sakana usage data")
        }
    }
}

nonisolated enum SakanaUsageFetcher {
    struct QuotaWindow: Sendable, Equatable {
        let usedFraction: Double
        let resetsAt: Date?
    }

    struct PayAsYouGo: Sendable, Equatable {
        let creditBalance: Double
        let periodUsageTotal: Double?
        let periodLabel: String?
    }

    struct Snapshot: Sendable, Equatable {
        let planName: String?
        let priceLabel: String?
        let fiveHour: QuotaWindow?
        let weekly: QuotaWindow?
        let payAsYouGo: PayAsYouGo?
        let updatedAt: Date

        func providerUsage() -> ProviderUsage {
            var windows: [UsageWindow] = []
            if let fiveHour {
                windows.append(UsageWindow(
                    id: "sakana-five-hour",
                    label: "5-hour",
                    usedFraction: fiveHour.usedFraction,
                    resetsAt: fiveHour.resetsAt,
                    detail: nil
                ))
            }
            if let weekly {
                windows.append(UsageWindow(
                    id: "sakana-weekly",
                    label: "Weekly",
                    usedFraction: weekly.usedFraction,
                    resetsAt: weekly.resetsAt,
                    detail: nil
                ))
            }
            var details: [UsageDetail] = []
            if let payAsYouGo {
                details.append(UsageDetail(
                    id: "sakana-payg-balance",
                    label: "Balance",
                    value: SakanaUsageFetcher.currency(payAsYouGo.creditBalance)
                ))
                if let usage = payAsYouGo.periodUsageTotal {
                    let suffix = payAsYouGo.periodLabel.map { " · \($0)" } ?? ""
                    details.append(UsageDetail(
                        id: "sakana-payg-usage",
                        label: "Usage",
                        value: SakanaUsageFetcher.currency(usage) + suffix
                    ))
                }
            }
            let plan = [planName, priceLabel]
                .compactMap { value -> String? in
                    guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                        return nil
                    }
                    return value
                }
                .joined(separator: " ")
            return ProviderUsage(
                id: ProviderID(rawValue: "sakana"),
                state: .ready,
                windows: windows,
                plan: plan.isEmpty ? nil : plan,
                details: details,
                updatedAt: updatedAt,
                message: nil
            )
        }
    }

    private static let billingURL = URL(string: "https://console.sakana.ai/billing")!
    private static let payAsYouGoURL = URL(string: "https://console.sakana.ai/billing?tab=payAsYouGo")!

    private static let usageURL = URL(string: "https://api.sakana.ai/v1/usage")!

    static func fetch(
        source: ProviderSource = .automatic,
        cookie rawCookie: String?,
        apiKey rawAPIKey: String? = nil,
        session: URLSession,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date(),
        includeOptionalUsage: Bool = true
    ) async throws -> ProviderUsage {
        // 旧版只有网页一种读法：存过 Cookie 的自动模式继续走网页，Cookie 坏了也不改用 API Key。
        let hasSavedCookie = rawCookie?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || normalizedCookie(environment["SAKANA_COOKIE"]) != nil
        if source == .token || source == .automatic && !hasSavedCookie {
            guard let apiKey = normalizedAPIKey(rawAPIKey)
                ?? normalizedAPIKey(environment["CODEXBAR_SAKANA_API_KEY"])
            else {
                throw source == .token ? SakanaUsageError.missingAPIKey : SakanaUsageError.missingCredentials
            }
            return try await fetchUsageAPI(
                apiKey: apiKey, session: session, now: now, includeOptionalUsage: includeOptionalUsage)
        }
        guard let cookie = normalizedCookie(rawCookie) ?? normalizedCookie(environment["SAKANA_COOKIE"]) else {
            throw SakanaUsageError.missingCookie
        }
        let requestSession = guardedSession(copying: session)
        defer { requestSession.finishTasksAndInvalidate() }
        let result = SakanaOptionalResult()
        let startedAt = Date()
        let optionalTask: Task<Void, Never>? = includeOptionalUsage ? Task {
            let value = await fetchPayAsYouGo(cookie: cookie, session: requestSession)
            result.complete(value)
        } : nil
        do {
            let primary = try await fetchBilling(cookie: cookie, session: requestSession, now: now)
            if let optionalTask {
                let remaining = max(0, 0.2 - Date().timeIntervalSince(startedAt))
                if !result.isCompleted, remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                optionalTask.cancel()
            }
            return Snapshot(
                planName: primary.planName,
                priceLabel: primary.priceLabel,
                fiveHour: primary.fiveHour,
                weekly: primary.weekly,
                payAsYouGo: result.value,
                updatedAt: now
            ).providerUsage()
        } catch {
            optionalTask?.cancel()
            throw error
        }
    }

    static func normalizedAPIKey(_ raw: String?) -> String? {
        let quotes = CharacterSet(charactersIn: "\"'")
        var value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: quotes)
        if value.lowercased().hasPrefix("bearer ") { value = String(value.dropFirst(7)) }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func fetchUsageAPI(
        apiKey: String,
        session: URLSession,
        now: Date,
        includeOptionalUsage: Bool
    ) async throws -> ProviderUsage {
        var request = URLRequest(url: usageURL)
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // 不跟随跳转，免得 Key 被带到别处。
        let requestSession = guardedSession(copying: session)
        defer { requestSession.finishTasksAndInvalidate() }
        let (data, response) = try await FetchDiagnostics.data(for: request, session: requestSession)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: break
        case 401, 403: throw SakanaUsageError.apiKeyRejected
        case 429: throw SakanaUsageError.rateLimited
        case 500...: throw SakanaUsageError.usageUnavailable(status)
        default: throw SakanaUsageError.usageFailed(status)
        }
        return try parseUsageResponse(data, now: now, includeOptionalUsage: includeOptionalUsage)
    }

    static func parseUsageResponse(
        _ data: Data,
        now: Date = Date(),
        includeOptionalUsage: Bool = true
    ) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SakanaUsageError.usageParseFailed
        }
        let mode = root["billing_mode"] as? String
        let plan: String? = switch mode {
        case "subscription": "Subscription"
        case "subscription_then_payasyougo": "Subscription, then pay-as-you-go"
        case "payasyougo": "Pay-as-you-go"
        case "postpaid_invoice": "Postpaid invoice"
        default: nil
        }
        let subscribed = mode == "subscription" || mode == "subscription_then_payasyougo"
        var balance: Double?
        if includeOptionalUsage, let value = root["pay_as_you_go"], !(value is NSNull) {
            guard let object = value as? [String: Any],
                  let microUSD = number(object["available_amount_micro_usd"]),
                  microUSD >= 0, microUSD <= 9_007_199_254_740_991, microUSD == microUSD.rounded()
            else { throw SakanaUsageError.usageParseFailed }
            balance = microUSD / 1_000_000
        }
        // 什么都认不出时按读取失败处理，保留上次的缓存。
        guard plan != nil || balance != nil else { throw SakanaUsageError.usageParseFailed }
        let snapshot = Snapshot(
            planName: plan,
            priceLabel: nil,
            fiveHour: subscribed ? try apiWindow(root["window_usage"]) : nil,
            weekly: subscribed ? try apiWindow(root["weekly_usage"]) : nil,
            payAsYouGo: balance.map { PayAsYouGo(creditBalance: $0, periodUsageTotal: nil, periodLabel: nil) },
            updatedAt: now
        )
        return snapshot.providerUsage()
    }

    private static func apiWindow(_ value: Any?) throws -> QuotaWindow? {
        guard let value, !(value is NSNull) else { return nil }
        guard let object = value as? [String: Any],
              let percent = number(object["usage_percent"]), percent >= 0
        else { throw SakanaUsageError.usageParseFailed }
        var resetsAt: Date?
        if let raw = object["reset_at"], !(raw is NSNull), raw as? String != "" {
            let formatter = ISO8601DateFormatter()
            let text = raw as? String ?? ""
            resetsAt = formatter.date(from: text)
            if resetsAt == nil {
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                resetsAt = formatter.date(from: text)
            }
            guard resetsAt != nil else { throw SakanaUsageError.usageParseFailed }
        }
        return QuotaWindow(usedFraction: min(percent / 100, 1), resetsAt: resetsAt)
    }

    private static func number(_ value: Any?) -> Double? {
        // JSON 布尔值也是 NSNumber，要单独挡掉。
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite
        else { return nil }
        return value.doubleValue
    }

    private static func fetchBilling(cookie: String, session: URLSession, now: Date) async throws -> Snapshot {
        let (data, http) = try await response(url: billingURL, cookie: cookie, session: session)
        if http.statusCode == 401 || http.statusCode == 403 || (300..<400).contains(http.statusCode) {
            throw SakanaUsageError.loginRequired
        }
        guard sameBillingOrigin(http.url) else { throw SakanaUsageError.loginRequired }
        guard http.statusCode == 200 else { throw SakanaUsageError.apiError(http.statusCode) }
        guard let html = String(data: data, encoding: .utf8), !html.isEmpty else {
            throw SakanaUsageError.parseFailed("Billing page response was empty.")
        }
        return try parseBillingHTML(html, now: now)
    }

    private static func fetchPayAsYouGo(cookie: String, session: URLSession) async -> PayAsYouGo? {
        do {
            let (data, http) = try await response(url: payAsYouGoURL, cookie: cookie, session: session)
            guard http.statusCode == 200, sameBillingOrigin(http.url),
                  let html = String(data: data, encoding: .utf8), !html.isEmpty
            else { return nil }
            return parsePayAsYouGoHTML(html)
        } catch {
            return nil
        }
    }

    private static func response(url: URL, cookie: String, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await FetchDiagnostics.data(for: request, session: session)
        guard let http = response as? HTTPURLResponse else { throw SakanaUsageError.apiError(0) }
        return (data, http)
    }

    static func parseBillingHTML(_ html: String, now: Date = Date()) throws -> Snapshot {
        let fiveHour = try parseWindow(label: "5-hour", html: html)
        let weekly = try parseWindow(label: "Weekly", html: html)
        guard fiveHour != nil || weekly != nil else {
            throw SakanaUsageError.parseFailed("Usage limit windows were not found.")
        }
        return Snapshot(
            planName: capture(
                #"<div[^>]*data-slot="card-title"[^>]*>[\s\S]*?<span>\s*([^<]+?)\s*</span>"#,
                in: html
            ),
            priceLabel: capture(
                #"<div[^>]*data-slot="card-title"[^>]*>[\s\S]*?<span>[^<]+</span>\s*<span[^>]*>\s*([^<]+?)\s*</span>"#,
                in: html
            ),
            fiveHour: fiveHour,
            weekly: weekly,
            payAsYouGo: nil,
            updatedAt: now
        )
    }

    static func parsePayAsYouGoHTML(_ html: String) -> PayAsYouGo? {
        guard let balance = capture(
            #"<h2[^>]*>\s*Credit balance\s*</h2>[\s\S]{0,900}?<p[^>]*tabular-nums[^"]*"[^>]*>\$?([0-9][0-9,]*(?:\.[0-9]+)?)</p>"#,
            in: html
        ).flatMap(amount) else { return nil }
        let usage = capture(
            #"<h2[^>]*>\s*Usage\s*</h2>\s*<span[^>]*>\s*Total(?:<!--\s*-->)?:\s*(?:<!--\s*-->)?\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s*</span>"#,
            in: html
        ).flatMap(amount)
        let period = capture(#"aria-label="Usage date range"[^>]*>([\s\S]*?)</button>"#, in: html)
            .map(stripHTMLComments)
        return PayAsYouGo(creditBalance: balance, periodUsageTotal: usage, periodLabel: period)
    }

    static func normalizedCookie(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast())
        }
        if value.lowercased().hasPrefix("curl ") {
            let patterns = [#"(?i)-H\s*'Cookie:\s*([^']+)'"#, #"(?i)-H\s*"Cookie:\s*([^"]+)""#]
            guard let extracted = patterns.lazy.compactMap({ capture($0, in: value) }).first else { return nil }
            value = extracted
        } else if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst(value.firstIndex(of: ":").map { value.distance(from: value.startIndex, to: $0) + 1 } ?? 0))
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.rangeOfCharacter(from: .newlines) == nil,
              value.split(separator: ";").allSatisfy({ $0.contains("=") })
        else { return nil }
        return value
    }

    private static func parseWindow(label: String, html: String) throws -> QuotaWindow? {
        let escaped = NSRegularExpression.escapedPattern(for: label)
        let labelPattern = "<p[^>]*>\\s*\(escaped)\\s*</p>"
        guard let labelMatch = firstMatch(labelPattern, in: html),
              let start = Range(labelMatch.range, in: html)?.upperBound
        else { return nil }
        let offset = NSMaxRange(labelMatch.range)
        let boundary = #"<p[^>]*>\s*(?:5-hour|Weekly)\s*</p>|<div[^>]*data-slot=(?:"card"|'card'|"card-title"|'card-title')[^>]*>"#
        let nsRange = NSRange(location: offset, length: max(0, (html as NSString).length - offset))
        let end = (try? NSRegularExpression(pattern: boundary, options: [.caseInsensitive]))?
            .firstMatch(in: html, range: nsRange)
            .flatMap { Range($0.range, in: html)?.lowerBound } ?? html.endIndex
        let body = String(html[start..<end])
        guard let percentText = capture(#"<p[^>]*>\s*([0-9]+(?:\.[0-9]+)?)% used\s*</p>"#, in: body),
              let percent = Double(percentText), percent.isFinite, (0...100).contains(percent)
        else { throw SakanaUsageError.parseFailed("Invalid \(label) usage percentage.") }
        let reset = capture(#"<p[^>]*>\s*Resets on ([^<]+?)\s*</p>"#, in: body).flatMap(parseResetDate)
        return QuotaWindow(usedFraction: percent / 100, resetsAt: reset)
    }

    private static func parseResetDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "MMMM d, yyyy 'at' h:mm a"
        return formatter.date(from: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func amount(_ text: String) -> Double? {
        guard let value = Double(text.replacingOccurrences(of: ",", with: "")), value.isFinite else { return nil }
        return value
    }

    private static func stripHTMLComments(_ text: String) -> String {
        text.replacingOccurrences(of: #"<!--.*?-->"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func capture(_ pattern: String, in value: String) -> String? {
        guard let match = firstMatch(pattern, in: value), match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: value)
        else { return nil }
        let result = value[range].trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func firstMatch(_ pattern: String, in value: String) -> NSTextCheckingResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
    }

    private static func sameBillingOrigin(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == "https" && url?.host?.lowercased() == billingURL.host?.lowercased()
    }

    private static func currency(_ value: Double) -> String { String(format: "$%.2f", value) }

    private static func guardedSession(copying session: URLSession) -> URLSession {
        URLSession(configuration: session.configuration, delegate: SakanaRedirectGuard(), delegateQueue: nil)
    }
}

private nonisolated final class SakanaOptionalResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: SakanaUsageFetcher.PayAsYouGo?
    private var completed = false

    var value: SakanaUsageFetcher.PayAsYouGo? { lock.withLock { storedValue } }
    var isCompleted: Bool { lock.withLock { completed } }

    func complete(_ value: SakanaUsageFetcher.PayAsYouGo?) {
        lock.withLock {
            storedValue = value
            completed = true
        }
    }
}

private nonisolated final class SakanaRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
