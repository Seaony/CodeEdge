import Foundation
import Testing
@testable import CodeEdge

struct AlibabaCodingPlanTests {
    @Test
    func parsesFiveHourWeeklyAndMonthlyQuota() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let data = Data("""
        {
          "data": {
            "codingPlanInstanceInfos": [{"planName":"Alibaba Coding Plan Pro"}],
            "codingPlanQuotaInfo": {
              "per5HourUsedQuota":52,"per5HourTotalQuota":1000,
              "per5HourQuotaNextRefreshTime":1700000300000,
              "perWeekUsedQuota":800,"perWeekTotalQuota":5000,
              "perWeekQuotaNextRefreshTime":1700100000000,
              "perBillMonthUsedQuota":1200,"perBillMonthTotalQuota":20000,
              "perBillMonthQuotaNextRefreshTime":1701000000000
            }
          },
          "status_code":0
        }
        """.utf8)

        let usage = try AlibabaCodingPlanFetcher.parse(data: data, now: now)

        #expect(usage.windows.map(\.label) == ["5-hour", "Weekly", "Monthly"])
        #expect(usage.windows.map(\.usedFraction) == [0.052, 0.16, 0.06])
        #expect(usage.windows.first?.detail == "52 / 1000 used")
        #expect(usage.plan == "Pro")
    }

    @Test
    func activeInstanceDoesNotBorrowExpiredInstanceQuota() throws {
        let data = Data("""
        {
          "data": {"codingPlanInstanceInfos": [
            {"planName":"Expired Starter","status":"EXPIRED","codingPlanQuotaInfo":{"per5HourUsedQuota":7,"per5HourTotalQuota":100}},
            {"planName":"Active Pro","status":"VALID"}
          ]},
          "status_code":0
        }
        """.utf8)

        let usage = try AlibabaCodingPlanFetcher.parse(data: data)

        #expect(usage.windows.isEmpty)
        #expect(usage.plan == "Pro")
    }

    @Test
    func inactivePlanWithoutQuotaIsRejected() {
        let data = Data(#"{"data":{"codingPlanInstanceInfos":[{"planName":"Lite","status":"EXPIRED"}]},"status_code":0}"#.utf8)
        #expect(throws: UsageCollectionError.self) {
            try AlibabaCodingPlanFetcher.parse(data: data)
        }
    }

    @Test
    func expandsWrappedConsoleJSONBody() throws {
        let inner = #"{"data":{"codingPlanInstanceInfos":[{"planName":"Coding Plan Lite","status":"VALID","codingPlanQuotaInfo":{"per5HourUsedQuota":0,"per5HourTotalQuota":1000}}]},"statusCode":200}"#
        let wrapped = try JSONSerialization.data(withJSONObject: ["successResponse": ["body": inner]])

        let usage = try AlibabaCodingPlanFetcher.parse(data: wrapped)

        #expect(usage.plan == "Lite")
        #expect(usage.windows.first?.usedFraction == 0)
    }

    @Test
    func staleFiveHourResetIsShiftedIntoFuture() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let data = Data(#"{"data":{"codingPlanInstanceInfos":[{"planName":"Lite"}],"codingPlanQuotaInfo":{"per5HourUsedQuota":70,"per5HourTotalQuota":1200,"per5HourQuotaNextRefreshTime":1699999900000}},"status_code":0}"#.utf8)

        let usage = try AlibabaCodingPlanFetcher.parse(data: data, now: now)

        #expect(usage.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_700_017_900))
    }

    @Test
    func catalogUsesDocumentedCredentialAliasesAndRegions() {
        let descriptor = ProviderCatalog.byID[ProviderID(rawValue: "alibaba")]
        #expect(descriptor?.environmentKeys == [
            "ALIBABA_CODING_PLAN_API_KEY", "ALIBABA_QWEN_API_KEY",
            "DASHSCOPE_API_KEY", "ALIBABA_CODING_PLAN_COOKIE",
        ])
        #expect(AlibabaCodingPlanFetcher.Region.international.currentRegionID == "ap-southeast-1")
        #expect(AlibabaCodingPlanFetcher.Region.chinaMainland.currentRegionID == "cn-beijing")
        #expect(AlibabaCodingPlanFetcher.clean("'quoted-key'") == "quoted-key")
    }

    private static func cookie(_ name: String, _ value: String, domain: String, path: String = "/", ttl: TimeInterval = 3600) throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [
            .domain: domain, .path: path, .name: name, .value: value, .expires: Date().addingTimeInterval(ttl),
        ]))
    }

    @Test
    func browserSessionsIsolateIdenticallyNamedRegionalCookies() throws {
        let cookies = try ["aliyun.com", "alibabacloud.com"].flatMap { domain in
            try ["login_aliyunid_ticket", "login_aliyunid_pk"].map {
                try Self.cookie($0, domain, domain: ".\(domain)")
            }
        }
        #expect(AlibabaCodingPlanFetcher.isAuthenticated(cookies, region: .international))
        let mainland = cookies.filter { $0.domain.contains("aliyun.com") }
        #expect(!AlibabaCodingPlanFetcher.isAuthenticated(mainland, region: .international))
        #expect(AlibabaCodingPlanFetcher.isAuthenticated(mainland, region: .chinaMainland))
        let intl = try #require(AlibabaCodingPlanFetcher.Cookies(cookies: cookies, region: .international))
        #expect(intl.api == "login_aliyunid_pk=alibabacloud.com; login_aliyunid_ticket=alibabacloud.com")
        let cn = try #require(AlibabaCodingPlanFetcher.Cookies(cookies: cookies, region: .chinaMainland))
        #expect(cn.api == "login_aliyunid_pk=aliyun.com; login_aliyunid_ticket=aliyun.com")
    }

    @Test
    func requestHeadersAreScopedByUrlPathAndSkipLookalikeDomainsAndExpired() throws {
        let region = AlibabaCodingPlanFetcher.Region.international
        let cookies = [
            try Self.cookie("login_aliyunid_ticket", "t", domain: ".alibabacloud.com"),
            try Self.cookie("route", "rpc", domain: ".alibabacloud.com", path: "/data"),
            try Self.cookie("route", "info", domain: ".alibabacloud.com", path: "/tool"),
            try Self.cookie("route", "dash", domain: ".alibabacloud.com", path: region.dashboard.path),
            try Self.cookie("evil", "x", domain: ".evilalibabacloud.com"),
            try Self.cookie("old", "x", domain: ".alibabacloud.com", ttl: -60),
        ]
        let headers = try #require(AlibabaCodingPlanFetcher.Cookies(cookies: cookies, region: region))
        #expect(headers.api == "login_aliyunid_ticket=t; route=rpc")
        #expect(headers.userInfo == "login_aliyunid_ticket=t; route=info")
        #expect(headers.dashboard == "login_aliyunid_ticket=t; route=dash")
    }
}
