import Foundation

nonisolated enum HiggsfieldUsageError: LocalizedError, Equatable {
    case missingSession
    case tokenExpired
    case invalidWorkspace
    case authenticationExpired
    case permissionDenied
    case rateLimited
    case providerUnavailable(Int)
    case apiFailure(Int)
    case parseFailure

    var errorDescription: String? {
        switch self {
        case .missingSession:
            AppLocalization.text(
                "未找到 Higgsfield 登录，请运行 higgsfield auth login，并用 higgsfield workspace set <id> 选择工作区",
                "No Higgsfield session found. Run higgsfield auth login and select a workspace with higgsfield workspace set <id>."
            )
        case .tokenExpired:
            AppLocalization.text(
                "Higgsfield 登录已过期，请运行 higgsfield auth login",
                "The Higgsfield session has expired. Run higgsfield auth login."
            )
        case .invalidWorkspace:
            AppLocalization.text(
                "Higgsfield 工作区 ID 无效，请用 higgsfield workspace set <id> 重新选择",
                "The Higgsfield workspace ID is invalid. Select one with higgsfield workspace set <id>."
            )
        case .authenticationExpired:
            AppLocalization.text(
                "Higgsfield 登录无效，请运行 higgsfield auth login",
                "The Higgsfield session was rejected. Run higgsfield auth login."
            )
        case .permissionDenied:
            AppLocalization.text(
                "Higgsfield 账号没有读取该工作区余额的权限，请运行 higgsfield auth login 或换一个工作区",
                "This Higgsfield account cannot read the workspace balance. Run higgsfield auth login or pick another workspace."
            )
        case .rateLimited:
            AppLocalization.text("Higgsfield 请求频率受限，请稍后再试", "Higgsfield is rate limiting requests. Try again later.")
        case let .providerUnavailable(status):
            AppLocalization.text("Higgsfield 服务暂时不可用（HTTP \(status)）", "Higgsfield is unavailable (HTTP \(status))")
        case let .apiFailure(status):
            AppLocalization.text("Higgsfield 请求失败（HTTP \(status)）", "Higgsfield request failed (HTTP \(status))")
        case .parseFailure:
            AppLocalization.text("Higgsfield 返回了无法识别的内容", "Higgsfield returned an unrecognized response")
        }
    }
}

/// 只读 Higgsfield 命令行当前的令牌和所选工作区，不刷新令牌，续期由命令行负责。
nonisolated struct HiggsfieldSession: Equatable {
    let token: String
    let workspaceID: String

    private struct Credentials: Decodable {
        let accessToken: String
        let tokenType: String
        let expiresAt: TimeInterval
    }

    private struct Config: Decodable {
        let workspaceId: String
    }

    static func read(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date()
    ) throws -> Self {
        let directory = home.appendingPathComponent(".config/higgsfield")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        // 环境变量优先于 config.json；两处都没有就按未登录处理。
        let rawWorkspace: String
        if let override = cleaned(environment["HIGGSFIELD_WORKSPACE_ID"]) {
            rawWorkspace = override
        } else if let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
                  let config = try? decoder.decode(Config.self, from: data) {
            rawWorkspace = config.workspaceId
        } else {
            throw HiggsfieldUsageError.missingSession
        }
        guard let workspace = UUID(uuidString: rawWorkspace.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw HiggsfieldUsageError.invalidWorkspace
        }

        guard let data = try? Data(contentsOf: directory.appendingPathComponent("credentials.json")),
              let credentials = try? decoder.decode(Credentials.self, from: data),
              credentials.tokenType.lowercased() == "bearer",
              let token = cleaned(credentials.accessToken), !token.contains(where: \.isWhitespace)
        else { throw HiggsfieldUsageError.missingSession }
        guard credentials.expiresAt > now.timeIntervalSince1970 else { throw HiggsfieldUsageError.tokenExpired }
        return Self(token: token, workspaceID: workspace.uuidString.lowercased())
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

nonisolated enum HiggsfieldUsageFetcher {
    static let balanceURL = URL(string: "https://fnf-api-gw.higgsfield.ai/fnf/developer/v2alpha/account/balance")!

    static func fetch(
        session: URLSession,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date()
    ) async throws -> ProviderUsage {
        let credentials = try HiggsfieldSession.read(environment: environment, home: home, now: now)
        var request = URLRequest(url: balanceURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.workspaceID, forHTTPHeaderField: "hf-workspace-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HiggsfieldUsageError.parseFailure }
        switch http.statusCode {
        case 200: break
        case 401: throw HiggsfieldUsageError.authenticationExpired
        case 403: throw HiggsfieldUsageError.permissionDenied
        case 429: throw HiggsfieldUsageError.rateLimited
        case 500...: throw HiggsfieldUsageError.providerUnavailable(http.statusCode)
        default: throw HiggsfieldUsageError.apiFailure(http.statusCode)
        }
        return try parse(data, now: now)
    }

    // 只显示接口给的 credits 和套餐名，不推断额度上限或续期日期。
    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = root["credits"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0
        else { throw HiggsfieldUsageError.parseFailure }
        let text = number.doubleValue.formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(0...6)))
        let plan = (root["subscription_plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProviderUsage(
            id: ProviderID(rawValue: "higgsfield"),
            state: .ready,
            windows: [],
            balance: AppLocalization.text("\(text) Credits", "\(text) credits"),
            plan: plan?.isEmpty == false ? plan : nil,
            details: [UsageDetail(id: "higgsfield-balance", label: AppLocalization.text("积分余额", "Balance"), value: text)],
            updatedAt: now,
            message: nil
        )
    }
}
