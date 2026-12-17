import Foundation
import SweetCookieKit

enum PerplexityUsageError: LocalizedError, Equatable {
    case missingSession
    case invalidCookie
    case invalidSession
    case requestFailed(Int)
    case unreadableResponse
    case noUsageBasedBilling
    case apiOnlyManual
    case tooManyOrganizations

    var errorDescription: String? {
        switch self {
        case .missingSession:
            AppLocalization.text(
                "未找到 Perplexity 浏览器会话，请先登录 perplexity.ai",
                "No Perplexity browser session was found. Sign in to perplexity.ai first."
            )
        case .invalidCookie:
            AppLocalization.text(
                "Perplexity Cookie 或会话令牌为空或无效",
                "The Perplexity cookie or session token is empty or invalid."
            )
        case .invalidSession:
            AppLocalization.text(
                "Perplexity 会话无效或已过期，请重新登录",
                "The Perplexity session is invalid or expired. Sign in again."
            )
        case let .requestFailed(status):
            AppLocalization.text(
                "Perplexity 用量请求失败（HTTP \(status)）",
                "Perplexity usage request failed (HTTP \(status))"
            )
        case .unreadableResponse:
            AppLocalization.text(
                "无法解析 Perplexity 用量数据",
                "Could not parse Perplexity usage data."
            )
        case .noUsageBasedBilling:
            AppLocalization.text(
                "该 Perplexity 账号没有个人额度，请登录 console.perplexity.ai 以读取 API 组织余额",
                "This Perplexity account has no consumer credits. Sign in at console.perplexity.ai to read API organization balances."
            )
        case .apiOnlyManual:
            AppLocalization.text(
                "手动 Cookie 只适用于 www.perplexity.ai，请改用自动 Cookie 来源，或到 console.perplexity.ai 查看 API 余额",
                "Manual cookies only apply to www.perplexity.ai. Switch to automatic cookies, or check API balances at console.perplexity.ai."
            )
        case .tooManyOrganizations:
            AppLocalization.text(
                "Perplexity API 控制台返回的组织过多，无法一起刷新",
                "Perplexity API Console returned too many organizations to refresh together."
            )
        }
    }
}

