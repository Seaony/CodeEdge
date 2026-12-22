import Foundation
import Testing
@testable import CodeEdge

struct AlibabaTokenPlanTests {
    @Test
    func browserLoginCountsOnlyForTheSelectedRegion() {
        func cookies(domain: String, expires: Date = .distantFuture) -> [HTTPCookie] {
            ["login_aliyunid_ticket", "login_aliyunid_pk"].compactMap {
                HTTPCookie(properties: [
                    .name: $0, .value: "value", .domain: domain, .path: "/", .secure: "TRUE", .expires: expires,
                ])
            }
        }
        let china = cookies(domain: ".aliyun.com")
        #expect(AlibabaTokenPlanFetcher.authenticatedHeaders(china, region: .chinaMainland) != nil)
        #expect(AlibabaTokenPlanFetcher.authenticatedHeaders(china, region: .chinaMainlandPersonal) != nil)
        // 国际站只剩普通 Cookie 时，大陆站的登录票据不能让它看起来已登录。
        let mixed = china + [HTTPCookie(properties: [
            .name: "cna", .value: "x", .domain: ".alibabacloud.com", .path: "/",
        ])].compactMap { $0 }
        #expect(AlibabaTokenPlanFetcher.authenticatedHeaders(mixed, region: .international) == nil)
        let expired = cookies(domain: ".aliyun.com", expires: Date(timeIntervalSinceNow: -60))
        #expect(AlibabaTokenPlanFetcher.authenticatedHeaders(expired, region: .chinaMainland) == nil)
    }

