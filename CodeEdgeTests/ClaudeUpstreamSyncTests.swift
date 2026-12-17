import Foundation
import Testing
@testable import CodeEdge

struct ClaudeResetProgressSuffixTests {
    @Test
    func resetDateIgnoresWindowProgressSuffix() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Paris"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 9, minute: 45)))
        let weekly = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 17, hour: 8)))
        let session = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 13, minute: 30)))

        #expect(ClaudeCLIUsageFetcher.parseResetDate(
            "Resets Mar 17 at 8am (Europe/Paris) · day 2 of 7", now: now, expectedWindow: 7 * 86400
        ) == weekly)
        #expect(ClaudeCLIUsageFetcher.parseResetDate(
            "Resets 1:30pm (Europe/Paris) · 1h 15m of 5h", now: now, expectedWindow: 5 * 3600
        ) == session)
    }

    @Test
    func parsedPanelKeepsDescriptionAndResolvesDate() throws {
        let snapshot = try ClaudeCLIUsageFetcher.parse("""
        Current session
        █████████████                                      26% used
        Resets 1:30pm (Europe/Paris) · 1h 15m of 5h
        Current week (all models)
        ███████                                            14% used
        Resets Mar 17 at 8am (Europe/Paris) · day 2 of 7
        """)
        #expect(snapshot.sessionResetDescription == "Resets 1:30pm (Europe/Paris) · 1h 15m of 5h")
        #expect(snapshot.weeklyResetDescription == "Resets Mar 17 at 8am (Europe/Paris) · day 2 of 7")
        let now = Date()
        #expect(ClaudeCLIUsageFetcher.parseResetDate(
            snapshot.weeklyResetDescription, now: now, expectedWindow: 7 * 86400) != nil)
        #expect(ClaudeCLIUsageFetcher.parseResetDate(
            snapshot.sessionResetDescription, now: now, expectedWindow: 5 * 3600) != nil)
    }
}

struct ClaudeInstalledVersionTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "claude-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func touch(_ url: URL, _ text: String = "") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test
    func readsNativeAndHomebrewVersionedPaths() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let native = root.appending(path: "claude/versions/2.1.341")
        try touch(native)
        let link = root.appending(path: "bin/claude")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: native)
        #expect(ClaudeCLIUsageFetcher.installedVersion(binaryPath: link.path) == "2.1.341")

        let brew = root.appending(path: "Caskroom/claude-code/2.1.200/claude")
        try touch(brew)
        #expect(ClaudeCLIUsageFetcher.installedVersion(binaryPath: brew.path) == "2.1.200")
    }

    @Test
    func readsOfficialNpmPackageOnly() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let npm = root.appending(path: "lib/node_modules/@anthropic-ai/claude-code")
        try touch(npm.appending(path: "package.json"), #"{"name":"@anthropic-ai/claude-code","version":"2.1.99"}"#)
        try touch(npm.appending(path: "bin/claude"))
        #expect(ClaudeCLIUsageFetcher.installedVersion(binaryPath: npm.appending(path: "bin/claude").path) == "2.1.99")

        let other = root.appending(path: "other")
        try touch(other.appending(path: "package.json"), #"{"name":"something-else","version":"9.9.9"}"#)
        try touch(other.appending(path: "claude"))
        #expect(ClaudeCLIUsageFetcher.installedVersion(binaryPath: other.appending(path: "claude").path) == nil)
    }
}

