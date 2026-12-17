import Foundation
import Testing
@testable import CodeEdge

struct GeminiAppUsageTests {
    @Test
    func parsesFiveHourAndWeeklyPools() throws {
        let body = """
        )]}'
        [{"data":{"viewer":{"rpcs":{"getUsageInfo":{"subscriptionTier":"TIER1","pools":[
          {"poolType":"GXU_WEEKLY","percentageUsed":0.4,"gxu":{"windowRefreshesAt":"2026-11-10T00:00:00Z"}},
          {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.125},
          {"poolType":"OTHER","percentageUsed":0.9}
        ]}}}}}]
        """

        let usage = try #require(try GeminiAppUsageFetcher.parse(body))

        #expect(usage.windows.map(\.id) == ["gemini-app-5h", "gemini-app-weekly"])
        #expect(usage.windows.map(\.usedFraction) == [0.125, 0.4])
        #expect(usage.windows[1].resetsAt == ISO8601DateFormatter().date(from: "2026-11-10T00:00:00Z"))
        #expect(usage.plan == "Pro")
    }

    @Test
    func signedOutViewerMeansTryNextSession() throws {
        #expect(try GeminiAppUsageFetcher.parse(#"[{"data":{"viewer":null}}]"#) == nil)
    }

    @Test
    func missingPoolsAreReportedInsteadOfInventingQuota() {
        #expect(throws: GeminiAppUsageFetcher.FetchError.noWindows) {
            try GeminiAppUsageFetcher.parse(#"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[]}}}}}]"#)
        }
    }

    @Test
    func usageURLCarriesEncodedQuerySignature() {
        let query = GeminiAppUsageFetcher.usageURL.query ?? ""
        #expect(query.contains("query_signature=2%2F5lDNmBrHIZkSoin7wYb4bP%2FSTTnKMgWgTsrorauoKeg%3D"))
        #expect(query.contains("variables=%7B%22g1Request%22"))
        #expect(query.contains("includeUsageLimits%22%3Atrue"))
    }