    @Test
    func parsesCLIWindowsAsRatios() throws {
        let data = Data(#"{"per5HourPercentage":0.25,"per5HourResetTime":1700000000000,"per1WeekPercentage":0.6,"per1WeekResetTime":1700100000000}"#.utf8)
        let usage = try AlibabaTokenPlanFetcher.parseCLI(data: data)
        #expect(usage.windows.map(\.label) == ["5-hour", "7-day"])
        #expect(usage.windows.map(\.usedFraction) == [0.25, 0.6])
        #expect(usage.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test
    func personalSessionErrorsGiveMatchingRegionalLoginCommand() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codeedge-bl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("bl")
        func failure(_ region: AlibabaTokenPlanFetcher.Region, _ stderr: String) async throws -> String {
            try Data("#!/bin/sh\n/bin/cat <<'EOF' >&2\n\(stderr)\nEOF\nexit 3\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            do {
                _ = try await AlibabaTokenPlanFetcher.runCLI(
                    binary: binary.path, arguments: [], environment: [:], region: region)
                return ""
            } catch let error as AlibabaTokenPlanFetcher.LoginRequired {
                return error.command
            } catch {
                return "other"
            }
        }
        let expired = #"{"error":{"code":3,"message":"expired","hint":"Run 'bl auth login --oauth' to sign in."}}"#
        let legacy = #"{"error":{"code":3,"message":"none","hint":"Run `bl auth login --console`."}}"#
        let unrelated = #"{"error":{"code":1,"message":"Token Plan subscription has expired."}}"#
        #expect(try await failure(.chinaMainlandPersonal, expired) == "bl auth login --oauth")
        #expect(try await failure(.internationalPersonal, expired)
            == "bl auth login --oauth --console-site international")
        #expect(try await failure(.internationalPersonal, legacy)
            == "bl auth login --console --console-site international")
        #expect(try await failure(.chinaMainland, expired) == "other")
        #expect(try await failure(.international, expired) == "other")
        #expect(try await failure(.chinaMainlandPersonal, unrelated) == "other")
    }

    @Test
    func rejectsCLIPercentagePointsInsteadOfRatios() {
        let data = Data(#"{"per5HourPercentage":25}"#.utf8)
        #expect(throws: UsageCollectionError.self) {
            try AlibabaTokenPlanFetcher.parseCLI(data: data)
        }
    }

    @Test
    func parsesTeamSubscriptionCredits() throws {
        let data = Data(#"{"code":"200","successResponse":true,"data":{"Data":{"EquityList":[{"ProductName":"Team Pro","TotalValue":"10000","TotalSurplusValue":"6250","CycleEndTime":1701000000000}],"TotalCount":1}}}"#.utf8)
        let usage = try AlibabaTokenPlanFetcher.parseTeam(data: data)
        #expect(usage.plan == "Team Pro")
        #expect(usage.windows.count == 1)
        #expect(usage.windows[0].usedFraction == 0.375)
        #expect(usage.windows[0].detail == "3,750 / 10,000 credits used")
    }

    @Test
    func parsesPersonalRollingWindowsAndQuotaDetails() throws {
        let usageData = Data(#"{"successResponse":true,"data":{"per5HourPercentage":0.125,"per5HourResetTime":1700000000000,"per1WeekPercentage":0.4,"per1WeekResetTime":1700100000000}}"#.utf8)
        let subscription = Data(#"{"data":{"specCode":"pro"}}"#.utf8)
        let quota = Data(#"{"data":{"pro":{"five_hour":2000,"weekly":10000}}}"#.utf8)
        let usage = try AlibabaTokenPlanFetcher.parsePersonal(
            usageData: usageData, subscriptionData: subscription, quotaConfigData: quota
        )
        #expect(usage.plan == "Pro")
        #expect(usage.windows.map(\.usedFraction) == [0.125, 0.4])
        #expect(usage.windows.map(\.detail) == [
            AppLocalization.text("已用 250 / 2,000 Credits", "250 / 2,000 credits used"),
            AppLocalization.text("已用 4,000 / 10,000 Credits", "4,000 / 10,000 credits used"),
        ])
    }

    @Test
    func regionsMatchTeamAndPersonalContracts() {
        #expect(AlibabaTokenPlanFetcher.Region.allCases.map(\.rawValue) == [
            "intl", "cn", "intl-personal", "cn-personal",
        ])
        #expect(AlibabaTokenPlanFetcher.Region.international.productCode == "sfm_tokenplanteams_dp_intl")
        #expect(AlibabaTokenPlanFetcher.Region.chinaMainlandPersonal.productCode == "sfm_tokenplansolo_public_cn")
        #expect(AlibabaTokenPlanFetcher.cliArguments(region: .internationalPersonal) == [
            "console", "call", "--api", "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage",
            "--data", "{}", "--console-region", "ap-southeast-1",
            "--console-site", "international", "--output", "json",
        ])
    }

    @Test
    func teamCLIListsSeatsWithRegionalBaseURL() {
        #expect(AlibabaTokenPlanFetcher.cliArguments(region: .chinaMainland, pageNo: 2) == [
            "token-plan", "list-seats", "--page-no", "2", "--page-size", "10", "--output", "json",
        ])
        #expect(AlibabaTokenPlanFetcher.teamBaseURL(region: .international) == "https://dashscope-intl.aliyuncs.com")
        #expect(AlibabaTokenPlanFetcher.teamBaseURL(region: .chinaMainland) == "https://dashscope.aliyuncs.com")
    }

    @Test
    func teamCreditsAggregateDistinctSeatsAndUseCycleReset() throws {
        let usage = try parseSeats([
            seat("seat-a", total: 1000, remaining: 750),
            seat("seat-b", total: 2000, remaining: 1000),
        ])
        #expect(usage.plan == "Token Plan")
        #expect(usage.windows.count == 1)
        #expect(abs(usage.windows[0].usedFraction - 1250.0 / 3000) < 0.000_001)
        #expect(usage.windows[0].resetsAt == Date(timeIntervalSince1970: Self.cycleEnd / 1000))
        #expect(usage.windows[0].detail == AppLocalization.text("已用 1,250 / 3,000 Credits", "1,250 / 3,000 credits used"))
    }

    @Test
    func differentSeatCyclesOmitAggregateReset() throws {
        let usage = try parseSeats([seat("seat-a"), seat("seat-b", cycleEnd: Self.cycleEnd + 1000)])
        #expect(usage.windows.first?.resetsAt == nil)
        #expect(usage.windows.first?.usedFraction == 0.5)
    }

    @Test
    func teamSeatsWithoutUsableCreditsFailForBrowserFallback() throws {
        let nowMilliseconds = Self.now.timeIntervalSince1970 * 1000
        #expect(throws: UsageCollectionError.self) {
            try parseSeats([
                seat("refunded", status: "REFUNDED"),
                seat("expired", end: nowMilliseconds),
                seat("future", start: nowMilliseconds + 1),
            ])
        }
        #expect(throws: UsageCollectionError.self) { try parseSeats([]) }
        #expect(throws: UsageCollectionError.self) { try parseSeats([seat("empty", total: 0, remaining: 0)]) }
        #expect(throws: UsageCollectionError.self) { try parseSeats([seat("duplicate"), seat("duplicate")]) }
        for end in [Self.cycleStart, nowMilliseconds] {
            #expect(throws: UsageCollectionError.self) { try parseSeats([seat("seat-a", cycleEnd: end)]) }
        }
        for (total, remaining) in [(-1.0, 0.0), (100.0, -1.0), (100.0, 101.0)] {
            #expect(throws: UsageCollectionError.self) {
                try parseSeats([seat("seat-a", total: total, remaining: remaining)])
            }
        }
    }

    @Test
    func resourcePacksAreNotCombinedWithCreditEquities() throws {
        var seatObject = seat("seat-a")
        var equities = try #require(seatObject["EquityList"] as? [[String: Any]])
        var resource = equities[0]
        resource["EquityType"] = "RESOURCE_PACK"
        equities.append(resource)
        seatObject["EquityList"] = equities
        let withResource = seatObject
        #expect(try parseSeats([withResource]).windows.first?.detail
            == AppLocalization.text("已用 50 / 100 Credits", "50 / 100 credits used"))
        equities.append(equities[0])
        seatObject["EquityList"] = equities
        let duplicated = seatObject
        #expect(throws: UsageCollectionError.self) { try parseSeats([duplicated]) }
    }

    @Test
    func teamPagesRejectPersonalOutputFailedEnvelopesAndInconsistentPagination() throws {
        for data in try [
            Data(#"{"per1MonthPercentage":0.1}"#.utf8),
            pageData([], success: false),
            pageData([], total: 1001),
        ] {
            #expect(throws: UsageCollectionError.self) {
                try AlibabaTokenPlanFetcher.parseTeamSeatPage(data, pageNo: 1)
            }
        }
        let page = try AlibabaTokenPlanFetcher.parseTeamSeatPage(pageData([], total: 1), pageNo: 1)
        #expect(throws: UsageCollectionError.self) {
            try AlibabaTokenPlanFetcher.parseTeamSeats([page], now: Self.now)
        }
        #expect(throws: UsageCollectionError.self) {
            try AlibabaTokenPlanFetcher.parseTeamSeatPage(pageData([]), pageNo: 2)
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let cycleStart = 1_799_000_000_000.0
    private static let cycleEnd = 1_801_000_000_000.0

    private func parseSeats(_ seats: [[String: Any]]) throws -> ProviderUsage {
        let page = try AlibabaTokenPlanFetcher.parseTeamSeatPage(pageData(seats), pageNo: 1)
        return try AlibabaTokenPlanFetcher.parseTeamSeats([page], now: Self.now)
    }

    private func seat(
        _ id: String,
        total: Double = 100,
        remaining: Double = 50,
        status: String = "NORMAL",
        start: Double? = nil,
        end: Double? = nil,
        cycleEnd: Double? = nil
    ) -> [String: Any] {
        [
            "SeatId": id, "Status": status, "StartTime": start ?? Self.cycleStart,
            "EndTime": end ?? (Self.cycleEnd + 1_000_000_000),
            "EquityList": [[
                "EquityType": "CREDITS", "CycleStartTime": Self.cycleStart,
                "CycleEndTime": cycleEnd ?? Self.cycleEnd,
                "CycleTotalValue": total, "CycleSurplusValue": remaining,
            ]],
        ]
    }

    private func pageData(_ seats: [[String: Any]], total: Int? = nil, pageNo: Int = 1, success: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "Success": success,
            "Data": ["Items": seats, "Total": total ?? seats.count, "PageNo": pageNo, "PageSize": 10],
        ])
    }

    @Test
    func redirectNeverHandsOneConsoleHostTheOtherHostsCookie() throws {
        let gateway = try #require(URL(string: "https://bailian-cs.console.aliyun.com/data/api.json"))
        let dashboard = try #require(URL(string: "https://bailian.console.aliyun.com/"))
        func cookie(from source: URL, to target: URL) throws -> String? {
            var request = URLRequest(url: source)
            request.setValue("origin=1", forHTTPHeaderField: "Cookie")
            let response = try #require(HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil, headerFields: nil))
            var next = request
            next.url = target
            var routed: URLRequest?
            AlibabaTokenPlanFetcher.redirectDelegate(for: request).urlSession(
                URLSession.shared, task: URLSession.shared.dataTask(with: request),
                willPerformHTTPRedirection: response, newRequest: next
            ) { routed = $0 }
            return try #require(routed).value(forHTTPHeaderField: "Cookie")
        }
        #expect(try cookie(from: gateway, to: dashboard) == nil)
        #expect(try cookie(from: dashboard, to: gateway) == nil)
        #expect(try cookie(from: gateway, to: gateway.appending(path: "next")) == "origin=1")
    }

    @Test
    func catalogDoesNotAdvertiseUnsupportedAPIKey() {
        let descriptor = ProviderCatalog.byID[ProviderID(rawValue: "alibabatokenplan")]
        #expect(descriptor?.preferredSources == [.command, .cookie])
        #expect(descriptor?.environmentKeys == ["ALIBABA_TOKEN_PLAN_COOKIE"])
    }

    @Test
    func extractsAllSupportedSECTokenSpellings() {
        #expect(AlibabaTokenPlanFetcher.extractSECToken(#"{"secToken":"abc"}"#) == "abc")
        #expect(AlibabaTokenPlanFetcher.extractSECToken("var x = { sec_token: 'def' };") == "def")
        #expect(AlibabaTokenPlanFetcher.extractSECToken("SEC_TOKEN: \"ghi\"") == "ghi")
    }
}