nonisolated enum PerplexityUsageFetcher {
    struct CookieOverride: Sendable, Equatable {
        let name: String
        let token: String
        let requestCookieNames: [String]

        init(name: String, token: String, requestCookieNames: [String]? = nil) {
            self.name = name
            self.token = token
            self.requestCookieNames = requestCookieNames ?? [name]
        }
    }

    struct CreditGrant: Decodable, Sendable, Equatable {
        let type: String
        let amountCents: Double
        let expiresAt: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case type
            case amountCentsSnake = "amount_cents"
            case amountCentsCamel = "amountCents"
            case expiresAtSnake = "expires_at_ts"
            case expiresAtCamel = "expiresAtTs"
        }

        init(type: String, amountCents: Double, expiresAt: TimeInterval?) {
            self.type = type
            self.amountCents = amountCents
            self.expiresAt = expiresAt
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            type = try values.decode(String.self, forKey: .type)
            if let value = try values.decodeIfPresent(Double.self, forKey: .amountCentsSnake) {
                amountCents = value
            } else {
                amountCents = try values.decode(Double.self, forKey: .amountCentsCamel)
            }
            expiresAt = try values.decodeIfPresent(Double.self, forKey: .expiresAtSnake)
                ?? values.decodeIfPresent(Double.self, forKey: .expiresAtCamel)
        }
    }

    struct CreditsResponse: Decodable, Sendable, Equatable {
        let balanceCents: Double
        let renewalDate: TimeInterval
        let currentPeriodPurchasedCents: Double
        let creditGrants: [CreditGrant]
        let totalUsageCents: Double
        var orgPoolDrawsCents: Double?
        var orgUserCapCents: Double?
        var isOrgPoolDepleted: Bool?

        private enum CodingKeys: String, CodingKey {
            case balanceCentsSnake = "balance_cents"
            case balanceCentsCamel = "balanceCents"
            case renewalDateSnake = "renewal_date_ts"
            case renewalDateCamel = "renewalDateTs"
            case purchasedCentsSnake = "current_period_purchased_cents"
            case purchasedCentsCamel = "currentPeriodPurchasedCents"
            case creditGrantsSnake = "credit_grants"
            case creditGrantsCamel = "creditGrants"
            case totalUsageCentsSnake = "total_usage_cents"
            case totalUsageCentsCamel = "totalUsageCents"
            case orgPoolDrawsSnake = "org_pool_draws_cents"
            case orgPoolDrawsCamel = "orgPoolDrawsCents"
            case orgUserCapSnake = "org_user_cap_cents"
            case orgUserCapCamel = "orgUserCapCents"
            case orgPoolDepletedSnake = "is_org_pool_depleted"
            case orgPoolDepletedCamel = "isOrgPoolDepleted"
        }

        init(
            balanceCents: Double,
            renewalDate: TimeInterval,
            currentPeriodPurchasedCents: Double,
            creditGrants: [CreditGrant],
            totalUsageCents: Double
        ) {
            self.balanceCents = balanceCents
            self.renewalDate = renewalDate
            self.currentPeriodPurchasedCents = currentPeriodPurchasedCents
            self.creditGrants = creditGrants
            self.totalUsageCents = totalUsageCents
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            balanceCents = try Self.requiredNumber(
                values,
                snake: .balanceCentsSnake,
                camel: .balanceCentsCamel
            )
            renewalDate = try Self.requiredNumber(
                values,
                snake: .renewalDateSnake,
                camel: .renewalDateCamel
            )
            currentPeriodPurchasedCents = try Self.requiredNumber(
                values,
                snake: .purchasedCentsSnake,
                camel: .purchasedCentsCamel
            )
            creditGrants = try values.decodeIfPresent([CreditGrant].self, forKey: .creditGrantsSnake)
                ?? values.decode([CreditGrant].self, forKey: .creditGrantsCamel)
            totalUsageCents = try Self.requiredNumber(
                values,
                snake: .totalUsageCentsSnake,
                camel: .totalUsageCentsCamel
            )
            orgPoolDrawsCents = try values.decodeIfPresent(Double.self, forKey: .orgPoolDrawsSnake)
                ?? values.decodeIfPresent(Double.self, forKey: .orgPoolDrawsCamel)
            orgUserCapCents = try values.decodeIfPresent(Double.self, forKey: .orgUserCapSnake)
                ?? values.decodeIfPresent(Double.self, forKey: .orgUserCapCamel)
            isOrgPoolDepleted = try values.decodeIfPresent(Bool.self, forKey: .orgPoolDepletedSnake)
                ?? values.decodeIfPresent(Bool.self, forKey: .orgPoolDepletedCamel)
        }

        private static func requiredNumber(
            _ values: KeyedDecodingContainer<CodingKeys>,
            snake: CodingKeys,
            camel: CodingKeys
        ) throws -> Double {
            if let value = try values.decodeIfPresent(Double.self, forKey: snake) {
                return value
            }
            return try values.decode(Double.self, forKey: camel)
        }
    }

    struct Snapshot: Sendable, Equatable {
        let recurringTotal: Double
        let recurringUsed: Double
        let promoTotal: Double
        let promoUsed: Double
        let purchasedTotal: Double
        let purchasedUsed: Double
        let balanceCents: Double
        let totalUsageCents: Double
        let renewalDate: Date
        let promoExpiration: Date?
        let updatedAt: Date
        var orgUsed: Double?
        var orgAvailable: Double?

        var planName: String? {
            if recurringTotal <= 0 { return nil }
            return recurringTotal < 5_000 ? "Pro" : "Max"
        }

        func toProviderUsage() -> ProviderUsage {
            var windows: [UsageWindow] = []
            if recurringTotal > 0 {
                windows.append(UsageWindow(
                    id: "perplexity-recurring",
                    label: "Credits",
                    usedFraction: PerplexityUsageFetcher.fraction(used: recurringUsed, total: recurringTotal),
                    resetsAt: renewalDate,
                    detail: PerplexityUsageFetcher.creditDescription(
                        used: recurringUsed, total: recurringTotal, unit: "credits"
                    )
                ))
            } else if promoTotal <= 0, purchasedTotal <= 0 {
                windows.append(UsageWindow(
                    id: "perplexity-recurring",
                    label: "Credits",
                    usedFraction: 1,
                    resetsAt: renewalDate,
                    detail: "0/0 credits"
                ))
            }

            var promoDetail = PerplexityUsageFetcher.creditDescription(
                used: promoUsed, total: promoTotal, unit: "bonus"
            )
            if let promoExpiration, let description = promoDetail {
                promoDetail = "\(description) · exp. "
                    + PerplexityUsageFetcher.promoExpiryFormatter.string(from: promoExpiration)
            }
            windows.append(UsageWindow(
                id: "perplexity-promotional",
                label: "Bonus credits",
                usedFraction: promoTotal > 0
                    ? PerplexityUsageFetcher.fraction(used: promoUsed, total: promoTotal)
                    : 1,
                resetsAt: nil,
                detail: promoDetail
            ))
            windows.append(UsageWindow(
                id: "perplexity-purchased",
                label: "Purchased",
                usedFraction: purchasedTotal > 0
                    ? PerplexityUsageFetcher.fraction(used: purchasedUsed, total: purchasedTotal)
                    : 1,
                resetsAt: nil,
                detail: PerplexityUsageFetcher.creditDescription(
                    used: purchasedUsed, total: purchasedTotal, unit: "credits"
                )
            ))

            if let orgUsed, let orgAvailable {
                let orgTotal = orgUsed + orgAvailable
                let organization = UsageWindow(
                    id: "perplexity-organization",
                    label: AppLocalization.text("组织额度", "Organization"),
                    usedFraction: orgTotal > 0 ? PerplexityUsageFetcher.fraction(used: orgUsed, total: orgTotal) : 1,
                    resetsAt: nil,
                    detail: PerplexityUsageFetcher.creditDescription(used: orgUsed, total: orgTotal, unit: "credits")
                )
                // 个人额度用完后实际在用组织池，把组织额度放到最前面作为主显示。
                let personalLeft = (recurringTotal - recurringUsed) + (purchasedTotal - purchasedUsed)
                    + (promoTotal - promoUsed)
                if personalLeft <= 0 {
                    windows.insert(organization, at: 0)
                } else {
                    windows.append(organization)
                }
            }

            return ProviderUsage(
                id: ProviderID(rawValue: "perplexity"),
                state: .ready,
                windows: windows,
                balance: nil,
                plan: planName,
                updatedAt: updatedAt,
                message: nil
            )
        }
    }

    static let defaultSessionCookieName = "__Secure-next-auth.session-token"
    static let supportedSessionCookieNames = [
        "__Secure-authjs.session-token",
        "authjs.session-token",
        "__Secure-next-auth.session-token",
        "next-auth.session-token",
    ]

    private static let endpoint = URL(
        string: "https://www.perplexity.ai/rest/billing/credits?version=2.18&source=default"
    )!
    private static let cookieDomains = ["www.perplexity.ai", "perplexity.ai"]
    private static let consoleHost = "console.perplexity.ai"
    private static let consoleCookieDomains = [consoleHost, "perplexity.ai"]
    static let maxConsoleOrganizations = 24
    private static let consoleDetailConcurrency = 4
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
    static let promoExpiryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    static func fetch(
        credential: String,
        source: ProviderSource,
        session: URLSession,
        now: Date = Date()
    ) async throws -> ProviderUsage {
        let candidates: [CookieOverride]
        switch source {
        case .cookie, .token:
            guard let cookie = cookieOverride(from: credential) else {
                throw PerplexityUsageError.invalidCookie
            }
            candidates = [cookie]
        case .automatic, .account:
            var resolved = automaticCookieOverrides()
            if let configured = cookieOverride(from: credential) {
                resolved.append(configured)
            }
            if let environment = environmentCookieOverride() {
                resolved.append(environment)
            }
            candidates = deduplicated(resolved)
        case .command, .endpoint:
            throw PerplexityUsageError.missingSession
        }

        guard !candidates.isEmpty else { throw PerplexityUsageError.missingSession }
        var sawInvalidSession = false
        var sawNoUsageBasedBilling = false
        candidateLoop: for candidate in candidates {
            for cookieName in candidate.requestCookieNames {
                do {
                    return try await fetchCredits(
                        sessionToken: candidate.token,
                        cookieName: cookieName,
                        session: session,
                        now: now
                    ).toProviderUsage()
                } catch PerplexityUsageError.invalidSession {
                    sawInvalidSession = true
                } catch PerplexityUsageError.noUsageBasedBilling {
                    // 纯 API 账号没有消费者额度，换哪个会话结果都一样，直接改读控制台。
                    sawNoUsageBasedBilling = true
                    break candidateLoop
                }
            }
        }
        if sawNoUsageBasedBilling {
            // 手动 Cookie 只属于 www 域，读控制台需要自动从浏览器取会话。
            switch source {
            case .cookie, .token: throw PerplexityUsageError.apiOnlyManual
            default: break
            }
            return try await fetchConsoleBalances(
                cookies: automaticConsoleCookieOverrides(),
                session: session,
                now: now
            )
        }
        if sawInvalidSession { throw PerplexityUsageError.invalidSession }
        throw PerplexityUsageError.missingSession
    }

    static func fetchCredits(
        sessionToken: String,
        cookieName: String = defaultSessionCookieName,
        session: URLSession,
        now: Date = Date()
    ) async throws -> Snapshot {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("\(cookieName)=\(sessionToken)", forHTTPHeaderField: "Cookie")
        request.setValue("https://www.perplexity.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://www.perplexity.ai/account/usage", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PerplexityUsageError.unreadableResponse
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw PerplexityUsageError.invalidSession
            }
            if http.statusCode == 404, isNoUsageBasedBilling(data) {
                throw PerplexityUsageError.noUsageBasedBilling
            }
            throw PerplexityUsageError.requestFailed(http.statusCode)
        }
        return try parse(data: data, now: now)
    }

    private static func isNoUsageBasedBilling(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let detail = object["detail"] as? [String: Any]
        else { return false }
        return detail["error_code"] as? String == "no_ubb_customer"
    }

    /// 纯 API 账号：改读控制台各组织的余额，不求和，默认组织排最前。
    static func fetchConsoleBalances(
        cookies: [CookieOverride],
        session: URLSession,
        now: Date = Date()
    ) async throws -> ProviderUsage {
        let deadline = Date().addingTimeInterval(55)
        var sawInvalidSession = false
        for cookie in cookies {
            let header = "\(cookie.name)=\(cookie.token)"
            func get(_ suffix: String) async throws -> (Data, Int) {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining >= 1 else { throw PerplexityUsageError.requestFailed(408) }
                let url = URL(string: "https://\(consoleHost)/rest/pplx-api/v2/groups\(suffix)?version=2.18&source=default")!
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = min(10, remaining)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                request.setValue(header, forHTTPHeaderField: "Cookie")
                request.setValue("https://\(consoleHost)", forHTTPHeaderField: "Origin")
                request.setValue("https://\(consoleHost)/", forHTTPHeaderField: "Referer")
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw PerplexityUsageError.unreadableResponse }
                return (data, http.statusCode)
            }

            let (listData, listStatus) = try await get("")
            if listStatus == 401 || listStatus == 403 {
                sawInvalidSession = true
                continue
            }
            guard listStatus == 200 else { throw PerplexityUsageError.requestFailed(listStatus) }
            guard let list = try? JSONSerialization.jsonObject(with: listData) as? [String: Any],
                  let orgs = list["orgs"] as? [[String: Any]]
            else { throw PerplexityUsageError.unreadableResponse }

            var unique: [String: [String: Any]] = [:]
            var order: [String] = []
            for org in orgs {
                guard let id = org["api_org_id"] as? String,
                      id.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil
                else { throw PerplexityUsageError.unreadableResponse }
                if unique[id] == nil { order.append(id) }
                if unique[id] == nil || org["is_default_org"] as? Bool == true { unique[id] = org }
            }
            guard !order.isEmpty else { throw PerplexityUsageError.unreadableResponse }
            guard order.count <= maxConsoleOrganizations else { throw PerplexityUsageError.tooManyOrganizations }
            // 稳定排序：默认组织在前，其余保持接口顺序。
            let ordered = order.filter { unique[$0]?["is_default_org"] as? Bool == true }
                + order.filter { unique[$0]?["is_default_org"] as? Bool != true }

            var rows: [UsageDetail] = []
            var expired = false
            var offset = 0
            while offset < ordered.count, !expired {
                let batch = Array(ordered[offset..<min(offset + consoleDetailConcurrency, ordered.count)])
                let results = try await withThrowingTaskGroup(of: (Int, Data, Int).self) { group in
                    for (index, id) in batch.enumerated() {
                        group.addTask {
                            let (data, status) = try await get("/\(id)")
                            return (index, data, status)
                        }
                    }
                    var collected: [(Int, Data, Int)] = []
                    for try await item in group { collected.append(item) }
                    return collected.sorted { $0.0 < $1.0 }
                }
                for (index, data, status) in results {
                    if status == 401 {
                        expired = true
                        break
                    }
                    guard status == 200 else { throw PerplexityUsageError.requestFailed(status) }
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let info = object["customerInfo"] as? [String: Any],
                          let balance = info["balance"] as? Double, balance.isFinite
                    else { throw PerplexityUsageError.unreadableResponse }
                    let org = unique[batch[index]]
                    let apiOrg = object["apiOrganization"] as? [String: Any]
                    let name = [org?["display_name"], apiOrg?["display_name"]]
                        .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    rows.append(UsageDetail(
                        id: "perplexity-api-balance-\(offset + index)",
                        label: name ?? (ordered.count == 1
                            ? AppLocalization.text("余额", "Balance")
                            : AppLocalization.text("组织 \(offset + index + 1)", "Organization \(offset + index + 1)")),
                        value: usd(balance)
                    ))
                }
                offset += consoleDetailConcurrency
            }
            if expired {
                sawInvalidSession = true
                continue
            }
            return ProviderUsage(
                id: ProviderID(rawValue: "perplexity"),
                state: .ready,
                windows: [],
                balance: rows.count == 1 ? rows[0].value : nil,
                plan: "API Console",
                details: rows,
                updatedAt: now,
                message: nil
            )
        }
        throw sawInvalidSession ? PerplexityUsageError.invalidSession : PerplexityUsageError.noUsageBasedBilling
    }

    private static func usd(_ value: Double) -> String {
        value < 0 ? String(format: "-$%.2f", -value) : String(format: "$%.2f", value)
    }

    static func parse(data: Data, now: Date = Date()) throws -> Snapshot {
        let response: CreditsResponse
        do {
            response = try JSONDecoder().decode(CreditsResponse.self, from: data)
        } catch {
            throw PerplexityUsageError.unreadableResponse
        }

        let recurring = response.creditGrants.filter { $0.type == "recurring" }
        let promotional = response.creditGrants.filter {
            $0.type == "promotional" && ($0.expiresAt ?? .infinity) > now.timeIntervalSince1970
        }
        let purchased = response.creditGrants.filter { $0.type == "purchased" }

        let recurringTotal = max(0, recurring.reduce(0) { $0 + $1.amountCents })
        let promoTotal = max(0, promotional.reduce(0) { $0 + $1.amountCents })
        let purchasedFromGrants = max(0, purchased.reduce(0) { $0 + $1.amountCents })
        let purchasedTotal = max(purchasedFromGrants, max(0, response.currentPeriodPurchasedCents))

        var remaining = response.totalUsageCents
        let recurringUsed = min(remaining, recurringTotal)
        remaining -= recurringUsed
        let purchasedUsed = min(remaining, purchasedTotal)
        remaining -= purchasedUsed
        let promoUsed = min(remaining, promoTotal)

        // 组织成员先用个人额度再用组织池；balance 是总可用额度，个人池剩余之外的部分就是组织池可用。
        var orgUsed: Double?
        var orgAvailable: Double?
        if response.orgPoolDrawsCents != nil || response.orgUserCapCents != nil {
            let personalLeft = (recurringTotal - recurringUsed) + (purchasedTotal - purchasedUsed)
                + (promoTotal - promoUsed)
            orgUsed = max(0, response.orgPoolDrawsCents ?? 0)
            orgAvailable = response.isOrgPoolDepleted == true ? 0 : max(0, response.balanceCents - personalLeft)
        }

        return Snapshot(
            recurringTotal: recurringTotal,
            recurringUsed: recurringUsed,
            promoTotal: promoTotal,
            promoUsed: promoUsed,
            purchasedTotal: purchasedTotal,
            purchasedUsed: purchasedUsed,
            balanceCents: response.balanceCents,
            totalUsageCents: response.totalUsageCents,
            renewalDate: Date(timeIntervalSince1970: response.renewalDate),
            promoExpiration: promotional.compactMap(\.expiresAt).min().map(Date.init(timeIntervalSince1970:)),
            updatedAt: now,
            orgUsed: orgUsed,
            orgAvailable: orgAvailable
        )
    }

    static func cookieOverride(from raw: String?) -> CookieOverride? {
        guard let value = cleaned(raw) else { return nil }
        if !value.contains("="), !value.contains(";") {
            return CookieOverride(
                name: defaultSessionCookieName,
                token: value,
                requestCookieNames: supportedSessionCookieNames
            )
        }
        return sessionCookie(from: cookiePairs(value))
    }

    static func environmentCookieOverride(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CookieOverride? {
        if let token = cleaned(
            environment["PERPLEXITY_SESSION_TOKEN"] ?? environment["perplexity_session_token"]
        ) {
            return cookieOverride(from: token)
        }
        return cookieOverride(from: cleaned(environment["PERPLEXITY_COOKIE"]))
    }

    static func sessionCookie(from cookies: [HTTPCookie]) -> CookieOverride? {
        sessionCookie(from: cookies.map { (name: $0.name, value: $0.value) })
    }

    private static func automaticCookieOverrides() -> [CookieOverride] {
        let query = BrowserCookieQuery(domains: cookieDomains)
        let client = BrowserCookieClient()
        var result: [CookieOverride] = []
        for browser in Browser.defaultImportOrder {
            guard let sources = try? BrowserCookieAccess.records(matching: query, in: browser, client: client) else { continue }
            let groups = Dictionary(grouping: sources, by: { $0.store.profile.id })
            for group in groups.values {
                let cookies = group.flatMap {
                    BrowserCookieClient.makeHTTPCookies($0.records, origin: query.origin)
                }
                if let cookie = sessionCookie(from: cookies) {
                    result.append(cookie)
                }
            }
        }
        return deduplicated(result)
    }

    /// 控制台只用 console 域和 .perplexity.ai 父域的 Cookie，www 域的 host-only 会话不会随请求发送。
    static func consoleSessionCookie(from cookies: [HTTPCookie]) -> CookieOverride? {
        sessionCookie(from: cookies.filter {
            let domain = $0.domain.lowercased().drop { $0 == "." }
            return domain == consoleHost || domain == "perplexity.ai"
        })
    }

    private static func automaticConsoleCookieOverrides() -> [CookieOverride] {
        let query = BrowserCookieQuery(domains: consoleCookieDomains)
        let client = BrowserCookieClient()
        var result: [CookieOverride] = []
        for browser in Browser.defaultImportOrder {
            guard let sources = try? BrowserCookieAccess.records(matching: query, in: browser, client: client) else { continue }
            let groups = Dictionary(grouping: sources, by: { $0.store.profile.id })
            for group in groups.values {
                let cookies = group.flatMap {
                    BrowserCookieClient.makeHTTPCookies($0.records, origin: query.origin)
                }
                if let cookie = consoleSessionCookie(from: cookies) {
                    result.append(cookie)
                }
            }
        }
        return deduplicated(result)
    }

    private static func cookiePairs(_ raw: String) -> [(name: String, value: String)] {
        let header = raw.lowercased().hasPrefix("cookie:") ? String(raw.dropFirst(7)) : raw
        return header.split(separator: ";").compactMap { part in
            let pair = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = pair.firstIndex(of: "=") else { return nil }
            let name = String(pair[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(pair[pair.index(after: separator)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { return nil }
            return (name: name, value: value)
        }
    }

    private static func sessionCookie(
        from cookies: [(name: String, value: String)]
    ) -> CookieOverride? {
        var exact: [String: (name: String, value: String)] = [:]
        var chunks: [String: [Int: (name: String, value: String)]] = [:]
        for cookie in cookies {
            let lowered = cookie.name.lowercased()
            exact[lowered] = cookie
            for supported in supportedSessionCookieNames {
                let prefix = supported.lowercased() + "."
                guard lowered.hasPrefix(prefix),
                      let index = Int(lowered.dropFirst(prefix.count))
                else { continue }
                chunks[supported.lowercased(), default: [:]][index] = cookie
            }
        }

        for supported in supportedSessionCookieNames {
            let key = supported.lowercased()
            if let cookie = exact[key] {
                return CookieOverride(name: cookie.name, token: cookie.value)
            }
            guard let pieces = chunks[key], let first = pieces[0], let maximum = pieces.keys.max() else {
                continue
            }
            var token = ""
            for index in 0...maximum {
                guard let piece = pieces[index] else {
                    token = ""
                    break
                }
                token += piece.value
            }
            guard !token.isEmpty, let separator = first.name.lastIndex(of: ".") else { continue }
            return CookieOverride(name: String(first.name[..<separator]), token: token)
        }
        return nil
    }

    private static func deduplicated(_ cookies: [CookieOverride]) -> [CookieOverride] {
        var result: [CookieOverride] = []
        for cookie in cookies where !result.contains(where: {
            $0.token == cookie.token && $0.requestCookieNames == cookie.requestCookieNames
        }) {
            result.append(cookie)
        }
        return result
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.count >= 2,
           value.hasPrefix("\"") && value.hasSuffix("\"")
            || value.hasPrefix("'") && value.hasSuffix("'") {
            value = String(value.dropFirst().dropLast())
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func fraction(used: Double, total: Double) -> Double {
        guard total > 0 else { return 1 }
        return min(1, max(0, used / total))
    }

    private static func creditDescription(used: Double, total: Double, unit: String) -> String? {
        guard used.isFinite, total.isFinite else { return nil }
        let roundedUsed = used.rounded()
        let truncatedTotal = total.rounded(.towardZero)
        let counts = String(
            format: "%.0f/%.0f",
            locale: Locale(identifier: "en_US_POSIX"),
            roundedUsed == 0 ? 0 : roundedUsed,
            truncatedTotal == 0 ? 0 : truncatedTotal
        )
        return "\(counts) \(unit)"
    }
}
