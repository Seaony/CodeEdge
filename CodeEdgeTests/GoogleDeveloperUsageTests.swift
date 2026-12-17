import Foundation
import Testing
@testable import CodeEdge

struct GoogleDeveloperUsageTests {
    @Test func extractsPageTokensAndParsesAppliedCredit() throws {
        let html = #"window.WIZ_global_data = {"SNlM0e":"tok-abc:123","oPEP7c":"dev@example.com"};"#
        #expect(GoogleDeveloperUsageFetcher.pageValue(in: html, key: "SNlM0e") == "tok-abc:123")
        #expect(GoogleDeveloperUsageFetcher.pageValue(in: html, key: "oPEP7c") == "dev@example.com")

        // benefit type 19, offer[1]=expires, offer[6]=[granted, remaining, billingAccount], offer[16]=grantedAt
        let innerPayload = """
        [[[19,null,null,null,null,null,null,null,null,[null,[1798761600,0],null,null,null,null,[["USD",10,0],["USD",6,500000000],"billingAccounts/012345-ABCDEF"],null,null,null,null,null,null,null,null,null,[1796083200,0]]]]]
        """
        let escaped = String(data: try JSONEncoder().encode(innerPayload), encoding: .utf8)!
        let body = ")]}'\n\n123\n[[\"wrb.fr\",\"Ro0AYc\",\(escaped),null,null,null,\"generic\"]]\n"

        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(body, email: "dev@example.com")
        guard case let .usage(usage) = parsed else {
            Issue.record("Expected applied cloud credit usage")
            return
        }
        #expect(usage.id.rawValue == "googledeveloper")
        #expect(usage.windows.count == 1)
        #expect(abs((usage.windows.first?.usedFraction ?? 0) - 0.35) < 0.001)
        #expect(usage.providerCost?.currencyCode == "USD")
        #expect(usage.providerCost?.balance == 6.5)
        #expect(usage.details.contains(where: { $0.value == "012345-ABCDEF" }))
        #expect(usage.details.contains(where: { $0.value == "dev@example.com" }))
    }

    @Test func detectsUnappliedCloudCredit() throws {
        let innerPayload = "[[[19,null,null,null,null,null,null,null,null,[null,null,null,null,null,null,null]]]]"
        let escaped = String(data: try JSONEncoder().encode(innerPayload), encoding: .utf8)!
        let body = ")]}'\n\n50\n[[\"wrb.fr\",\"Ro0AYc\",\(escaped)]]\n"

        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(body, email: "unapplied@example.com")
        #expect(parsed == .unapplied)
    }

    @Test func ignoresOtherBenefitTypes() throws {
        let innerPayload = "[[[42,null,null,null,null,null,null,null,null,[]]]]"
        let escaped = String(data: try JSONEncoder().encode(innerPayload), encoding: .utf8)!
        let body = ")]}'\n\n50\n[[\"wrb.fr\",\"Ro0AYc\",\(escaped)]]\n"

        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(body, email: "dev@example.com")
        #expect(parsed == .noCredit)
    }

    private static func body(_ innerPayload: String) throws -> String {
        let escaped = String(data: try JSONEncoder().encode(innerPayload), encoding: .utf8)!
        return ")]}'\n\n123\n[[\"wrb.fr\",\"Ro0AYc\",\(escaped),null,null,null,\"generic\"]]\n"
    }

    private static func credit(expires: Int, granted: Int, remaining: Int, account: String) -> String {
        "[19,null,null,null,null,null,null,null,null,[null,[\(expires),0],null,null,null,null,"
            + "[[\"USD\",\(granted),0],[\"USD\",\(remaining),0],\"billingAccounts/\(account)\"],"
            + "null,null,null,null,null,null,null,null,null,[1796083200,0]]]"
    }

    private static let unappliedCredit = "[19,null,null,null,null,null,null,null,null,[null,null,null,null,null,null,null]]"

    @Test func sumsAppliedUnexpiredCreditsAndUsesEarliestExpiry() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        // 一笔已过期（应忽略）、两笔有效（不同结算账号，到期时间不同）。
        let payload = "[["
            + [
                Self.credit(expires: 1_780_000_000, granted: 100, remaining: 0, account: "EXPIRED"),
                Self.credit(expires: 1_800_000_000, granted: 10, remaining: 6, account: "AAA"),
                Self.credit(expires: 1_795_003_200, granted: 20, remaining: 4, account: "BBB"),
            ].joined(separator: ",")
            + "]]"
        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(
            try Self.body(payload), email: "dev@example.com", now: now
        )
        guard case let .usage(usage) = parsed else {
            Issue.record("Expected summed usage")
            return
        }
        #expect(usage.providerCost?.balance == 10)
        #expect(usage.providerCost?.limit == 30)
        #expect(abs((usage.windows.first?.usedFraction ?? 0) - 20.0 / 30.0) < 0.001)
        #expect(usage.windows.first?.detail?.contains("2026-11-18") == true)
        #expect(usage.details.first(where: { $0.id == "googledeveloper-billing-account" })?.value == "AAA, BBB")
    }

    @Test func appliedCreditSuppressesNotApplied() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let payload = "[[" + Self.unappliedCredit + ","
            + Self.credit(expires: 1_800_000_000, granted: 10, remaining: 6, account: "AAA") + "]]"
        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(
            try Self.body(payload), email: "dev@example.com", now: now
        )
        guard case .usage = parsed else {
            Issue.record("已生效的额度存在时不应返回 \(parsed)")
            return
        }
    }

    @Test func unclaimedCreditWithNullRemainingDoesNotFailAppliedOne() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        // 第二笔未领取：billing 只有授予额，剩余额为 null。
        let unclaimed = "[19,null,null,null,null,null,null,null,null,[null,[1800000000,0],null,null,null,null,"
            + "[[\"USD\",10,0],null]]]"
        let payload = "[[" + Self.credit(expires: 1_800_000_000, granted: 10, remaining: 6, account: "AAA")
            + "," + unclaimed + "]]"
        let parsed = try GoogleDeveloperUsageFetcher.parseBatchExecute(
            try Self.body(payload), email: "dev@example.com", now: now
        )
        guard case let .usage(usage) = parsed else {
            Issue.record("已生效的额度应正常显示，实际 \(parsed)")
            return
        }
        #expect(usage.providerCost?.balance == 6)
        #expect(usage.providerCost?.limit == 10)
    }
}
