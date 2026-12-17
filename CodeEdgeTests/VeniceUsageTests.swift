import Foundation
import Testing
@testable import CodeEdge

@Suite("Venice usage", .serialized)
struct VeniceUsageTests {
    @Test
    func mapsDiemAllocationExactly() throws {
        let usage = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"DIEM","balances":{"diem":90.5,"usd":null},"diemEpochAllocation":100}
        """)
        #expect(usage.windows[0].usedFraction == 0.095)
        #expect(usage.windows[0].detail == "DIEM 90.50 / 100.00 epoch allocation")
        #expect(usage.balance == "DIEM 90.50")
    }

    @Test
    func currencyPrecedenceMatchesReference() throws {
        let usd = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"USD","balances":{"diem":50,"usd":12.34},"diemEpochAllocation":100}
        """)
        #expect(usd.windows[0].detail == "$12.34 USD remaining")
        let bundled = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"BUNDLED_CREDITS","balances":{"diem":50,"usd":10},"diemEpochAllocation":100}
        """)
        #expect(bundled.windows[0].usedFraction == 0.5)
        #expect(bundled.windows[0].detail == "DIEM 50.00 / 100.00 epoch allocation")
    }

    @Test
    func acceptsStringNumbersAndClampsAllocationProgress() throws {
        let strings = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"DIEM","balances":{"diem":"90.50","usd":"25.75"},"diemEpochAllocation":"100"}
        """)
        #expect(strings.windows[0].usedFraction == 0.095)
        let over = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"DIEM","balances":{"diem":150,"usd":null},"diemEpochAllocation":100}
        """)
        #expect(over.windows[0].usedFraction == 0)
        #expect(over.windows[0].detail == "DIEM 150.00 / 100.00 epoch allocation")
    }

    @Test
    func fallsBackBetweenDiemUSDAndExhausted() throws {
        let diem = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"DIEM","balances":{"diem":50,"usd":null},"diemEpochAllocation":null}
        """)
        #expect(diem.windows[0].detail == "DIEM 50.00 remaining")
        let usd = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":null,"balances":{"diem":null,"usd":15.5},"diemEpochAllocation":null}
        """)
        #expect(usd.windows[0].detail == "$15.50 USD remaining")
        let empty = try Self.parse("""
        {"canConsume":true,"consumptionCurrency":"USD","balances":{"diem":0,"usd":0},"diemEpochAllocation":null}
        """)
        #expect(empty.windows[0].usedFraction == 1)
        #expect(empty.windows[0].detail == "No Venice API balance available")
    }

    @Test
    func nonConsumableAlwaysReportsExhausted() throws {
        let usage = try Self.parse("""
        {"canConsume":false,"consumptionCurrency":"USD","balances":{"diem":null,"usd":100},"diemEpochAllocation":null}
        """)
        #expect(usage.windows[0].usedFraction == 1)
        #expect(usage.windows[0].detail == "$100.00")
        #expect(usage.balance == "$100.00")
    }

    @Test
    func rejectsMalformedContracts() {
        #expect(throws: VeniceUsageError.invalidResponse) { _ = try VeniceUsageFetcher.parse(Data("[]".utf8)) }
        #expect(throws: VeniceUsageError.invalidField("canConsume")) {
            _ = try VeniceUsageFetcher.parse(Data(#"{"canConsume":"true","balances":{}}"#.utf8))
        }
        #expect(throws: VeniceUsageError.invalidField("balances")) {
            _ = try VeniceUsageFetcher.parse(Data(#"{"canConsume":true,"balances":[]}"#.utf8))
        }
        #expect(throws: VeniceUsageError.invalidField("balances.usd")) {
            _ = try VeniceUsageFetcher.parse(Data(#"{"canConsume":true,"balances":{"usd":"nope"}}"#.utf8))
        }
    }

    @Test
    func resolvesStoredKeyThenDocumentedAliases() {
        #expect(VeniceUsageFetcher.resolvedAPIKey(
            configured: " stored ",
            environment: ["VENICE_API_KEY": "environment"]
        ) == "stored")
        #expect(VeniceUsageFetcher.resolvedAPIKey(
            configured: nil,
            environment: ["VENICE_API_KEY": " 'primary' ", "VENICE_KEY": "fallback"]
        ) == "primary")
        #expect(VeniceUsageFetcher.resolvedAPIKey(configured: nil, environment: ["VENICE_KEY": " fallback "]) == "fallback")
    }

    @Test
    func fetchUsesExactBillingEndpointAndBearerToken() async throws {
        VeniceTestURLProtocol.handler = { request in
            #expect(request.url == VeniceUsageFetcher.endpoint)
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer venice-test")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            return (200, Data(#"{"canConsume":true,"consumptionCurrency":"USD","balances":{"diem":null,"usd":1},"diemEpochAllocation":null}"#.utf8))
        }
        defer { VeniceTestURLProtocol.handler = nil }
        let usage = try await VeniceUsageFetcher.fetch(apiKey: "venice-test", session: Self.session(), environment: [:])
        #expect(usage.windows[0].detail == "$1.00 USD remaining")
    }

    private static func fetchWithKeyFallback(_ rateLimits: String) async throws -> ProviderUsage {
        VeniceTestURLProtocol.handler = { request in
            if request.url == VeniceUsageFetcher.endpoint { return (401, Data("{}".utf8)) }
            #expect(request.url == VeniceUsageFetcher.keyBalanceEndpoint)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer venice-test")
            return (200, Data(rateLimits.utf8))
        }
        defer { VeniceTestURLProtocol.handler = nil }
        return try await VeniceUsageFetcher.fetch(apiKey: "venice-test", session: session(), environment: [:])
    }

    @Test(arguments: [401, 403])
    func inferenceKeyFallsBackToKeyBalance(billingStatus: Int) async throws {
        VeniceTestURLProtocol.handler = { request in
            if request.url == VeniceUsageFetcher.endpoint { return (billingStatus, Data("{}".utf8)) }
            return (200, Data(#"""
            {"data":{"accessPermitted":true,"apiTier":{"id":"paid","isCharged":true},
            "balances":{"USD":12.5,"DIEM":0,"BUNDLED_CREDITS":0},"keyExpiration":null,"rateLimits":[]}}
            """#.utf8))
        }
        defer { VeniceTestURLProtocol.handler = nil }
        let usage = try await VeniceUsageFetcher.fetch(apiKey: "venice-test", session: Self.session(), environment: [:])
        #expect(usage.windows[0].usedFraction == 0)
        #expect(usage.windows[0].detail == "$12.50 USD remaining")
    }

    @Test
    func keyBalanceFallbackPrefersDiemAndKeepsBlockedAndNegativeBalances() async throws {
        let diem = try await Self.fetchWithKeyFallback(
            #"{"data":{"accessPermitted":true,"balances":{"USD":5,"DIEM":3.5}}}"#
        )
        #expect(diem.windows[0].detail == "DIEM 3.50 remaining")
        let blocked = try await Self.fetchWithKeyFallback(
            #"{"data":{"accessPermitted":false,"balances":{"USD":0,"DIEM":3.5}}}"#
        )
        #expect(blocked.windows[0].usedFraction == 1)
        #expect(blocked.balance == "DIEM 3.50")
        let blockedUSD = try await Self.fetchWithKeyFallback(
            #"{"data":{"accessPermitted":false,"balances":{"USD":12.5,"DIEM":0}}}"#
        )
        #expect(blockedUSD.balance == "$12.50")
        let negative = try await Self.fetchWithKeyFallback(
            #"{"data":{"accessPermitted":false,"balances":{"USD":-0.25,"DIEM":0}}}"#
        )
        #expect(negative.balance == "-$0.25")
    }

    @Test
    func keyBalanceFallbackErrorsStayExact() async {
        VeniceTestURLProtocol.handler = { request in
            request.url == VeniceUsageFetcher.endpoint ? (401, Data("{}".utf8)) : (503, Data("{}".utf8))
        }
        defer { VeniceTestURLProtocol.handler = nil }
        await #expect(throws: VeniceUsageError.apiError(503)) {
            _ = try await VeniceUsageFetcher.fetch(apiKey: "k", session: Self.session(), environment: [:])
        }
        VeniceTestURLProtocol.handler = { _ in (403, Data("{}".utf8)) }
        await #expect(throws: VeniceUsageError.unauthorized) {
            _ = try await VeniceUsageFetcher.fetch(apiKey: "k", session: Self.session(), environment: [:])
        }
        // 服务端错误不走回退
        VeniceTestURLProtocol.handler = { request in
            #expect(request.url == VeniceUsageFetcher.endpoint)
            return (500, Data("{}".utf8))
        }
        await #expect(throws: VeniceUsageError.apiError(500)) {
            _ = try await VeniceUsageFetcher.fetch(apiKey: "k", session: Self.session(), environment: [:])
        }
    }

    private static func parse(_ json: String) throws -> ProviderUsage {
        try VeniceUsageFetcher.parse(Data(json.utf8)).toProviderUsage()
    }

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VeniceTestURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class VeniceTestURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
