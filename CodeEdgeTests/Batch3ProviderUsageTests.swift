import Foundation
import Testing
@testable import CodeEdge

/// Meshy、Morse、Higgsfield 共用一个桩网络协议，所以整组串行执行。
@Suite(.serialized)
struct Batch3ProviderUsageTests {
    // MARK: Meshy

    @Test
    func meshyShowsTotalBalanceWithoutInventingQuota() throws {
        let usage = try MeshyUsageFetcher.parse(Data(#"{"balance":125,"monthly_credits":50,"permanent_credits":75}"#.utf8))
        #expect(usage.details.first { $0.id == "meshy-balance" }?.value == "125")
        #expect(usage.windows.isEmpty)
        #expect(usage.providerCost == nil)
        let zero = try MeshyUsageFetcher.parse(Data(#"{"balance":0}"#.utf8))
        #expect(zero.details.first { $0.id == "meshy-balance" }?.value == "0")
    }

    @Test(arguments: [
        "not-json", "[]", "{}", #"{"balance":null}"#, #"{"balance":"private-response-marker"}"#,
        #"{"balance":true}"#, #"{"balance":-1}"#, #"{"balance":0.5}"#, #"{"balance":9007199254740992}"#,
    ])
    func meshyInvalidBalanceFails(body: String) {
        #expect(throws: MeshyUsageError.parseFailure) { try MeshyUsageFetcher.parse(Data(body.utf8)) }
    }

    @Test
    func meshyRequestUsesBearerGETOnOfficialEndpoint() async throws {
        StubURLProtocol.reset(body: #"{"balance":7}"#)
        _ = try await MeshyUsageFetcher.fetch(apiKey: "msy_fixture", session: StubURLProtocol.session(), environment: [:])
        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.url?.absoluteString == "https://api.meshy.ai/openapi/v2/balance")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer msy_fixture")
        await #expect(throws: MeshyUsageError.missingCredentials) {
            try await MeshyUsageFetcher.fetch(apiKey: nil, session: StubURLProtocol.session(), environment: [:])
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test(arguments: [
        (401, MeshyUsageError.authenticationExpired), (403, .permissionDenied), (429, .rateLimited),
        (500, .providerUnavailable(500)), (404, .apiFailure(404)),
    ])
    func meshyHTTPFailuresAreClassified(status: Int, expected: MeshyUsageError) async {
        StubURLProtocol.reset(body: "private-response-marker", status: status)
        await #expect(throws: expected) {
            try await MeshyUsageFetcher.fetch(apiKey: "k", session: StubURLProtocol.session(), environment: [:])
        }
        #expect(expected.errorDescription?.contains("private-response-marker") == false)
    }

    // MARK: Morse

    private static let limitedKey = """
    {"spend_limit":{"limit_micros":3000000,"reset":"never","spent_micros":244598,"resets_at":null},
    "account":{"rate_limit_rpm":60},"spend_remaining":{"micros":2755402}}
    """
    private static let unlimitedKey = #"{"spend_limit":null,"account":{"balance_micros":1234567,"rate_limit_rpm":600}}"#

    private static func morseKey(limit: String, spent: String, remaining: String, reset: String = "never") -> String {
        """
        {"spend_limit":{"limit_micros":\(limit),"reset":"\(reset)","spent_micros":\(spent),
        "resets_at":\(reset == "never" ? "null" : "\"2026-12-01T00:00:00Z\"")},
        "account":{"rate_limit_rpm":60},"spend_remaining":{"micros":\(remaining)}}
        """
    }

    @Test
    func morseLimitedKeyShowsOwnSpendAndRemaining() throws {
        let usage = try MorseUsageFetcher.parse(Data(Self.limitedKey.utf8))
        let window = try #require(usage.windows.first)
        #expect(abs(window.usedFraction - 0.0815326666) < 0.000001)
        #expect(window.detail == "$0.24 / $3.00")
        #expect(window.resetsAt == nil)
        #expect(usage.details.first { $0.id == "morse-remaining" }?.value == "$2.76")
        #expect(usage.details.first { $0.id == "morse-limit-value" }?.value == "$3.00")
        #expect(usage.details.first { $0.id == "morse-balance" } == nil)
        #expect(usage.balance == nil)
        #expect(usage.providerCost == nil)
    }

    @Test
    func morseUnlimitedKeyShowsAccountBalanceOnly() throws {
        let usage = try MorseUsageFetcher.parse(Data(Self.unlimitedKey.utf8))
        #expect(usage.windows.isEmpty)
        #expect(usage.details.first { $0.id == "morse-balance" }?.value == "$1.23")
        #expect(usage.balance == "$1.23")
        #expect(usage.details.first { $0.id == "morse-remaining" } == nil)
    }

    @Test
    func morseResettingExhaustedAndZeroLimitsKeepHonestAmounts() throws {
        let monthly = try MorseUsageFetcher.parse(Data(Self.morseKey(limit: "5000000", spent: "1250000", remaining: "3750000", reset: "monthly").utf8))
        #expect(monthly.windows.first?.usedFraction == 0.25)
        #expect(monthly.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_796_083_200))
        #expect(monthly.details.first { $0.id == "morse-remaining" }?.value == "$3.75")
        let exhausted = try MorseUsageFetcher.parse(Data(Self.morseKey(limit: "3000000", spent: "3100000", remaining: "0").utf8))
        #expect(exhausted.windows.first?.usedFraction == 1)
        #expect(exhausted.details.first { $0.id == "morse-remaining" }?.value == "$0.00")
        let zero = try MorseUsageFetcher.parse(Data(Self.morseKey(limit: "0", spent: "0", remaining: "0").utf8))
        #expect(zero.windows.isEmpty)
        #expect(zero.details.first { $0.id == "morse-limit-value" }?.value == "$0.00")
    }

    @Test
    func morseAccountDebtRemainsNegative() throws {
        let usage = try MorseUsageFetcher.parse(Data(#"{"spend_limit":null,"account":{"balance_micros":-1250000}}"#.utf8))
        #expect(usage.details.first { $0.id == "morse-balance" }?.value == "-$1.25")
        #expect(usage.windows.isEmpty)
    }

    @Test(arguments: [
        "not-json", "[]", "{}", #"{"spend_limit":null,"account":{}}"#,
        #"{"spend_limit":[],"account":{"balance_micros":1000000}}"#,
        #"{"spend_limit":null,"account":{"balance_micros":"1000000"}}"#,
        #"{"spend_limit":null,"account":{"balance_micros":1000000.5}}"#,
        #"{"spend_limit":null,"account":{"balance_micros":true}}"#,
        // 有限额必须带剩余额度，不能自己算。
        #"{"spend_limit":{"limit_micros":3000000,"spent_micros":1000000,"reset":"never"}}"#,
        #"{"spend_limit":{"limit_micros":null,"spent_micros":0,"reset":"never"},"spend_remaining":{"micros":0}}"#,
        #"{"spend_limit":{"limit_micros":3000000,"spent_micros":"private-response-marker","reset":"never"},"spend_remaining":{"micros":0}}"#,
        #"{"spend_limit":{"limit_micros":3000000,"spent_micros":true,"reset":"never"},"spend_remaining":{"micros":0}}"#,
        #"{"spend_limit":{"limit_micros":3000000,"spent_micros":0,"reset":"never"},"spend_remaining":{"micros":-1}}"#,
    ])
    func morseMalformedResponsesFail(body: String) {
        #expect(throws: MorseUsageError.parseFailure) { try MorseUsageFetcher.parse(Data(body.utf8)) }
    }

    @Test
    func morseRequestUsesBearerGETOnFixedHost() async throws {
        StubURLProtocol.reset(body: Self.unlimitedKey)
        _ = try await MorseUsageFetcher.fetch(apiKey: "morse_fixture", session: StubURLProtocol.session(), environment: [:])
        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.url?.absoluteString == "https://inference.trymorse.ai/v1/key")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer morse_fixture")

        // 响应来自别的域名（被重定向）时拒绝。
        StubURLProtocol.reset(body: Self.unlimitedKey, responseURL: URL(string: "https://example.invalid/v1/key"))
        await #expect(throws: MorseUsageError.unexpectedRedirect) {
            try await MorseUsageFetcher.fetch(apiKey: "k", session: StubURLProtocol.session(), environment: [:])
        }
    }

    @Test(arguments: [
        (401, MorseUsageError.authenticationExpired), (403, .permissionDenied), (429, .rateLimited),
        (500, .providerUnavailable(500)), (404, .apiFailure(404)),
    ])
    func morseHTTPFailuresAreClassified(status: Int, expected: MorseUsageError) async {
        StubURLProtocol.reset(body: "private-response-marker", status: status)
        await #expect(throws: expected) {
            try await MorseUsageFetcher.fetch(apiKey: "k", session: StubURLProtocol.session(), environment: [:])
        }
    }

    // MARK: Higgsfield

    private static let workspace = "ac271652-abcd-433b-9204-2e64930d2d06"
    private static let validCredentials = #"{"access_token":"fixture","expires_at":4102444800,"token_type":"bearer","refresh_token":"private-marker"}"#

    private static func higgsfieldHome(credentials: String?, config: String?) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = home.appendingPathComponent(".config/higgsfield")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let credentials { try Data(credentials.utf8).write(to: directory.appendingPathComponent("credentials.json")) }
        if let config { try Data(config.utf8).write(to: directory.appendingPathComponent("config.json")) }
        return home
    }

    @Test
    func higgsfieldPublishesOnlyCreditsAndOptionalPlan() throws {
        let usage = try HiggsfieldUsageFetcher.parse(Data(#"{"credits":12.375,"subscription_plan_type":" plus ","email":"private@example.invalid"}"#.utf8))
        #expect(usage.details.first { $0.id == "higgsfield-balance" }?.value == "12.375")
        #expect(usage.plan == "plus")
        #expect(usage.windows.isEmpty)
        #expect(usage.providerCost == nil)
        let zero = try HiggsfieldUsageFetcher.parse(Data(#"{"credits":0,"subscription_plan_type":null}"#.utf8))
        #expect(zero.details.first { $0.id == "higgsfield-balance" }?.value == "0")
        #expect(zero.plan == nil)
    }

    @Test(arguments: [
        "private-marker", "null", "[]", "{}", #"{"credits":null}"#, #"{"credits":true}"#,
        #"{"credits":"private-marker"}"#, #"{"credits":-1}"#, #"{"credits":1e309}"#,
    ])
    func higgsfieldInvalidBalanceNeverBecomesZero(body: String) {
        #expect(throws: HiggsfieldUsageError.parseFailure) { try HiggsfieldUsageFetcher.parse(Data(body.utf8)) }
    }

    @Test
    func higgsfieldSessionReadsWorkspaceFromConfigAndEnvironmentWins() throws {
        let home = try Self.higgsfieldHome(credentials: Self.validCredentials, config: #"{"workspace_id":"\#(Self.workspace.uppercased())"}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = try HiggsfieldSession.read(environment: [:], home: home)
        #expect(session == HiggsfieldSession(token: "fixture", workspaceID: Self.workspace))

        let other = UUID().uuidString.lowercased()
        let overridden = try HiggsfieldSession.read(environment: ["HIGGSFIELD_WORKSPACE_ID": other], home: home)
        #expect(overridden.workspaceID == other)
        #expect(throws: HiggsfieldUsageError.invalidWorkspace) {
            try HiggsfieldSession.read(environment: ["HIGGSFIELD_WORKSPACE_ID": "invalid"], home: home)
        }
    }

    @Test
    func higgsfieldSessionWithoutConfigNeedsEnvironmentWorkspace() throws {
        let home = try Self.higgsfieldHome(credentials: Self.validCredentials, config: nil)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(throws: HiggsfieldUsageError.missingSession) { try HiggsfieldSession.read(environment: [:], home: home) }
        #expect(try HiggsfieldSession.read(environment: ["HIGGSFIELD_WORKSPACE_ID": Self.workspace], home: home).workspaceID == Self.workspace)
        try Data(#"{"workspace_id":"invalid"}"#.utf8).write(to: home.appendingPathComponent(".config/higgsfield/config.json"))
        #expect(throws: HiggsfieldUsageError.invalidWorkspace) { try HiggsfieldSession.read(environment: [:], home: home) }
    }

    @Test
    func higgsfieldExpiredAndInvalidCredentialsAreDistinguished() throws {
        let config = #"{"workspace_id":"\#(Self.workspace)"}"#
        let expired = try Self.higgsfieldHome(credentials: Self.validCredentials.replacingOccurrences(of: "4102444800", with: "1"), config: config)
        defer { try? FileManager.default.removeItem(at: expired) }
        #expect(throws: HiggsfieldUsageError.tokenExpired) { try HiggsfieldSession.read(environment: [:], home: expired) }
        #expect(HiggsfieldUsageError.tokenExpired.errorDescription?.contains("higgsfield auth login") == true)

        for invalid in [
            "{}", Self.validCredentials.replacingOccurrences(of: "bearer", with: "basic"),
            Self.validCredentials.replacingOccurrences(of: "fixture", with: "   "),
        ] {
            let home = try Self.higgsfieldHome(credentials: invalid, config: config)
            defer { try? FileManager.default.removeItem(at: home) }
            #expect(throws: HiggsfieldUsageError.missingSession) { try HiggsfieldSession.read(environment: [:], home: home) }
        }
        let none = try Self.higgsfieldHome(credentials: nil, config: config)
        defer { try? FileManager.default.removeItem(at: none) }
        #expect(throws: HiggsfieldUsageError.missingSession) { try HiggsfieldSession.read(environment: [:], home: none) }
    }

    @Test
    func higgsfieldRequestCarriesTokenAndWorkspaceHeader() async throws {
        let home = try Self.higgsfieldHome(credentials: Self.validCredentials, config: #"{"workspace_id":"\#(Self.workspace)"}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        StubURLProtocol.reset(body: #"{"credits":3,"subscription_plan_type":"pro"}"#)
        let usage = try await HiggsfieldUsageFetcher.fetch(session: StubURLProtocol.session(), environment: [:], home: home)
        let request = try #require(StubURLProtocol.lastRequest)
        #expect(request.url?.absoluteString == "https://fnf-api-gw.higgsfield.ai/fnf/developer/v2alpha/account/balance")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(request.value(forHTTPHeaderField: "hf-workspace-id") == Self.workspace)
        #expect(usage.plan == "pro")

        // 令牌过期时不发请求。
        let expired = try Self.higgsfieldHome(credentials: Self.validCredentials.replacingOccurrences(of: "4102444800", with: "1"), config: #"{"workspace_id":"\#(Self.workspace)"}"#)
        defer { try? FileManager.default.removeItem(at: expired) }
        StubURLProtocol.reset(body: "{}")
        await #expect(throws: HiggsfieldUsageError.tokenExpired) {
            try await HiggsfieldUsageFetcher.fetch(session: StubURLProtocol.session(), environment: [:], home: expired)
        }
        #expect(StubURLProtocol.requestCount == 0)
    }

    @Test(arguments: [
        (401, HiggsfieldUsageError.authenticationExpired), (403, .permissionDenied), (429, .rateLimited),
        (502, .providerUnavailable(502)), (422, .apiFailure(422)),
    ])
    func higgsfieldHTTPFailuresAreClassified(status: Int, expected: HiggsfieldUsageError) async throws {
        let home = try Self.higgsfieldHome(credentials: Self.validCredentials, config: #"{"workspace_id":"\#(Self.workspace)"}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        StubURLProtocol.reset(body: "private-marker", status: status)
        await #expect(throws: expected) {
            try await HiggsfieldUsageFetcher.fetch(session: StubURLProtocol.session(), environment: [:], home: home)
        }
        let message = expected.errorDescription ?? ""
        #expect(!message.contains("private-marker") && !message.contains("fixture"))
    }

    // MARK: 注册

    @Test
    func newProvidersAreRegisteredAndDefaultOff() {
        for id in ["meshy", "morse", "higgsfield"] {
            let descriptor = ProviderCatalog.byID[ProviderID(rawValue: id)]
            #expect(descriptor != nil)
            #expect(descriptor?.defaultEnabled == false)
        }
        #expect(ProviderCatalog.byID[ProviderID(rawValue: "meshy")]?.environmentKeys == ["MESHY_API_KEY"])
        #expect(ProviderCatalog.byID[ProviderID(rawValue: "morse")]?.environmentKeys == ["MORSE_API_KEY"])
    }
}

private nonisolated final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var responseURL: URL?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var requestCount = 0

    static func reset(body: String, status: Int = 200, responseURL: URL? = nil) {
        self.body = Data(body.utf8)
        self.status = status
        self.responseURL = responseURL
        lastRequest = nil
        requestCount = 0
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        Self.requestCount += 1
        let response = HTTPURLResponse(url: Self.responseURL ?? request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
