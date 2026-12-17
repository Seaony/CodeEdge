import Foundation

nonisolated enum MeshyUsageError: LocalizedError, Equatable {
    case missingCredentials
    case authenticationExpired
    case permissionDenied
    case rateLimited
    case providerUnavailable(Int)
    case apiFailure(Int)
    case parseFailure

    var errorDescription: String? {
        switch self {
        case .missingCredentials:
            AppLocalization.text("缺少 Meshy API Key，请在设置中填写或设置 MESHY_API_KEY", "Missing Meshy API key. Add one in Settings or set MESHY_API_KEY")
        case .authenticationExpired:
            AppLocalization.text("Meshy API Key 无效，请在设置中检查", "Check your Meshy API key in Settings.")
        case .permissionDenied:
            AppLocalization.text("Meshy API Key 没有读取余额的权限，请在设置中检查", "The Meshy API key cannot read the balance. Check it in Settings.")
        case .rateLimited:
            AppLocalization.text("Meshy 请求频率受限，请稍后再试", "Meshy is rate limiting requests. Try again later.")
        case let .providerUnavailable(status):
            AppLocalization.text("Meshy 服务暂时不可用（HTTP \(status)）", "Meshy is unavailable (HTTP \(status))")
        case let .apiFailure(status):
            AppLocalization.text("Meshy 请求失败（HTTP \(status)）", "Meshy request failed (HTTP \(status))")
        case .parseFailure:
            AppLocalization.text("Meshy 返回了无法识别的内容", "Meshy returned an unrecognized response")
        }
    }
}

nonisolated enum MeshyUsageFetcher {
    static let balanceURL = URL(string: "https://api.meshy.ai/openapi/v2/balance")!

    static func fetch(
        apiKey configuredAPIKey: String?,
        session: URLSession,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) async throws -> ProviderUsage {
        guard let apiKey = cleaned(configuredAPIKey) ?? cleaned(environment["MESHY_API_KEY"]) else {
            throw MeshyUsageError.missingCredentials
        }
        var request = URLRequest(url: balanceURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        request.setValue("CodeEdge/\(version)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MeshyUsageError.parseFailure }
        switch http.statusCode {
        case 200: break
        case 401: throw MeshyUsageError.authenticationExpired
        case 403: throw MeshyUsageError.permissionDenied
        case 429: throw MeshyUsageError.rateLimited
        case 500...: throw MeshyUsageError.providerUnavailable(http.statusCode)
        default: throw MeshyUsageError.apiFailure(http.statusCode)
        }
        return try parse(data, now: now)
    }

    // 只读总余额，不使用积分明细，也不折算成金额。
    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = root["balance"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue == number.doubleValue.rounded(),
              number.doubleValue <= 9_007_199_254_740_991
        else { throw MeshyUsageError.parseFailure }
        let text = number.int64Value.formatted(.number.locale(Locale(identifier: "en_US")))
        return ProviderUsage(
            id: ProviderID(rawValue: "meshy"),
            state: .ready,
            windows: [],
            balance: AppLocalization.text("\(text) Credits", "\(text) credits"),
            details: [UsageDetail(id: "meshy-balance", label: AppLocalization.text("积分余额", "Balance"), value: text)],
            updatedAt: now,
            message: nil
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}