@Suite(.serialized)
struct ClaudeWebOrganizationFallbackTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ path: String) { lock.withLock { storage.append(path) } }
        var paths: [String] { lock.withLock { storage } }
    }

    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var recorder: Recorder?
        nonisolated(unsafe) static var handler: (@Sendable (String) -> (Int, String))?
        override class func canInit(with _: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url!.path
            Self.recorder?.append(path)
            let (status, body) = Self.handler?(path) ?? (404, "{}")
            // 状态码 0 表示一直不回应，交给请求超时。
            if status == 0 { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private static let empty = #"{"five_hour":null,"seven_day":null}"#
    private static let team = #"{"five_hour":{"utilization":28},"seven_day":{"utilization":61}}"#

    private func load(
        organization: String = "",
        extraOrganizations: Int = 0,
        personalResponse: String = ClaudeWebOrganizationFallbackTests.empty,
        teamResponse: (Int, String) = (200, ClaudeWebOrganizationFallbackTests.team),
        spendOnlyPersonal: Bool = false,
        personalSpend: (Int, String)? = nil,
        teamSpend: (Int, String)? = nil
    ) async throws -> (ProviderUsage, [String]) {
        let recorder = Recorder()
        Stub.recorder = recorder
        Stub.handler = { path in
            switch path {
            case "/api/organizations":
                let extras = (0..<extraOrganizations).map {
                    #",{"uuid":"org-extra-\#($0)","capabilities":["chat"]}"#
                }.joined()
                return (200, #"""
                [{"uuid":"org-personal","capabilities":["chat"]},
                 {"uuid":"org-team","capabilities":["raven","chat"]},
                 {"uuid":"org-api","capabilities":["api","console_billing"]}\#(extras)]
                """#)
            case "/api/organizations/org-personal/usage": return (200, personalResponse)
            case "/api/organizations/org-team/usage": return teamResponse
            case "/api/organizations/org-personal/overage_spend_limit" where personalSpend != nil:
                return personalSpend!
            case "/api/organizations/org-team/overage_spend_limit" where teamSpend != nil:
                return teamSpend!
            case "/api/organizations/org-personal/overage_spend_limit" where spendOnlyPersonal:
                return (200, #"{"monthly_credit_limit":100000,"used_credits":4132,"currency":"USD","is_enabled":true}"#)
            case let path where path.hasPrefix("/api/organizations/org-extra-") && path.hasSuffix("/usage"):
                return (200, Self.empty)
            case "/api/account":
                return (200, #"""
                {"memberships":[
                  {"organization":{"uuid":"org-personal","rate_limit_tier":"default_claude_free"}},
                  {"organization":{"uuid":"org-team","rate_limit_tier":"default_claude_team",
                    "billing_type":"stripe_subscription"},"seat_tier":"team_standard"}]}
                """#)
            default: return (404, "{}")
            }
        }
        defer { Stub.recorder = nil; Stub.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        let usage = try await ClaudeWebUsageFetcher.fetch(
            cookie: "sk-ant-sid-test",
            organizationID: organization,
            descriptor: ProviderCatalog.byID[ProviderID(rawValue: "claude")]!,
            session: URLSession(configuration: configuration)
        )
        return (usage, recorder.paths)
    }

    @Test
    func emptyFreeOrganizationFallsBackToTeam() async throws {
        let (usage, paths) = try await load()
        #expect(usage.windows.map(\.label) == ["Session", "Weekly"])
        #expect(usage.windows.first?.usedFraction == 0.28)
        #expect(usage.plan == ClaudeWebUsageFetcher.accountPlan(
            from: Data(#"{"memberships":[{"organization":{"uuid":"org-team","rate_limit_tier":"default_claude_team","billing_type":"stripe_subscription"},"seat_tier":"team_standard"}]}"#.utf8),
            organizationID: "org-team"))
        #expect(usage.plan != nil)
        #expect(paths.filter { $0 == "/api/account" }.count == 1)
        #expect(!paths.contains { $0.contains("org-api") })
    }

    private static func duetBlock(reset: String, ends: String = "2100-01-09T07:59:59Z") -> String {
        #"{"maple_sundial":{"started":true,"limit_dollars":500,"remaining_dollars":375.25,"resets_at":"\#(reset)","ends_at":"\#(ends)"}}"#
    }

    @Test
    func activeDuetCreditKeepsItsOrganizationAndShowsAsOwnWindow() async throws {
        let (usage, paths) = try await load(personalResponse: Self.duetBlock(reset: "2099-12-12T14:00:00+00:00"))
        let duet = try #require(usage.additionalWindows.first { $0.id == "claude-duet-credit" })
        #expect(usage.state == .ready)
        #expect(usage.windows.isEmpty)
        #expect(abs(duet.usedFraction - 0.2495) < 1e-9)
        #expect(duet.detail == "$375.25 / $500.00")
        #expect(!paths.contains { $0.contains("org-team") })
    }

    @Test
    func expiredDuetCreditDoesNotBlockOrganizationFallback() async throws {
        let (usage, paths) = try await load(personalResponse: Self.duetBlock(reset: "2000-12-12T14:00:00Z"))
        #expect(paths.contains("/api/organizations/org-team/usage"))
        #expect(usage.windows.map(\.label) == ["Session", "Weekly"])
        #expect(!usage.additionalWindows.contains { $0.id == "claude-duet-credit" })
    }

    @Test
    func duetCreditExpiresBeforeResetWhenPromotionEndsSooner() throws {
        let data = Data(Self.duetBlock(reset: "2100-01-12T14:00:00Z", ends: "2100-01-09T07:59:59Z").utf8)
        let window = try #require(ClaudeWebUsageFetcher.duetWindow(from: data, now: Date()))
        #expect(window.resetsAt == ISO8601DateFormatter().date(from: "2100-01-09T07:59:59Z"))
        #expect(window.detail?.contains(AppLocalization.text("到期", "expires")) == true)
        #expect(ClaudeWebUsageFetcher.duetWindow(
            from: data, now: ISO8601DateFormatter().date(from: "2100-01-09T08:00:00Z")!) == nil)
    }

    @Test(arguments: [
        "null", "{}", "[]",
        #"{"started":false,"limit_dollars":500,"remaining_dollars":500,"resets_at":"2099-12-12T14:00:00Z","ends_at":"2100-01-09T07:59:59Z"}"#,
        #"{"started":true,"limit_dollars":500,"remaining_dollars":501,"resets_at":"2099-12-12T14:00:00Z","ends_at":"2100-01-09T07:59:59Z"}"#,
        #"{"started":true,"limit_dollars":0,"remaining_dollars":0,"resets_at":"2099-12-12T14:00:00Z","ends_at":"2100-01-09T07:59:59Z"}"#,
        #"{"started":true,"limit_dollars":500,"remaining_dollars":100,"resets_at":"not-a-date","ends_at":"2100-01-09T07:59:59Z"}"#,
    ])
    func invalidOrInactiveDuetCreditIsIgnored(block: String) {
        let data = Data(#"{"five_hour":{"utilization":12},"maple_sundial":\#(block)}"#.utf8)
        #expect(ClaudeWebUsageFetcher.duetWindow(from: data, now: Date()) == nil)
    }

    @Test
    func explicitOrganizationStaysAuthoritative() async throws {
        let (usage, paths) = try await load(organization: "org-personal")
        #expect(usage.state == .unavailable)
        #expect(!paths.contains { $0.contains("org-team") })
    }

    @Test
    func spendOnlyPrimaryDoesNotFallBack() async throws {
        let (usage, paths) = try await load(spendOnlyPersonal: true)
        #expect(usage.providerCost?.used == 41.32)
        #expect(!paths.contains { $0.contains("org-team") })
    }

    @Test
    func rateLimitStopsFallbackAndKeepsFirstResult() async throws {
        let (usage, paths) = try await load(extraOrganizations: 2, teamResponse: (429, "{}"))
        #expect(usage.state == .unavailable)
        #expect(!paths.contains { $0.contains("org-extra") })
    }

    @Test
    func fallbackStopsAfterFiveEligibleOrganizations() async throws {
        let (_, paths) = try await load(extraOrganizations: 6, teamResponse: (200, ClaudeWebOrganizationFallbackTests.empty))
        #expect(paths.filter { $0.hasSuffix("/usage") }.count == 5)
    }

    @Test
    func slowOptionalBillingKeepsRecoveredTeamQuota() async throws {
        let (usage, _) = try await load(teamSpend: (0, ""))
        #expect(usage.windows.first?.usedFraction == 0.28)
    }

    @Test
    func primaryBillingRateLimitStopsFurtherProbes() async throws {
        let (usage, paths) = try await load(personalSpend: (429, "{}"))
        #expect(usage.state == .unavailable)
        #expect(!paths.contains { $0.contains("org-team") })
        #expect(!paths.contains("/api/organizations/org-personal/prepaid/credits"))
    }
}
