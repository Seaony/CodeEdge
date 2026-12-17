import Foundation
import Testing
@testable import CodeEdge

@Suite("Nous Portal usage")
struct NousUsageTests {
    private static let now = Date(timeIntervalSince1970: 1_796_000_000)

    @Test
    func usageWindowsMapToDailyWeeklyMonthlyAndHideZeroLegacyCredits() throws {
        let usage = try NousUsageFetcher.parse(Data(#"""
        {
          "user": {"email": "dev@example.com"},
          "subscription": {
            "plan": "Ultra", "monthly_credits": 0, "credits_remaining": 0,
            "rollover_credits": 0, "current_period_end": "2026-12-31T23:57:39.000Z"
          },
          "purchased_credits_remaining": 2.5,
          "paid_service_access": {"has_active_subscription": true, "total_usable_credits": 2.5},
          "usage_window": {"gauges": [
            {"id": "day", "scope": "all", "used_bp": 8, "resets_at_ms": 1796267319208},
            {"id": "week", "scope": "all", "used_bp": 3915, "resets_at_ms": 1796485692221},
            {"id": "month", "scope": "all", "used_bp": 4041, "resets_at_ms": 1798761459000}
          ]}
        }
        """#.utf8), now: Self.now)

        #expect(usage.windows.map(\.label) == ["Daily", "Weekly", "Monthly"])
        #expect(usage.windows.map(\.usedFraction) == [0.0008, 0.3915, 0.4041])
        #expect(usage.windows.map(\.windowMinutes) == [1440, 10_080, 43_200])
        #expect(usage.windows[0].resetsAt == Date(timeIntervalSince1970: 1_796_267_319.208))
        #expect(usage.plan == "Ultra")
        // 旧 credits 为 0 时不显示“订阅剩余 Credits”，充值额度照常显示
        #expect(!usage.details.contains { $0.id == "nous-subscription-credits" })
        #expect(usage.details.contains { $0.id == "nous-top-up" })
    }

    @Test
    func gaugesFollowHermesRulesAndKeepLargeModelWindow() throws {
        let usage = try NousUsageFetcher.parse(Data(#"""
        {"subscription":{"plan":"Plus","monthly_credits":0,"credits_remaining":0},
         "usage_window":{"gauges":[
           {"id":"day","scope":"all","used_bp":10000},
           {"id":"day","scope":"all","used_bp":5},
           {"id":"week","scope":"all","used_bp":12.5},
           {"id":"month","scope":"workspace","used_bp":10},
           {"id":"month","scope":"all","used_bp":10001},
           {"id":"top_tier","scope":"top_tier","label":"Large models","used_bp":2500,"resets_at_ms":1798761459000},
           "bad"
         ]}}
        """#.utf8), now: Self.now)

        #expect(usage.windows.map(\.id) == ["nous-day", "nous-top_tier"])
        #expect(usage.windows.map(\.label) == ["Daily", "Large models (monthly)"])
        #expect(usage.windows.map(\.usedFraction) == [1, 0.25])
        #expect(usage.windows[0].resetsAt == nil)
    }

    @Test
    func unusableWindowsFallBackToLegacyCredits() throws {
        for window in ["null", #"{"gauges":[]}"#, #"{"gauges":[{"id":"day","scope":"all","used_bp":-1}]}"#] {
            let usage = try NousUsageFetcher.parse(Data(#"""
            {"subscription":{"monthly_credits":220,"credits_remaining":55},"usage_window":\#(window)}
            """#.utf8), now: Self.now)
            #expect(usage.windows.map(\.id) == ["nous-monthly-credits"])
            #expect(usage.windows[0].usedFraction == 0.75)
            #expect(usage.details.contains { $0.id == "nous-subscription-credits" })
        }
        #expect(throws: NousUsageError.self) {
            _ = try NousUsageFetcher.parse(Data(#"{"usage_window":{"gauges":"day"}}"#.utf8), now: Self.now)
        }
    }

    @Test
    func implausibleResetKeepsValidWindow() throws {
        let usage = try NousUsageFetcher.parse(Data(#"""
        {"usage_window":{"gauges":[
          {"id":"day","scope":"all","used_bp":2500,"resets_at_ms":999999999999999},
          {"id":"constructor","scope":"top_tier","label":"Special allowance","used_bp":5000}]}}
        """#.utf8), now: Self.now)

        #expect(usage.windows.map(\.label) == ["Daily", "Special allowance"])
        #expect(usage.windows[0].resetsAt == nil)
        #expect(usage.windows[1].windowMinutes == nil)
    }
}
