import Foundation
import SQLite3
import Testing
@testable import CodeEdge

@Suite("Kiro bonus grants")
struct KiroBonusGrantTests {
    private static let now = Date(timeIntervalSince1970: 1_796_083_200)

    private static func usage(bonuses: String) throws -> (ProviderUsage, KiroUsageLimits) {
        let json = """
        {"nextDateReset":1798761600,"usageBreakdownList":[{
          "resourceType":"CREDIT","currentUsageWithPrecision":30,"usageLimitWithPrecision":50,
          "bonuses":\(bonuses)}]}
        """
        let limits = try KiroUsageFetcher.parseUsageLimits(Data(json.utf8))
        let report = KiroCLIUsage(
            planName: "KIRO FREE", accountEmail: nil, authMethod: nil,
            creditsUsed: 5, creditsTotal: 50, creditsPercent: 10, hasUsageMetrics: true,
            bonusCreditsUsed: 5, bonusCreditsTotal: 10, bonusExpiryDays: 32,
            overagesStatus: nil, overageCreditsUsed: nil, estimatedOverageCostUSD: nil,
            manageURL: nil, contextUsage: nil, resetsAt: nil
        )
        return (KiroUsageFetcher.providerUsage(report: report, limits: limits, now: now), limits)
    }

    @Test
    func apiGrantsShowPerSourceBalanceExpiryAndDailyPace() throws {
        let (usage, limits) = try Self.usage(bonuses: #"""
        [{"displayName":"Past campaign","currentUsage":100,"usageLimit":100,"expiresAt":1796083100},
         {"displayName":"Autumn campaign","currentUsage":25,"usageLimit":100,"expiresAt":1798848000},
         {"displayName":"Welcome grant","currentUsage":200,"usageLimit":200,"expiresAt":1798934400}]
        """#)
        #expect(limits.bonuses.count == 3)
        #expect(usage.windows.first { $0.id == "kiro-credits" }?.usedFraction == 0.1)
        let bonus = try #require(usage.windows.first { $0.id == "kiro-bonus" })
        #expect(bonus.usedFraction == 0.25)
        #expect(bonus.resetsAt == Self.now.addingTimeInterval(32 * 86400))
        #expect(usage.details.first { $0.label == "Past campaign" }?.value.contains("Expired") == true
            || usage.details.first { $0.label == "Past campaign" }?.value.contains("已过期") == true)
        let autumn = try #require(usage.details.first { $0.label == "Autumn campaign" }?.value)
        #expect(autumn.contains("75"))
        #expect(autumn.contains("2.34"))
    }

    @Test
    func unusableApiGrantsFallBackToTheCLIBonus() throws {
        let (usage, limits) = try Self.usage(bonuses: #"""
        [{},{"currentUsage":-1,"usageLimit":100},{"usageLimit":100},{"currentUsage":1,"usageLimit":0}]
        """#)
        #expect(limits.hasUnseparatedBonus)
        #expect(limits.bonuses.isEmpty)
        #expect(usage.windows.first { $0.id == "kiro-bonus" }?.usedFraction == 0.5)
    }

    @Test
    func namedCLIBonusStaysSeparateFromTheMonthlyPlan() throws {
        let report = try KiroUsageFetcher.parseCLI("""
        Estimated Usage | resets on 2027-01-01 | KIRO FREE
        Bonus credits
        kiroween2026: 2505.18/4000 credits used, expires in 26 days
        Credits (0.00 of 50 covered in plan), 0.0%
        Manage your plan at https://app.kiro.dev/account/usage
        """)
        #expect(report.creditsUsed == 0)
        #expect(report.creditsTotal == 50)
        #expect(report.bonusCreditsUsed == 2505.18)
        #expect(report.bonusCreditsTotal == 4000)
        #expect(report.bonusExpiryDays == 26)
    }

    @Test(
        arguments: ["Bonus credits", "Bonus Credits", "bonus credits", "Bonus credits:", "🎁 Bonus Credits:"],
        [" ", "\n    "]
    )
    func cliSumsNamedGrantsAndUsesTheSoonestExpiry(header: String, expirySeparator: String) throws {
        let report = try KiroUsageFetcher.parseCLI("""
        Estimated Usage | resets on 2027-01-01 | KIRO FREE
        \(header)
        Kiro re:Invent bonus credits: 1,234.5/4,000 credits used,\(expirySeparator)expires in 3 days
        Launch grant: 3.25/20 credits used, expires in 8 days
        Other grant: 1/5 credits used
        Credits (0.00 of 50 covered in plan), 0.0%
        1/100 credits used, expires in 1 day
        Unrelated usage: 10/100 credits used, expires in 1 day
        """)
        #expect(report.bonusCreditsUsed == 1238.75)
        #expect(report.bonusCreditsTotal == 4025)
        #expect(report.bonusExpiryDays == 3)
    }

    @Test(arguments: ["Bonus credits", "bonus credits", "Kiro re:Invent bonus credits"])
    func cliKeepsLegacyBoxedAndLowercaseLabels(label: String) throws {
        let report = try KiroUsageFetcher.parseCLI("""
        | KIRO FREE |
        Credits (0.00 of 50 covered in plan), 0.0%
        ┃ \(label): 5.25/100 credits used, expires in 7 days ┃
        """)
        #expect(report.bonusCreditsUsed == 5.25)
        #expect(report.bonusCreditsTotal == 100)
        #expect(report.bonusExpiryDays == 7)
    }

    @Test
    func socialTokenIsUsedWhenTheOdicTokenIsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("data.sqlite3")
        var database: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &database) == SQLITE_OK)
        for sql in [
            "CREATE TABLE auth_kv (key TEXT, value TEXT);",
            "CREATE TABLE state (key TEXT, value TEXT);",
            "INSERT INTO auth_kv VALUES ('kirocli:social:token', '{\"access_token\":\"social-token\"}');",
        ] {
            #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
        }
        sqlite3_close(database)
        let identity = try KiroUsageFetcher.readIdentity(databaseURL: databaseURL)
        #expect(identity.accessToken == "social-token")
    }
}
