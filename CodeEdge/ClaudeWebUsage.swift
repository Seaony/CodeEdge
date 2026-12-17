import Foundation
import SweetCookieKit

enum ClaudeWebUsageFetcher {
    typealias CacheUpdate = @Sendable (String?) async -> Void

    static let browserDomains = ["claude.ai"]

    static func fetch(
        cookie: String,
        organizationID: String,
        descriptor: ProviderDescriptor,
        session: URLSession
    ) async throws -> ProviderUsage {
        try await fetch(
            manualCookie: cookie,
            cachedCookie: nil,
            allowBrowserImport: false,
            organizationID: organizationID,
            descriptor: descriptor,
            session: session
        )
    }

    static func fetch(
        manualCookie: String?,
        cachedCookie: String?,
        allowBrowserImport: Bool,
        organizationID: String,
        descriptor: ProviderDescriptor,
        session: URLSession,
        cacheUpdate: @escaping CacheUpdate = { _ in }
    ) async throws -> ProviderUsage {
        var candidates: [(sessionKey: String, cached: Bool)] = []
        let manualKey = manualCookie.map(normalizedSessionKey) ?? ""
        if !manualKey.isEmpty {
            candidates.append((manualKey, false))
        }
        let cachedKey = cachedCookie.map(normalizedSessionKey) ?? ""
        if !cachedKey.isEmpty, !candidates.contains(where: { $0.sessionKey == cachedKey }) {
            candidates.append((cachedKey, true))
        }
        if manualKey.isEmpty, allowBrowserImport {
            for imported in automaticSessionKeys() where !candidates.contains(where: { $0.sessionKey == imported }) {
                candidates.append((imported, false))
            }
        }
        guard !candidates.isEmpty else { throw UsageCollectionError.missingCredential }

        var lastError: Error = UsageCollectionError.missingCredential
        for candidate in candidates {
            do {
                let usage = try await fetchWithSessionKey(
                    candidate.sessionKey,
                    organizationID: organizationID,
                    descriptor: descriptor,
                    session: session
                )
                if manualKey.isEmpty { await cacheUpdate(candidate.sessionKey) }
                return usage
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if candidate.cached,
                   case UsageCollectionError.requestFailed(let status) = error,
                   status == 401 || status == 403 {
                    await cacheUpdate(nil)
                }
            }
        }
        throw lastError
    }

    static func automaticSessionKeys() -> [String] {
        let query = BrowserCookieQuery(domains: browserDomains)
        let client = BrowserCookieClient()
        let preferred = [Browser.safari, Browser.chrome, Browser.firefox]
        let order = preferred + Browser.defaultImportOrder.filter { !preferred.contains($0) }
        var keys: [String] = []
        for browser in order {
            guard let stores = try? BrowserCookieAccess.records(matching: query, in: browser, client: client) else {
                continue
            }
            for store in stores {
                let cookies = BrowserCookieClient.makeHTTPCookies(store.records, origin: query.origin)
                for cookie in cookies where cookie.name.caseInsensitiveCompare("sessionKey") == .orderedSame {
                    let value = cookie.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty, !keys.contains(value) { keys.append(value) }
                }
            }
        }
        return keys
    }

