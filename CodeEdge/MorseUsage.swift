import Foundation

nonisolated enum MorseUsageError: LocalizedError, Equatable {
    case missingCredentials
    case authenticationExpired
    case permissionDenied
    case rateLimited
    case providerUnavailable(Int)
    case apiFailure(Int)
    case unexpectedRedirect
    case parseFailure

    var errorDescription: String? {
        switch self {
        case .missingCredentials:
            AppLocalization.text("缺少 Morse API Key，请在设置中填写或设置 MORSE_API_KEY", "Missing Morse API key. Add one in Settings or set MORSE_API_KEY")
        case .authenticationExpired:
            AppLocalization.text("Morse API Key 无效，请在设置中检查", "Check your Morse API key in Settings.")
        case .permissionDenied:
            AppLocalization.text("Morse API Key 没有读取额度的权限，请在设置中检查", "The Morse API key cannot read its limits. Check it in Settings.")
        case .rateLimited:
            AppLocalization.text("Morse 请求频率受限，请稍后再试", "Morse is rate limiting requests. Try again later.")
        case let .providerUnavailable(status):
            AppLocalization.text("Morse 服务暂时不可用（HTTP \(status)）", "Morse is unavailable (HTTP \(status))")
        case let .apiFailure(status):
            AppLocalization.text("Morse 请求失败（HTTP \(status)）", "Morse request failed (HTTP \(status))")
        case .unexpectedRedirect:
            AppLocalization.text("Morse 请求被重定向到其他域名，已拒绝", "Morse request was redirected to another host and was rejected")
        case .parseFailure:
            AppLocalization.text("Morse 返回了无法识别的内容", "Morse returned an unrecognized response")
        }
    }
}

nonisolated enum MorseUsageFetcher {
    static let keyURL = URL(string: "https://inference.trymorse.ai/v1/key")!

    static func fetch(
        apiKey configuredAPIKey: String?,
        session: URLSession,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) async throws -> ProviderUsage {
        guard let apiKey = cleaned(configuredAPIKey) ?? cleaned(environment["MORSE_API_KEY"]) else {
            throw MorseUsageError.missingCredentials
        }
        var request = URLRequest(url: keyURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MorseUsageError.parseFailure }
        // 密钥只能发往固定域名，被重定向到别处时直接拒绝。
        guard http.url?.host?.lowercased() == keyURL.host else { throw MorseUsageError.unexpectedRedirect }
        switch http.statusCode {
        case 200: break
        case 401: throw MorseUsageError.authenticationExpired
        case 403: throw MorseUsageError.permissionDenied
        case 429: throw MorseUsageError.rateLimited
        case 500...: throw MorseUsageError.providerUnavailable(http.statusCode)
        default: throw MorseUsageError.apiFailure(http.statusCode)
        }
        return try parse(data, now: now)
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderUsage {
        guard let key = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MorseUsageError.parseFailure
        }
        // 金额字段是整数微美元；无限额 key 读账户余额（允许负值即欠费），有限额 key 只读自己的剩余额度。
        let account = key["account"] as? [String: Any]
        var balance: Double?
        if let raw = account?["balance_micros"], !(raw is NSNull) {
            balance = try dollars(raw, allowsDebt: true)
        }

        var limit: (limit: Double, spent: Double, remaining: Double, resetsAt: Date?)?
        if let raw = key["spend_limit"], !(raw is NSNull) {
            guard let spendLimit = raw as? [String: Any] else { throw MorseUsageError.parseFailure }
            let limitValue = try dollars(spendLimit["limit_micros"])
            let spent = try dollars(spendLimit["spent_micros"])
            let remaining = try dollars((key["spend_remaining"] as? [String: Any])?["micros"])
            var resetsAt: Date?
            if spendLimit["reset"] as? String != "never", let text = spendLimit["resets_at"] as? String {
                resetsAt = parseDate(text)
            }
            limit = (limitValue, spent, remaining, resetsAt)
        }
        guard balance != nil || limit != nil else { throw MorseUsageError.parseFailure }

        var windows: [UsageWindow] = []
        var details: [UsageDetail] = []
        if let balance {
            details.append(UsageDetail(id: "morse-balance", label: AppLocalization.text("余额", "Balance"), value: usd(balance)))
        }
        if let limit {
            if limit.limit > 0 {
                windows.append(UsageWindow(
                    id: "morse-limit",
                    label: AppLocalization.text("额度上限", "Limit"),
                    usedFraction: min(max(limit.spent / limit.limit, 0), 1),
                    resetsAt: limit.resetsAt,
                    detail: "\(usd(limit.spent)) / \(usd(limit.limit))"
                ))
            }
            details.append(UsageDetail(id: "morse-remaining", label: AppLocalization.text("剩余额度", "Remaining"), value: usd(limit.remaining)))
            details.append(UsageDetail(id: "morse-limit-value", label: AppLocalization.text("额度上限", "Limit"), value: usd(limit.limit)))
        }
        return ProviderUsage(
            id: ProviderID(rawValue: "morse"),
            state: .ready,
            windows: windows,
            balance: balance.map(usd),
            details: details,
            updatedAt: now,
            message: nil
        )
    }

    private static func dollars(_ value: Any?, allowsDebt: Bool = false) throws -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MorseUsageError.parseFailure
        }
        let micros = number.doubleValue
        guard micros.isFinite, micros == micros.rounded(), abs(micros) <= 9_007_199_254_740_991,
              allowsDebt || micros >= 0
        else { throw MorseUsageError.parseFailure }
        return micros / 1_000_000
    }

    private static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func usd(_ value: Double) -> String {
        value < 0 ? String(format: "-$%.2f", -value) : String(format: "$%.2f", value)
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