    private static let usageBody = #"""
    )]}'
    [{"data":{"viewer":{"rpcs":{"getUsageInfo":{"subscriptionTier":"TIER1","pools":[
      {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.24}
    ]}}}}}]
    """#

    // 默认账号无权限（7）、推荐接口未认证（16）的真实形状，Cookie 仍然有效。
    private static let permissionBody = #"""
    [{"data":{"viewer":{"rpcs":{"getUsageInfo":null}}},"errors":[
      {"message":"The caller does not have permission","path":["viewer","rpcs","getUsageInfo"],
       "extensions":{"status":{"code":7}}},
      {"message":"Request is missing required authentication credential.",
       "path":["viewer","if_workspace_upsell_enabled","rpcs","fetchRecommendations"],
       "extensions":{"status":{"code":16}}}]}]
    """#

    private actor Recorder {
        var paths: [String] = []
        func add(_ url: URL) { paths.append(url.path) }
    }

    private static func run(
        _ replies: [GeminiAppUsageFetcher.Reply],
        recorder: Recorder = Recorder()
    ) async throws -> ProviderUsage {
        let queue = Queue(replies)
        return try await GeminiAppUsageFetcher.fetch(headers: ["SID=a"], now: Date()) { url, _ in
            await recorder.add(url)
            return await queue.next()
        }
    }

    private actor Queue {
        var items: [GeminiAppUsageFetcher.Reply]
        init(_ items: [GeminiAppUsageFetcher.Reply]) { self.items = items }
        func next() -> GeminiAppUsageFetcher.Reply { items.removeFirst() }
    }

    @Test
    func permissionAnswerOnDefaultAccountReachesNextAccountSlot() async throws {
        let recorder = Recorder()
        let usage = try await Self.run([
            .init(status: 200, location: "", body: Self.permissionBody),
            .init(status: 200, location: "", body: Self.usageBody),
        ], recorder: recorder)
        #expect(usage.windows.first?.usedFraction == 0.24)
        let paths = await recorder.paths
        #expect(paths.count == 2)
        #expect(paths[1].hasPrefix("/u/1/"))
    }

    @Test
    func permissionAnswerEverywhereEndsAsSessionExpired() async {
        let denied = GeminiAppUsageFetcher.Reply(status: 200, location: "", body: Self.permissionBody)
        await #expect(throws: GeminiAppUsageFetcher.FetchError.sessionExpired) {
            try await Self.run([denied, denied, denied, denied])
        }
    }

    @Test
    func nonAccessUsageErrorStaysParseFailure() async {
        let body = #"""
        [{"data":{"viewer":{"rpcs":{"getUsageInfo":null}}},"errors":[
          {"path":["viewer","rpcs","getUsageInfo"],"extensions":{"status":{"code":13}}}]}]
        """#
        await #expect(throws: GeminiAppUsageFetcher.FetchError.parseFailed) {
            try await Self.run([.init(status: 200, location: "", body: body)])
        }
    }

    @Test
    func googleVerificationRedirectStopsWithClearError() async {
        await #expect(throws: GeminiAppUsageFetcher.FetchError.verificationRequired) {
            try await Self.run([.init(status: 302, location: "https://www.google.com/sorry/index?private=query", body: "")])
        }
    }

    @Test
    func accountsRedirectMeansSessionExpired() async {
        await #expect(throws: GeminiAppUsageFetcher.FetchError.sessionExpired) {
            try await Self.run([.init(status: 302, location: "https://accounts.google.com/ServiceLogin", body: "")])
        }
    }

    // 以下样例来自上游 #5429 的测试：额度挪到条件容器 if_can_see_usage_limits 下。
    private static let nestedUsage = #"""
    )]}'
    [{"data":{"viewer":{
      "status":{"featureGates":{"canSeeUsageLimits":true}},
      "if_can_see_usage_limits":{
        "rpcs":{"getUsageInfo":{"subscriptionTier":"TIER1","pools":[
          {"poolType":"GXU_WEEKLY","percentageUsed":0.0342,"gxu":{"windowRefreshesAt":"2026-12-12T10:00:00.000000Z"}},
          {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.12,"gxu":{"windowRefreshesAt":"2026-12-09T10:00:00.000000Z"}}
        ]}},
        "if_extra_usage_enabled":{"rpcs":{"getUsageInfo":{"pools":[
          {"poolType":"GXU_WEEKLY","remainingCredits":"9001"}
        ]}}}
      }}},"path":[]}]
    """#

    private static let nestedPermissionBody = #"""
    [{"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":null}}}},"errors":[
      {"path":["viewer","if_can_see_usage_limits","rpcs","getUsageInfo"],"extensions":{"status":{"code":7}}}]}]
    """#

    private static let deferredUsage = #"""
    [{"data":{"viewer":{"status":{"featureGates":{"canSeeUsageLimits":true}}}},"path":[]},
     {"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"subscriptionTier":"TIER1","pools":[
       {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.08},
       {"poolType":"GXU_WEEKLY","percentageUsed":0.02}
     ]}}}}},"path":["viewer"]}]
    """#

    private static func deferredDenied(code: Int) -> String {
        #"""
        [{"data":{"viewer":{"status":{"featureGates":{"canSeeUsageLimits":true}}}},"path":[]},
         {"data":{"viewer":{"if_can_see_usage_limits":null}},"errors":[
           {"path":["viewer","if_can_see_usage_limits","rpcs","getUsageInfo"],
            "extensions":{"status":{"code":\#(code)}}}]}]
        """#
    }

    @Test
    func nestedUsageContainerMapsPools() throws {
        let usage = try #require(try GeminiAppUsageFetcher.parse(Self.nestedUsage))
        #expect(usage.windows.map(\.id) == ["gemini-app-5h", "gemini-app-weekly"])
        #expect(usage.windows.map(\.usedFraction) == [0.12, 0.0342])
        #expect(usage.plan == "Pro")
    }

    @Test
    func nestedPermissionAnswerReachesNextAccountSlot() async throws {
        let recorder = Recorder()
        let usage = try await Self.run([
            .init(status: 200, location: "", body: Self.nestedPermissionBody),
            .init(status: 200, location: "", body: Self.usageBody),
        ], recorder: recorder)
        #expect(usage.windows.first?.usedFraction == 0.24)
        #expect(await recorder.paths.count == 2)
    }

    @Test
    func deferredUsageChunkIsParsed() throws {
        let usage = try #require(try GeminiAppUsageFetcher.parse(Self.deferredUsage))
        #expect(usage.windows.map(\.usedFraction) == [0.08, 0.02])
    }

    @Test
    func deferredDeniedContainerReachesNextAccountSlot() async throws {
        let usage = try await Self.run([
            .init(status: 200, location: "", body: Self.deferredDenied(code: 7)),
            .init(status: 200, location: "", body: Self.usageBody),
        ])
        #expect(usage.windows.first?.usedFraction == 0.24)
    }

    @Test
    func deferredDeniedContainerWithOtherErrorStaysParseFailure() async {
        await #expect(throws: GeminiAppUsageFetcher.FetchError.parseFailed) {
            try await Self.run([.init(status: 200, location: "", body: Self.deferredDenied(code: 13))])
        }
    }

    @Test
    func legacyErrorPathDoesNotExcuseNestedNullUsage() async {
        let body = #"""
        [{"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":null}}}},"errors":[
          {"path":["viewer","rpcs","getUsageInfo"],"extensions":{"status":{"code":7}}}]}]
        """#
        await #expect(throws: GeminiAppUsageFetcher.FetchError.parseFailed) {
            try await Self.run([.init(status: 200, location: "", body: body)])
        }
    }

    @Test
    func emptyUsageLimitsContainerStaysParseFailure() async {
        await #expect(throws: GeminiAppUsageFetcher.FetchError.parseFailed) {
            try await Self.run([.init(
                status: 200, location: "", body: #"[{"data":{"viewer":{"if_can_see_usage_limits":{}}}}]"#)])
        }
    }
}
