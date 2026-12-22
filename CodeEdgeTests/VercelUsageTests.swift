import Foundation
import Testing
@testable import CodeEdge

struct VercelUsageTests {
    @Test func parsesGatewayCredits() throws {
        let json = #"{"balance":"12.50","total_used":"37.50"}"#
        let snapshot = try VercelUsageFetcher.parse(Data(json.utf8))
        let usage = snapshot.toProviderUsage()
        #expect(usage.balance == "$12.50")
        #expect(usage.details.first(where: { $0.id == "vercel-lifetime-spend" })?.value == "$37.50")
    }

    private static let activePass = """
    {"remaining":"12.34","resets_at":"2026-12-01T00:00:00.000Z",
     "window":{"limit":"4.00","used":"1.25","started_at":"2026-11-15T12:00:00.000Z",
               "resets_at":"2026-11-15T17:00:00.000Z"}}
    """

    private static func usage(pass: String) throws -> ProviderUsage {
        try VercelUsageFetcher.parse(
            Data(#"{"balance":"95.50","total_used":"4.50","token_pass":\#(pass)}"#.utf8)
        ).toProviderUsage()
    }

    @Test func tokenPassAddsFiveHourQuotaWithoutChangingCredits() throws {
        let usage = try Self.usage(pass: Self.activePass)
        #expect(usage.balance == "$95.50")
        let window = try #require(usage.windows.first)
        #expect(window.usedFraction == 0.3125)
        #expect(window.resetsAt == ISO8601DateFormatter().date(from: "2026-11-15T17:00:00Z"))
        #expect(window.detail == "$1.25 / $4.00")
        #expect(usage.details.first { $0.id == "vercel-token-pass-remaining" }?.value == "$12.34")
    }

    @Test func tokenPassFiveHourQuotaIsCappedByMonthlyCredit() throws {
        let monthly = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")
        let partial = try Self.usage(pass: Self.activePass.replacingOccurrences(of: "12.34", with: "1.00"))
        #expect(partial.windows.first?.usedFraction == 0.75)
        #expect(partial.windows.first?.resetsAt == monthly)
        let spent = try Self.usage(pass: Self.activePass.replacingOccurrences(of: "12.34", with: "0"))
        #expect(spent.windows.first?.usedFraction == 1)
    }

    @Test func missingTokenPassPartsStayUnknown() throws {
        #expect(try Self.usage(pass: "null").windows.isEmpty)
        let plus = try Self.usage(pass: #"{"remaining":"7.00","resets_at":"2026-12-01T00:00:00Z","window":null}"#)
        #expect(plus.windows.isEmpty)
        let unreadable = try Self.usage(pass: Self.activePass.replacingOccurrences(of: #""12.34""#, with: "null"))
        #expect(unreadable.details.first { $0.id == "vercel-token-pass-remaining" }?.value != "$0.00")
        #expect(unreadable.windows.first?.usedFraction == 0.3125)
    }

    @Test(arguments: [("12.34", "-1"), ("4.00", "n/a"), ("2026-12-01", "2026-02-30"), ("2026-11-15T17", "2026-11-31T17")])
    func malformedTokenPassIsRejected(original: String, replacement: String) {
        #expect(throws: VercelUsageError.invalidResponse) {
            _ = try Self.usage(pass: Self.activePass.replacingOccurrences(of: original, with: replacement))
        }
    }

    @Test func parsesPersonalBudgetPreferringCustomOverDefault() throws {
        let now = Date(timeIntervalSince1970: 1_794_614_400) // 2026-11-14 00:00:00 UTC
        let defaultBudget: [String: Any] = [
            "scopeType": "user",
            "scopeId": "usr_1",
            "active": true,
            "archived": false,
            "source": "default",
            "limitAmount": 50.0,
            "currentSpend": 10.0,
            "refreshPeriod": "monthly",
        ]
        let customBudget: [String: Any] = [
            "scopeType": "user",
            "scopeId": "usr_1",
            "active": true,
            "archived": false,
            "limitAmount": 100.0,
            "currentSpend": 25.0,
            "refreshPeriod": "monthly",
        ]
        let snapshot = try VercelUsageFetcher.parsePersonalBudget(
            matches: [defaultBudget, customBudget],
            email: "dev@vercel.com",
            teamID: "team_abc",
            now: now
        )
        let usage = snapshot.toProviderUsage()
        #expect(usage.windows.count == 1)
        #expect(abs((usage.windows.first?.usedFraction ?? 0) - 0.25) < 0.0001)
        #expect(usage.windows.first?.detail == "$25.00 / $100.00")
        #expect(usage.balance == "$75.00")
        #expect(usage.windows.first?.resetsAt != nil)
    }

    @Test func handlesMissingPersonalBudgetGracefully() throws {
        let snapshot = try VercelUsageFetcher.parsePersonalBudget(
            matches: [],
            email: "dev@vercel.com",
            teamID: "team_abc"
        )
        let usage = snapshot.toProviderUsage()
        #expect(usage.windows.isEmpty)
        #expect(usage.details.contains(where: { $0.id == "vercel-budget-empty" }))
    }
}