    private static func fetchWithSessionKey(
        _ sessionKey: String,
        organizationID: String,
        descriptor: ProviderDescriptor,
        session: URLSession
    ) async throws -> ProviderUsage {
        guard !sessionKey.isEmpty else { throw UsageCollectionError.missingCredential }
        let organizationsData = try await get(
            URL(string: "https://claude.ai/api/organizations")!,
            sessionKey: sessionKey,
            session: session
        )
        let organizations: [ClaudeWebOrganization]
        do {
            organizations = try JSONDecoder().decode([ClaudeWebOrganization].self, from: organizationsData)
        } catch {
            throw UsageCollectionError.unreadableResponse
        }
        let requested = organizationID.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates: [ClaudeWebOrganization]
        if requested.isEmpty {
            func hasChat(_ organization: ClaudeWebOrganization) -> Bool {
                organization.capabilities?.contains(where: { $0.lowercased() == "chat" }) == true
            }
            func isAPIOnly(_ organization: ClaudeWebOrganization) -> Bool {
                organization.capabilities?.contains(where: { $0.lowercased() == "api" }) == true
            }
            let eligible = organizations.filter(hasChat)
                + organizations.filter { !hasChat($0) && !isAPIOnly($0) }
            var seen = Set<String>()
            let unique = eligible.filter { seen.insert($0.uuid).inserted }
            candidates = unique.isEmpty ? Array(organizations.prefix(1)) : Array(unique.prefix(5))
        } else {
            candidates = organizations.filter { $0.uuid == requested }
        }
        guard var organization = candidates.first else { throw UsageCollectionError.unreadableResponse }
        var (usage, rateLimited) = try await organizationUsage(
            organization, sessionKey: sessionKey, descriptor: descriptor, session: session
        )
        // 个人 Free 组织额度为空时，在 5 秒预算内依次试后面的组织（如 Team）；429 立即停下并保留首个结果。
        if usage.state == .unavailable, !rateLimited, candidates.count > 1 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            for candidate in candidates.dropFirst() {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { break }
                do {
                    let next = try await organizationUsage(
                        candidate, sessionKey: sessionKey, descriptor: descriptor,
                        session: session, deadline: deadline
                    )
                    if next.usage.state != .unavailable {
                        organization = candidate
                        usage = next.usage
                        break
                    }
                    if next.rateLimited { break }
                } catch UsageCollectionError.requestFailed(429) {
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if (error as? URLError)?.code == .cancelled { throw error }
                }
            }
        }
        guard usage.state != .unavailable else { return usage }
        do {
            let accountData = try await get(
                URL(string: "https://claude.ai/api/account")!,
                sessionKey: sessionKey,
                session: session
            )
            usage.plan = accountPlan(from: accountData, organizationID: organization.uuid)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw error
            }
        }
        return usage
    }

    // 单个组织的用量、消费上限和预付余额；没有任何额度数据时返回 unavailable。
    private static func organizationUsage(
        _ organization: ClaudeWebOrganization,
        sessionKey: String,
        descriptor: ProviderDescriptor,
        session: URLSession,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> (usage: ProviderUsage, rateLimited: Bool) {
        // 预算耗尽返回 nil：可选账单请求直接跳过，不丢已取得的额度。
        func timeout(_ base: TimeInterval) -> TimeInterval? {
            guard let deadline else { return base }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            let seconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            return min(base, seconds)
        }
        let usageURL = URL(
            string: "https://claude.ai/api/organizations/\(organization.uuid)/usage"
        )!
        guard let usageTimeout = timeout(15) else { throw URLError(.timedOut) }
        let usageData = try await get(
            usageURL, sessionKey: sessionKey, session: session, timeout: usageTimeout
        )
        let parsedUsage = try? UsageParser.parse(usageData, descriptor: descriptor, claudeWeb: true)
        var cost = parsedUsage?.providerCost
        var balance: String?
        var rateLimited = false
        // 账单接口 429 时停止后续账单请求，并通知调用方不再探测其他组织。
        do {
            if cost == nil,
               let overageTimeout = timeout(15),
               let extra = try await supplementalJSON(
                   organizationID: organization.uuid, path: "overage_spend_limit",
                   sessionKey: sessionKey, session: session, timeout: overageTimeout
               ),
               extra["is_enabled"] as? Bool == true,
               let used = number(extra["used_credits"]),
               let limit = number(extra["monthly_credit_limit"]),
               let currency = extra["currency"] as? String,
               !currency.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cost = ProviderCostSummary(
                    used: used / 100, limit: limit / 100, currencyCode: currency,
                    period: AppLocalization.text("每月消费上限", "Monthly cap"), balance: nil
                )
            }
            if let prepaidTimeout = timeout(2),
               let prepaid = try await supplementalJSON(
                organizationID: organization.uuid, path: "prepaid/credits",
                sessionKey: sessionKey, session: session, timeout: prepaidTimeout
            ),
               let amount = number(prepaid["amount"]),
               let currency = prepaid["currency"] as? String {
                let code = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !code.isEmpty {
                    balance = String(format: "%.2f %@", amount / 100, code)
                    if cost?.currencyCode.caseInsensitiveCompare(code) == .orderedSame {
                        cost?.balance = amount / 100
                    }
                }
            }
        } catch UsageCollectionError.requestFailed(429) {
            rateLimited = true
        }
        // 生效中的 Duet 额度也算这个组织有额度数据，组织回退不会越过它。
        let duet = duetWindow(from: usageData, now: Date())
        guard parsedUsage != nil || cost != nil || balance != nil || duet != nil else {
            // 接口正常回了 JSON 只是没有任何额度窗口时，说明账号没有额度数据，而不是解析失败。
            guard (try? JSONSerialization.jsonObject(with: usageData)) is [String: Any] else {
                throw UsageCollectionError.unreadableResponse
            }
            return (ProviderUsage(
                id: descriptor.id, state: .unavailable, windows: [], updatedAt: Date(),
                message: AppLocalization.text("当前账号未提供额度数据", "Limits not available")
            ), rateLimited)
        }
        var usage = parsedUsage ?? ProviderUsage(
            id: descriptor.id, state: .ready, windows: [], updatedAt: Date()
        )
        if let duet { usage.additionalWindows.append(duet) }
        usage.providerCost = cost
        usage.balance = balance
        // 有按模型的周额度时不拿消费上限顶替主窗口。
        if usage.windows.isEmpty,
           !usage.additionalWindows.contains(where: { $0.id.hasPrefix("claude-weekly-scoped-") }),
           let cost, cost.limit > 0 {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            usage.windows = [UsageWindow(
                id: "claude-spend-limit", label: AppLocalization.text("消费上限", "Spend limit"),
                usedFraction: cost.used / cost.limit,
                resetsAt: calendar.dateInterval(of: .month, for: usage.updatedAt ?? Date())?.end,
                detail: String(format: "%.2f / %.2f %@", cost.used, cost.limit, cost.currencyCode)
            )]
        }
        return (usage, rateLimited)
    }

    /// 每周 Duet 额度（maple_sundial）：作为独立额度展示，重置或活动结束取较早者为到期时间。
    static func duetWindow(from data: Data, now: Date) -> UsageWindow? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let block = root["maple_sundial"] as? [String: Any],
              block["started"] as? Bool == true,
              let limit = (block["limit_dollars"] as? NSNumber)?.doubleValue,
              let remaining = (block["remaining_dollars"] as? NSNumber)?.doubleValue,
              limit.isFinite, limit > 0, remaining.isFinite, (0...limit).contains(remaining),
              let resetsAt = isoDate(block["resets_at"]),
              let endsAt = isoDate(block["ends_at"])
        else { return nil }
        let deadline = min(resetsAt, endsAt)
        guard deadline > now else { return nil }
        let amounts = String(format: "$%.2f / $%.2f", remaining, limit)
        return UsageWindow(
            id: "claude-duet-credit",
            label: AppLocalization.text("Duet 额度", "Duet credit"),
            usedFraction: (limit - remaining) / limit,
            resetsAt: deadline,
            detail: endsAt < resetsAt
                ? amounts + AppLocalization.text("（到期）", " (expires)")
                : amounts,
            windowMinutes: nil
        )
    }

    private static func isoDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: text) ?? fractional.date(from: text)
    }

    static func accountPlan(from data: Data, organizationID: String) -> String? {
        guard let account = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let memberships = account["memberships"] as? [[String: Any]],
              let membership = memberships.first(where: {
                  ($0["organization"] as? [String: Any])?["uuid"] as? String == organizationID
              }),
              let organization = membership["organization"] as? [String: Any]
        else { return nil }
        return UsageParser.displayClaudeWebPlan(
            rateLimitTier: organization["rate_limit_tier"] as? String,
            billingType: organization["billing_type"] as? String,
            seatTier: membership["seat_tier"] as? String
        )
    }

    static func normalizedSessionKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for part in trimmed.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if pair.lowercased().hasPrefix("sessionkey=") {
                return String(pair.dropFirst("sessionkey=".count))
            }
        }
        return trimmed
    }

    private static func supplementalJSON(
        organizationID: String,
        path: String,
        sessionKey: String,
        session: URLSession,
        timeout: TimeInterval = 15
    ) async throws -> [String: Any]? {
        do {
            let data = try await get(
                URL(string: "https://claude.ai/api/organizations/\(organizationID)/\(path)")!,
                sessionKey: sessionKey, session: session, timeout: timeout
            )
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            if case UsageCollectionError.requestFailed(429) = error { throw error }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw error
            }
            return nil
        }
    }

    private static func number(_ value: Any?) -> Double? {
        let parsed = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let parsed, parsed.isFinite, parsed >= 0 else { return nil }
        return parsed
    }

    private static func get(
        _ url: URL,
        sessionKey: String,
        session: URLSession,
        timeout: TimeInterval = 15
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("sessionKey=\(sessionKey)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UsageCollectionError.unreadableResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UsageCollectionError.requestFailed(http.statusCode)
        }
        return data
    }
}

private struct ClaudeWebOrganization: Decodable {
    var uuid: String
    var capabilities: [String]?
}
