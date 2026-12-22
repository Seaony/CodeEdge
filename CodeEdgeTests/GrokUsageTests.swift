import Foundation
import Testing
@testable import CodeEdge

@Suite("Grok usage", .serialized)
struct GrokUsageTests {
    @Test
    func routesOnlySupportedOAuthAndGrokSessionCredentials() {
        #expect(GrokCredentialRoute.resolve(" Bearer token-123 ") == .oauth("token-123"))
        #expect(GrokCredentialRoute.resolve("sso=session; other=value") == .cookie("sso=session; other=value"))
        #expect(GrokCredentialRoute.resolve("Cookie: other=value; sso-rw=write") == .cookie("other=value; sso-rw=write"))
        #expect(GrokCredentialRoute.resolve("xai-management-key") == .none)
        #expect(GrokCredentialRoute.resolve("other=value") == .cookie("other=value"))
        #expect(GrokCredentialRoute.resolve("   ") == .none)
    }

    @Test
    func authJSONPrefersUsableOIDCThenFallsBackToLegacy() throws {
        let preferred = try GrokCredentialsStore.parse(Data(#"""
        {
          "https://accounts.x.ai/sign-in":{"key":"legacy","auth_mode":"session"},
          "https://auth.x.ai::client":{"key":"oidc","auth_mode":"oidc","email":"a@example.com","team_id":"team","principal_type":" team ","expires_at":"2099-01-01T00:00:00Z"}
        }
        """#.utf8))
        #expect(preferred.accessToken == "oidc")
        #expect(preferred.email == "a@example.com")
        #expect(preferred.teamID == "team")
        #expect(preferred.isTeam)
        #expect(preferred.fallbackPlan == "SuperGrok")
        #expect(!preferred.isExpired)

        let fallback = try GrokCredentialsStore.parse(Data(#"""
        {
          "https://auth.x.ai::client":{"auth_mode":"oidc"},
          "https://accounts.x.ai/sign-in":{"key":"legacy","auth_mode":"session"}
        }
        """#.utf8))
        #expect(fallback.accessToken == "legacy")
        #expect(fallback.fallbackPlan == "session")
    }

    @Test
    func resolvesGrokHomeAndReadsOnlyItsAuthFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeEdge-Grok-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"https://auth.x.ai::client":{"key":"file-token"}}"#.utf8)
            .write(to: root.appendingPathComponent("auth.json"))
        #expect(GrokCredentialsStore.authURL(environment: ["GROK_HOME": root.path])
            == root.appendingPathComponent("auth.json"))
        #expect(GrokCredentialsStore.load(environment: ["GROK_HOME": root.path])?.accessToken == "file-token")
    }

    @Test
    func decodesCLIBillingAndComputesOnlyDocumentedMonthlyPercent() throws {
        let response = try JSONDecoder().decode(GrokBillingResponse.self, from: Data(#"""
        {
          "billingCycle":{"billingPeriodStart":"2026-05-01T00:00:00Z","billingPeriodEnd":"2026-06-01T00:00:00Z"},
          "monthlyLimit":{"val":1000},"usage":{"totalUsed":{"val":1250}}
        }
        """#.utf8))
        #expect(response.usedPercent == 100)
        #expect(response.windowMinutes == 31 * 24 * 60)
        #expect(response.resetsAt != nil)
        let missing = try JSONDecoder().decode(
            GrokBillingResponse.self,
            from: Data(#"{"usage":{"totalUsed":{"val":100}}}"#.utf8))
        #expect(missing.usedPercent == nil)
    }

    @Test
    func parsesCreditsProxyPercentRatioPlanResetAndUnknownUsage() throws {
        let direct = try GrokUsageFetcher.parseProxy(Data(#"""
        {
          "config":{"creditUsagePercent":62.5,"currentPeriod":{"end":"2099-01-01T00:00:00Z"},"subscriptionTier":"SUPERGROK_HEAVY"}
        }
        """#.utf8))
        #expect(direct.usedPercent == 62.5)
        #expect(direct.plan == "SuperGrok Heavy")
        #expect(direct.resetsAt != nil)

        let ratio = try GrokUsageFetcher.parseProxy(Data(#"""
        {
          "subscriptionTier":"SuperGrok","config":{"onDemandCap":{"val":80},"onDemandUsed":{"val":20},"billingPeriodEnd":"2099-01-01T00:00:00Z"}
        }
        """#.utf8))
        #expect(ratio.usedPercent == 25)
        #expect(ratio.plan == "SuperGrok")

        let unknown = try GrokUsageFetcher.parseProxy(Data(#"""
        {
          "config":{"currentPeriod":{"end":"2099-01-01T00:00:00Z"}}
        }
        """#.utf8))
        #expect(unknown.usedPercent == nil)
        #expect(throws: GrokUsageError.parseFailed) {
            _ = try GrokUsageFetcher.parseProxy(Data(#"{"config":{}}"#.utf8))
        }
    }

    @Test
    func parsesFramedAndRawGRPCPercentAndRejectsAuthenticationTrailer() throws {
        let raw = Self.percentPayload(33)
        #expect(try GrokUsageFetcher.parseGRPC(raw).usedPercent == 33)
        #expect(try GrokUsageFetcher.parseGRPC(Self.frame(raw)).usedPercent == 33)
        let trailers = Self.frame(Data("grpc-status:16\r\ngrpc-message:expired%20token\r\n".utf8), flags: 0x80)
        #expect(throws: GrokUsageError.invalidCredentials) {
            _ = try GrokUsageFetcher.parseGRPC(trailers)
        }
    }

    @Test
    func inferredNoUsageZeroIsMarkedUnpublished() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Self.noUsagePayload(reset: 1_900_000_000)
        let snapshot = try GrokUsageFetcher.parseGRPC(Self.frame(payload), now: now)
        #expect(snapshot.usedPercent == 0)
        #expect(!snapshot.percentWasPublished)
        #expect(snapshot.resetsAt == Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test
    func mapsAtMostOneCreditsWindowAndNeverCreatesOnDemandOrFakeUnknownWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let known = GrokUsageFetcher.providerUsage(
            snapshot: .init(usedPercent: 40, resetsAt: now.addingTimeInterval(6 * 86400), plan: "SUPERGROK_HEAVY"),
            credentials: nil,
            windowMinutes: nil,
            local: LocalTokenUsageSummary(
                today: DailyTokenUsage(tokens: 10, valueUSD: nil),
                last30Days: DailyTokenUsage(tokens: 20, valueUSD: nil),
                currentWeek: nil, last30DaysDaily: []),
            now: now,
            language: .english)
        #expect(known.windows.count == 1)
        #expect(known.windows[0].id == "grok-credits")
        #expect(known.windows[0].label == "Weekly")
        #expect(known.windows[0].usedFraction == 0.4)
        #expect(known.additionalWindows.isEmpty)
        #expect(known.plan == "SuperGrok Heavy")
        #expect(known.today?.tokens == 10)
        #expect(known.today?.valueUSD == nil)
        #expect(known.providerCost == nil)
        #expect(known.balance == nil)

        let unknown = GrokUsageFetcher.providerUsage(
            snapshot: .init(usedPercent: nil, resetsAt: now.addingTimeInterval(6 * 86400)),
            credentials: nil,
            windowMinutes: nil,
            local: nil,
            now: now,
            language: .english)
        #expect(unknown.windows.isEmpty)
        #expect(unknown.additionalWindows.isEmpty)
        #expect(unknown.message == "Grok billing did not report a usage percentage")
    }

    @Test
    func accountSourceUsesInjectedCLIAndDoesNotReachHTTPWithoutAuth() async throws {
        let recorder = GrokRequestRecorder()
        GrokTestURLProtocol.handler = { request in
            recorder.append(request)
            throw URLError(.badURL)
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .account,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:],
            cliLoader: { _ in
                try GrokUsageFetcher.parseCLIBilling(Data(#"""
                {
                  "billingCycle":{"billingPeriodStart":"2026-05-01T00:00:00Z","billingPeriodEnd":"2026-06-01T00:00:00Z"},
                  "monthlyLimit":{"val":100},"usage":{"totalUsed":{"val":50}}
                }
                """#.utf8))
            })
        #expect(usage.windows.count == 1)
        #expect(usage.windows[0].label == AppLocalization.text("每月", "Monthly"))
        #expect(usage.windows[0].usedFraction == 0.5)
        #expect(recorder.requests.isEmpty)
    }

    @Test
    func realCLITransportWaitsForInitializeThenSendsUnescapedBillingMethod() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeEdge-Grok-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("grok-fixture")
        let script = #"""
        #!/bin/sh
        IFS= read -r initialize
        case "$initialize" in *'"method":"initialize"'*) ;; *) exit 10 ;; esac
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
        IFS= read -r billing
        case "$billing" in *'"method":"_x.ai/billing"'*) ;; *) exit 11 ;; esac
        case "$billing" in *'\\/'*) exit 12 ;; esac
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"monthlyLimit":{"val":100},"usage":{"totalUsed":{"val":25}}}}'
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let usage = try await GrokUsageFetcher.fetch(
            source: .account,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_CLI_PATH": executable.path])
        #expect(usage.windows.count == 1)
        #expect(usage.windows[0].usedFraction == 0.25)
    }

    @Test
    func OAuthKnownProxyUsesExactRequestsAndSkipsGRPC() async throws {
        let recorder = GrokRequestRecorder()
        GrokTestURLProtocol.handler = { request in
            recorder.append(request)
            switch request.url?.path {
            case "/v1/billing":
                return (200, Data(#"{"config":{"creditUsagePercent":12,"currentPeriod":{"end":"2099-01-01T00:00:00Z"}}}"#.utf8), [:])
            case "/v1/settings":
                return (200, Data(#"{"subscription_tier_display":"SUPERGROK_HEAVY"}"#.utf8), [:])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .token,
            credential: "Bearer oauth-token",
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:])
        let requests = recorder.requests
        #expect(requests.count == 2)
        #expect(requests[0].url?.absoluteString == "https://cli-chat-proxy.grok.com/v1/billing?format=credits")
        #expect(requests[0].httpMethod == "GET")
        #expect(requests[0].timeoutInterval == 15)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer oauth-token")
        #expect(requests[0].value(forHTTPHeaderField: "x-xai-token-auth") == "xai-grok-cli")
        #expect(requests[0].value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(requests[0].value(forHTTPHeaderField: "User-Agent") == "CodexBar")
        #expect(requests[1].url?.absoluteString == "https://cli-chat-proxy.grok.com/v1/settings")
        #expect(requests[1].timeoutInterval == 2)
        #expect(usage.windows[0].usedFraction == 0.12)
        #expect(usage.plan == "SuperGrok Heavy")
    }

    @Test
    func OAuthProxyFailureFallsBackToExactGRPCBearerRequest() async throws {
        let recorder = GrokRequestRecorder()
        GrokTestURLProtocol.handler = { request in
            recorder.append(request)
            switch request.url?.host {
            case "cli-chat-proxy.grok.com":
                return request.url?.path == "/v1/settings"
                    ? (500, Data(), [:])
                    : (500, Data("down".utf8), [:])
            case "grok.com":
                return (200, Self.frame(Self.percentPayload(42)), [:])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .token,
            credential: "oauth-token",
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:])
        let grpc = try #require(recorder.requests.first { $0.url?.host == "grok.com" })
        #expect(grpc.url?.path == "/grok_api_v2.GrokBuildBilling/GetGrokCreditsConfig")
        #expect(grpc.httpMethod == "POST")
        #expect(grpc.httpBody == Data([0, 0, 0, 0, 2, 8, 0]))
        #expect(grpc.value(forHTTPHeaderField: "Authorization") == "Bearer oauth-token")
        #expect(grpc.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(grpc.value(forHTTPHeaderField: "Origin") == "https://grok.com")
        #expect(grpc.value(forHTTPHeaderField: "Referer") == "https://grok.com/?_s=usage")
        #expect(grpc.value(forHTTPHeaderField: "Content-Type") == "application/grpc-web+proto")
        #expect(grpc.value(forHTTPHeaderField: "x-grpc-web") == "1")
        #expect(grpc.value(forHTTPHeaderField: "x-user-agent") == "connect-es/2.1.1")
        #expect(usage.windows[0].usedFraction == 0.42)
    }

    @Test
    func validatedGRPCZeroKeepsTheWeeklyWindowWhenProxyOmitsUsage() async throws {
        GrokTestURLProtocol.handler = { request in
            switch request.url?.host {
            case "cli-chat-proxy.grok.com":
                if request.url?.path == "/v1/settings" { return (200, Data(#"{}"#.utf8), [:]) }
                return (200, Data(#"{"config":{"currentPeriod":{"end":"2099-01-01T00:00:00Z"}}}"#.utf8), [:])
            case "grok.com":
                return (200, Self.frame(Self.activeNoUsagePayload(reset: 1_900_000_000, start: 1_700_000_000, end: 2_000_000_000)), [:])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .token,
            credential: "oauth-token",
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:],
            now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(usage.windows.count == 1)
        #expect(usage.windows.first?.usedFraction == 0)
        #expect(usage.message == nil)
    }

    @Test
    func unvalidatedGRPCZeroIsNotPromotedToUsage() async throws {
        GrokTestURLProtocol.handler = { request in
            switch request.url?.host {
            case "cli-chat-proxy.grok.com":
                if request.url?.path == "/v1/settings" { return (200, Data(#"{}"#.utf8), [:]) }
                return (200, Data(#"{"config":{"currentPeriod":{"end":"2099-01-01T00:00:00Z"}}}"#.utf8), [:])
            case "grok.com":
                // 只有周期元数据、没有有效的当前周期，推断出的 0% 不可靠。
                return (200, Self.frame(Self.noUsagePayload(reset: 1_900_000_000)), [:])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .token,
            credential: "oauth-token",
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:],
            now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(usage.windows.isEmpty)
    }

    @Test
    func failedEnrichmentKeepsTheCLIWallet() async throws {
        GrokTestURLProtocol.handler = { request in
            switch request.url?.host {
            case "cli-chat-proxy.grok.com":
                return (200, Data(#"{}"#.utf8), [:])
            case "grok.com":
                return (200, Data("No personal team".utf8), ["grpc-status": "7", "grpc-message": "No personal team"])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .account,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_OAUTH_TOKEN": "environment-token"],
            now: Date(timeIntervalSince1970: 1_800_000_000),
            cliLoader: { _ in
                try GrokUsageFetcher.parseCLIBilling(Data(
                    #"{"config":{"prepaidBalance":{"val":1250}},"subscription_tier":"SuperGrok"}"#.utf8
                ))
            }
        )
        // 团队账号补充请求失败时仍显示 CLI 给出的钱包余额。
        #expect(usage.balance == "$12.50")
    }

    @Test
    func cliCreditsBillingWithOnlyWalletIsEnrichedWithZeroUsage() async throws {
        GrokTestURLProtocol.handler = { request in
            switch request.url?.host {
            case "cli-chat-proxy.grok.com":
                return (200, Data(#"{}"#.utf8), [:])
            case "grok.com":
                return (200, Self.frame(Self.activeNoUsagePayload(reset: 1_900_000_000, start: 1_700_000_000, end: 2_000_000_000)), [:])
            default:
                throw URLError(.badURL)
            }
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .account,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_OAUTH_TOKEN": "environment-token"],
            now: Date(timeIntervalSince1970: 1_800_000_000),
            cliLoader: { _ in
                try GrokUsageFetcher.parseCLIBilling(Data(
                    #"{"config":{"prepaidBalance":{"val":1250}},"subscription_tier":"SuperGrok"}"#.utf8
                ))
            })
        #expect(usage.plan == "SuperGrok")
        #expect(usage.balance == "$12.50")
        #expect(usage.windows.first?.usedFraction == 0)
    }

    @Test
    func cookieSourceSendsOnlyNormalizedGrokCookieAndExactGRPCHeaders() async throws {
        let recorder = GrokRequestRecorder()
        GrokTestURLProtocol.handler = { request in
            recorder.append(request)
            return (200, Self.frame(Self.percentPayload(7)), [:])
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .cookie,
            credential: "Cookie: other=x; sso=session",
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: [:])
        let request = try #require(recorder.requests.first)
        #expect(request.value(forHTTPHeaderField: "Cookie") == "other=x; sso=session")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(usage.windows[0].usedFraction == 0.07)
        #expect(usage.details.isEmpty)
    }

    @Test
    func cachedCookieIsClearedOnlyForAuthenticationFailure() async {
        let cleared = GrokStringBox()
        GrokTestURLProtocol.handler = { _ in (401, Data(), [:]) }
        await #expect(throws: GrokUsageError.missingCredentials) {
            _ = try await GrokUsageFetcher.fetch(
                source: .cookie,
                credential: nil,
                cachedCookie: "sso=stale",
                allowBrowserImport: false,
                session: Self.session(),
                environment: [:],
                cacheUpdate: { cleared.set($0) })
        }
        #expect(cleared.wasSet)
        GrokTestURLProtocol.handler = { _ in (500, Data(), [:]) }
        cleared.reset()
        await #expect(throws: GrokUsageError.self) {
            _ = try await GrokUsageFetcher.fetch(
                source: .cookie,
                credential: nil,
                cachedCookie: "sso=stale",
                allowBrowserImport: false,
                session: Self.session(),
                environment: [:],
                cacheUpdate: { cleared.set($0) })
        }
        #expect(!cleared.wasSet)
        GrokTestURLProtocol.handler = nil
    }

    @Test
    func automaticTriesCLIThenOAuthWithoutInventingAnotherWindow() async throws {
        let cliCalls = GrokIntBox()
        GrokTestURLProtocol.handler = { request in
            if request.url?.path == "/v1/settings" { return (200, Data(#"{}"#.utf8), [:]) }
            return (200, Data(#"{"config":{"creditUsagePercent":19}}"#.utf8), [:])
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .automatic,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_OAUTH_TOKEN": "environment-token"],
            cliLoader: { _ in
                cliCalls.increment()
                throw GrokUsageError.cliUnavailable
            })
        #expect(cliCalls.value == 1)
        #expect(usage.windows.count == 1)
        #expect(usage.windows[0].usedFraction == 0.19)
        #expect(usage.additionalWindows.isEmpty)
    }

    @Test
    func teamPrincipalDegradesToIdentityOnlyForExactNoPersonalTeamRPC() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeEdge-Grok-team-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"https://auth.x.ai::client":{"key":"team-token","email":"team@example.com","team_id":"team-123","principal_type":"Team"}}"#.utf8)
            .write(to: root.appendingPathComponent("auth.json"))
        GrokTestURLProtocol.handler = { request in
            if request.url?.path == "/v1/settings" {
                return (200, Data(#"{"subscription_tier_display":"SuperGrok"}"#.utf8), [:])
            }
            if request.url?.host == "cli-chat-proxy.grok.com" {
                return (500, Data(), [:])
            }
            let trailer = Self.frame(Data("grpc-status:9\r\ngrpc-message:no%20personal%20team\r\n".utf8), flags: 0x80)
            return (200, trailer, [:])
        }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .token,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_HOME": root.path])
        #expect(usage.windows.isEmpty)
        #expect(usage.plan == "SuperGrok")
        #expect(usage.details.isEmpty)
        #expect(usage.message == GrokUsageError.teamUsageUnsupported.errorDescription)
    }

    @Test
    func teamCLIUnsupportedMethodAlsoKeepsIdentityWithoutFakeQuota() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeEdge-Grok-team-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"https://auth.x.ai::client":{"key":"team-token","email":"team@example.com","principal_type":"Team"}}"#.utf8)
            .write(to: root.appendingPathComponent("auth.json"))
        GrokTestURLProtocol.handler = { _ in (200, Data(#"{}"#.utf8), [:]) }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .account,
            credential: nil,
            cachedCookie: nil,
            allowBrowserImport: false,
            session: Self.session(),
            environment: ["GROK_HOME": root.path],
            cliLoader: { _ in throw GrokUsageError.cliFailure("Method not found: x.ai/billing", code: -32601) })
        #expect(usage.windows.isEmpty)
        #expect(usage.details.isEmpty)
        #expect(usage.message == GrokUsageError.teamUsageUnsupported.errorDescription)
    }

    // 个人账号：ACP 的 _x.ai/billing 返回 -32601，改用 `grok usage --json`。
    private static func makeUsageFallbackCLI(usageLine: String) throws -> (root: URL, environment: [String: String]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeEdge-Grok-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("grok-fixture")
        let script = """
        #!/bin/sh
        if [ "$1" = "usage" ]; then
            printf '%s\\n' '\(usageLine)'
            exit 0
        fi
        IFS= read -r initialize
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{}}'
        IFS= read -r billing
        printf '%s\\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Method not found"}}'
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        // GROK_HOME 指向空目录，避免读到真实登录信息。
        return (root, ["GROK_CLI_PATH": executable.path, "GROK_HOME": root.path, "PATH": "/usr/bin:/bin"])
    }

    @Test
    func missingACPBillingRecoversWeeklyQuotaFromUsageCommand() async throws {
        let line = #"{"status":"ok","plan":"Super","period":"weekly","usedPercent":68.31,"resetsAt":"2099-01-01T00:00:00Z","partialFailure":null}"#
        let (root, environment) = try Self.makeUsageFallbackCLI(usageLine: line)
        defer { try? FileManager.default.removeItem(at: root) }
        let usage = try await GrokUsageFetcher.fetch(
            source: .account, credential: nil, cachedCookie: nil, allowBrowserImport: false,
            session: Self.session(), environment: environment)
        #expect(usage.windows.count == 1)
        #expect(abs(usage.windows[0].usedFraction - 0.6831) < 0.0001)
        #expect(usage.windows[0].label == AppLocalization.text("每周", "Weekly"))
        #expect(usage.plan == "Super")
    }

    @Test
    func automaticPrefersOAuthProxyOverUsageCommandRecovery() async throws {
        let line = #"{"status":"ok","period":"weekly","usedPercent":90,"partialFailure":null}"#
        let (root, base) = try Self.makeUsageFallbackCLI(usageLine: line)
        defer { try? FileManager.default.removeItem(at: root) }
        GrokTestURLProtocol.handler = { request in
            if request.url?.path == "/v1/settings" { return (200, Data(#"{}"#.utf8), [:]) }
            return (200, Data(#"{"config":{"creditUsagePercent":19}}"#.utf8), [:])
        }
        defer { GrokTestURLProtocol.handler = nil }
        var environment = base
        environment["GROK_OAUTH_TOKEN"] = "environment-token"
        let usage = try await GrokUsageFetcher.fetch(
            source: .automatic, credential: nil, cachedCookie: nil, allowBrowserImport: false,
            session: Self.session(), environment: environment)
        #expect(usage.windows[0].usedFraction == 0.19)
    }

    @Test
    func automaticFallsBackToUsageCommandOnlyAfterOtherSourcesFail() async throws {
        let line = #"{"status":"ok","period":"weekly","usedPercent":42,"partialFailure":null}"#
        let (root, environment) = try Self.makeUsageFallbackCLI(usageLine: line)
        defer { try? FileManager.default.removeItem(at: root) }
        let usage = try await GrokUsageFetcher.fetch(
            source: .automatic, credential: nil, cachedCookie: nil, allowBrowserImport: false,
            session: Self.session(), environment: environment)
        #expect(abs(usage.windows[0].usedFraction - 0.42) < 0.0001)
    }

    @Test
    func automaticCookieFailureStillReachesUsageCommandRecovery() async throws {
        let line = #"{"status":"ok","period":"weekly","usedPercent":42,"partialFailure":null}"#
        let (root, environment) = try Self.makeUsageFallbackCLI(usageLine: line)
        defer { try? FileManager.default.removeItem(at: root) }
        GrokTestURLProtocol.handler = { _ in (500, Data(), [:]) }
        defer { GrokTestURLProtocol.handler = nil }
        let usage = try await GrokUsageFetcher.fetch(
            source: .automatic, credential: "Cookie: sso=session", cachedCookie: nil, allowBrowserImport: false,
            session: Self.session(), environment: environment)
        #expect(abs(usage.windows[0].usedFraction - 0.42) < 0.0001)
    }

    @Test
    func invalidUsageCommandOutputKeepsTheMissingMethodError() async throws {
        let line = #"{"status":"ok","period":"weekly","usedPercent":101,"partialFailure":null}"#
        let (root, environment) = try Self.makeUsageFallbackCLI(usageLine: line)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect {
            _ = try await GrokUsageFetcher.fetch(
                source: .account, credential: nil, cachedCookie: nil, allowBrowserImport: false,
                session: Self.session(), environment: environment)
        } throws: { error in
            guard case let GrokUsageError.cliFailure(_, code) = error else { return false }
            return code == -32601
        }
    }

    @Test(arguments: ["0", "1", "0.0", "1.0"])
    func usageCommandAcceptsNumericZeroAndOne(literal: String) throws {
        let json = #"{"status":"ok","period":"weekly","usedPercent":\#(literal),"partialFailure":null}"#
        let snapshot = try #require(try GrokUsageFetcher.parseUsageCommand(Data(json.utf8)))
        #expect(snapshot.usedPercent == Double(literal))
        #expect(snapshot.windowMinutes == 10080)
    }

    @Test(arguments: ["true", "false", "null", "-1", "101", "\"50\""])
    func usageCommandRejectsInvalidPercent(literal: String) throws {
        let json = #"{"status":"ok","period":"weekly","usedPercent":\#(literal),"partialFailure":null}"#
        #expect(try GrokUsageFetcher.parseUsageCommand(Data(json.utf8)) == nil)
    }

    @Test
    func usageCommandRejectsPartialFailureAndNonOkStatus() throws {
        #expect(try GrokUsageFetcher.parseUsageCommand(Data(#"{"status":"ok","usedPercent":5,"partialFailure":{"x":1}}"#.utf8)) == nil)
        #expect(try GrokUsageFetcher.parseUsageCommand(Data(#"{"status":"error","usedPercent":5,"partialFailure":null}"#.utf8)) == nil)
        #expect(try GrokUsageFetcher.parseUsageCommand(Data(#"{"status":"ok","usedPercent":5}"#.utf8)) == nil)
    }

    @Test
    func usageCommandUnknownPeriodHasNoWindowLength() throws {
        let json = #"{"status":"ok","period":"monthly","usedPercent":5,"partialFailure":null}"#
        #expect(try #require(try GrokUsageFetcher.parseUsageCommand(Data(json.utf8))).windowMinutes == nil)
    }

    @Test
    func localUsageFileCountsTurnsThatSignalsCompactedAway() throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_787_079_600)).addingTimeInterval(12 * 3600)
        try Self.writeSignals(in: session, tokens: 100, modified: now)
        try Self.writeUsageTurns(in: session, turns: [(now, 4000), (now, 1000)], modified: now)

        let local = GrokLocalUsageScanner.scan(environment: ["GROK_HOME": home.path], now: now)

        #expect(local?.today?.tokens == 5000)
        #expect(local?.last30Days?.tokens == 5000)
    }

    @Test
    func localUsageTurnsLandOnTheirOwnDayInsideTheWindow() throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let calendar = Calendar.current
        let now = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_787_079_600)).addingTimeInterval(12 * 3600)
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let outside = try #require(calendar.date(byAdding: .day, value: -30, to: now))
        try Self.writeUsageTurns(in: session, turns: [(outside, 9000), (yesterday, 300), (now, 200)], modified: now)

        let local = GrokLocalUsageScanner.scan(environment: ["GROK_HOME": home.path], now: now)

        #expect(local?.today?.tokens == 200)
        #expect(local?.last30Days?.tokens == 500)
    }

    @Test
    func turnsOutsideTheWindowDoNotFallBackToFreshSignals() throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let outside = try #require(Calendar.current.date(byAdding: .day, value: -30, to: now))
        try Self.writeSignals(in: session, tokens: 100, modified: now)
        try Self.writeUsageTurns(in: session, turns: [(outside, 5000)], modified: now)

        let local = GrokLocalUsageScanner.scan(environment: ["GROK_HOME": home.path], now: now)

        #expect(local == nil)
    }

    @Test(arguments: ["not json", #"{"session":{}}"#, #"{"turns":[]}"#, #"{"turns":[{"totalTokens":5}]}"#])
    func unusableUsageFileFallsBackToSignals(contents: String) throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        try Self.writeSignals(in: session, tokens: 100, modified: now)
        try contents.write(to: session.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)

        let local = GrokLocalUsageScanner.scan(environment: ["GROK_HOME": home.path], now: now)

        #expect(local?.last30Days?.tokens == 100)
    }

    @Test
    func modelEndpointExplainsOnlyAMissingLogin() async throws {
        let (root, environment) = try Self.makeUsageFallbackCLI(usageLine: #"{"status":"modelEndpoint"}"#)
        defer { try? FileManager.default.removeItem(at: root) }
        GrokTestURLProtocol.handler = { _ in (500, Data("billing down".utf8), [:]) }
        defer { GrokTestURLProtocol.handler = nil }
        func fetch(_ source: ProviderSource, credential: String? = nil) async throws -> ProviderUsage {
            try await GrokUsageFetcher.fetch(
                source: source, credential: credential, cachedCookie: nil, allowBrowserImport: false,
                session: Self.session(), environment: environment,
                cliLoader: { _ in throw GrokUsageError.cliFailure("Method not found", code: -32601) })
        }
        await #expect(throws: GrokUsageError.modelEndpoint) { _ = try await fetch(.account) }
        await #expect(throws: GrokUsageError.modelEndpoint) { _ = try await fetch(.automatic) }
        // 有登录但账单接口报错时，保留那个更具体的错误。
        await #expect(throws: GrokUsageError.requestFailed(500, "billing down")) {
            _ = try await fetch(.automatic, credential: "oauth-token")
        }
    }

    @Test
    func localUsagePricesOnlyVerifiableTurns() throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        // 长上下文单次调用：10 万新输入、90 万缓存、5 万输出 = 0.4 + 0.9 + 0.6。
        let good = Self.turn(now, 1_050_000, model: "grok-4.7-build",
                             #""inputTokens":1000000,"cachedReadTokens":900000,"outputTokens":50000,"modelCalls":1,"costUsdTicks":1"#)
        try Self.writeRecords(in: session, [good], modified: now)
        #expect(try Self.scan(home, now).today?.valueUSD.map { abs($0 - 1.9) < 1e-9 } == true)

        let unpriceable = [
            #""inputTokens":200000,"cachedReadTokens":0,"outputTokens":0,"modelCalls":2"#,
            #""inputTokens":200000,"cachedReadTokens":0,"outputTokens":0"#,
            #""inputTokens":199999,"cachedReadTokens":200000,"outputTokens":1,"modelCalls":1"#,
            #""inputTokens":199999,"cachedReadTokens":true,"outputTokens":1,"modelCalls":1"#,
            #""inputTokens":199999,"outputTokens":1,"modelCalls":1"#,
            #""inputTokens":100,"cachedReadTokens":0,"outputTokens":1,"modelCalls":1"#,
            #""inputTokens":199999,"cachedReadTokens":0,"outputTokens":1,"cacheCreationTokens":1,"modelCalls":1"#,
        ]
        for (index, counters) in unpriceable.enumerated() {
            try Self.writeRecords(in: session, [good, Self.turn(now, 200_000, model: "grok-4.7", counters)],
                                  modified: now.addingTimeInterval(TimeInterval(index + 1)))
            let today = try #require(try Self.scan(home, now).today)
            #expect(today.tokens == 1_250_000)
            #expect(today.valueUSD == nil, "\(counters)")
            #expect(today.partialValueUSD.map { abs($0 - 1.9) < 1e-9 } == true, "\(counters)")
        }
    }

    @Test
    func localUsageCountsMigratedSessionsOnce() throws {
        let (home, legacy) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let modern = home.appendingPathComponent("agent-host/sessions/session-a")
        try FileManager.default.createDirectory(at: modern, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let priced = Self.turn(now, 100, model: "grok-4.7", #""inputTokens":100,"cachedReadTokens":0,"outputTokens":0"#)
        try Self.writeRecords(in: legacy, [priced, Self.turn(now, 40, model: "grok-4.7")], modified: now)
        try Self.writeRecords(in: modern, [Self.turn(now, 100, model: "grok-4.7")], modified: now)

        let local = try Self.scan(home, now)

        #expect(local.last30Days?.tokens == 140)
        // 旧目录那份带价格的副本要保留价格。
        #expect(local.last30Days?.partialValueUSD.map { abs($0 - 0.0002) < 1e-12 } == true)
        #expect(local.todayByModel?.map(\.tokens) == [140])
    }

    @Test
    func localUsageDoesNotCountSubagentTokensAlreadyInTheParent() throws {
        let (home, parent) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let child = home.appendingPathComponent("sessions/project/child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data(#"{"session_kind":"subagent_fork","parent_session_id":"session-a"}"#.utf8)
            .write(to: child.appendingPathComponent("summary.json"))
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        try Self.writeRecords(in: child, [
            Self.turn(now, 100, model: "grok-4.7", #""inputTokens":100,"cachedReadTokens":0,"outputTokens":0"#),
        ], modified: now)

        // 父轮次没有价格：Token 只算父轮次，金额补子代理的。
        try Self.writeRecords(in: parent, [Self.turn(now.addingTimeInterval(1800), 400, model: "grok-4.7")], modified: now)
        var local = try Self.scan(home, now.addingTimeInterval(1800))
        #expect(local.last30Days?.tokens == 400)
        #expect(local.last30Days?.valueUSD == nil)
        #expect(local.last30Days?.partialValueUSD.map { abs($0 - 0.0002) < 1e-12 } == true)

        // 父轮次已经计价：子代理的金额也不能再加。账本认不出具体并了哪一轮，金额只作下限。
        try Self.writeRecords(in: parent, [
            Self.turn(now.addingTimeInterval(10), 400, model: "grok-4.7", #""inputTokens":400,"cachedReadTokens":0,"outputTokens":0"#),
        ], modified: now.addingTimeInterval(1))
        local = try Self.scan(home, now)
        #expect(local.last30Days?.tokens == 400)
        #expect(local.last30Days?.partialValueUSD.map { abs($0 - 0.0008) < 1e-12 } == true)

        // 超过 30 分钟按续开的会话算，分开计。
        try Self.writeRecords(in: parent, [Self.turn(now.addingTimeInterval(1801), 400, model: "grok-4.7")], modified: now.addingTimeInterval(2))
        local = try Self.scan(home, now.addingTimeInterval(1801))
        #expect(local.last30Days?.tokens == 500)
        #expect(local.last30Days?.valueUSD == nil)
    }

    @Test
    func subagentWithUnreadableSummaryIsNotCountedOnTopOfItsParent() throws {
        let (home, parent) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let child = home.appendingPathComponent("sessions/project/child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let summary = child.appendingPathComponent("summary.json")
        try Data(#"{"session_kind":"subag"#.utf8).write(to: summary)
        let now = Date(timeIntervalSince1970: 1_787_079_600)
        let counters = #""inputTokens":100,"cachedReadTokens":0,"outputTokens":0"#
        try Self.writeRecords(in: child, [Self.turn(now, 100, model: "grok-4.7", counters)], modified: now)
        try Self.writeRecords(in: parent, [Self.turn(now.addingTimeInterval(10), 400, model: "grok-4.7")], modified: now)

        var local = try Self.scan(home, now)
        #expect(local.last30Days?.tokens == 400)
        #expect(local.last30Days?.valueUSD == nil)

        // 写完整之后要能重新读到，不能一直停在读失败的结果上。
        try Data(#"{"session_kind":"subagent","parent_session_id":"session-a"}"#.utf8).write(to: summary)
        local = try Self.scan(home, now)
        #expect(local.last30Days?.tokens == 400)
        #expect(local.last30Days?.partialValueUSD.map { abs($0 - 0.0002) < 1e-12 } == true)
    }

    @Test
    func localUsageDoesNotClaimZeroWhenSomethingCouldNotBeRead() throws {
        let (home, session) = try Self.makeGrokSession()
        defer { try? FileManager.default.removeItem(at: home) }
        let broken = home.appendingPathComponent("sessions/project/broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: broken.appendingPathComponent("usage.json"))
        let now = Date()
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: now))
        try Self.writeRecords(in: session, [
            Self.turn(yesterday, 100, model: "grok-4.7", #""inputTokens":100,"cachedReadTokens":0,"outputTokens":0"#),
        ], modified: now)

        let local = try Self.scan(home, now)

        #expect(local.today == nil)
        #expect(local.last30Days?.valueUSD == nil)
        #expect(local.last30Days?.partialValueUSD != nil)
    }

    private static func scan(_ home: URL, _ now: Date) throws -> LocalTokenUsageSummary {
        try #require(GrokLocalUsageScanner.scan(environment: ["GROK_HOME": home.path], now: now))
    }

    private static func turn(_ date: Date, _ tokens: Int, model: String, _ counters: String? = nil) -> String {
        let timestamp = ISO8601DateFormatter().string(from: date)
        let extra = counters.map { ",\($0)" } ?? ""
        return #"{"endedAt":"\#(timestamp)","totalTokens":\#(tokens),"primaryModelId":"\#(model)"\#(extra)}"#
    }

    private static func writeRecords(in session: URL, _ turns: [String], modified: Date) throws {
        let url = session.appendingPathComponent("usage.json")
        try Data(#"{"turns":[\#(turns.joined(separator: ","))]}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private static func makeGrokSession() throws -> (URL, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-local-\(UUID().uuidString)")
        let session = home.appendingPathComponent("sessions/project/session-a")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        return (home, session)
    }

    private static func writeSignals(in session: URL, tokens: Int, modified: Date) throws {
        let url = session.appendingPathComponent("signals.json")
        try JSONSerialization.data(withJSONObject: ["totalTokensBeforeCompaction": tokens]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    // 与 grok CLI 实际写出的 usage.json 一致，endedAt 带微秒。
    private static func writeUsageTurns(in session: URL, turns: [(Date, Int)], modified: Date) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'176+00:00'"
        let records: [[String: Any]] = turns.enumerated().map { index, turn in
            [
                "turnNumber": index + 1,
                "endedAt": formatter.string(from: turn.0),
                "totalTokens": turn.1,
                "costUsdTicks": 10_000_000_000,
                "primaryModelId": "grok-test",
            ]
        }
        let url = session.appendingPathComponent("usage.json")
        try JSONSerialization.data(withJSONObject: ["sessionId": "session-a", "turns": records]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GrokTestURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private nonisolated static func percentPayload(_ percent: Float) -> Data {
        var data = Data([0x0D])
        var bits = percent.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        return data
    }

    private nonisolated static func noUsagePayload(reset: UInt64) -> Data {
        let resetMessage = Data([0x08]) + Self.varint(reset)
        let periodMessage = Data([0x08, 0x01])
        var inner = Data([0x2A]) + Self.varint(UInt64(resetMessage.count)) + resetMessage
        inner += Data([0x32]) + Self.varint(UInt64(periodMessage.count)) + periodMessage
        return Data([0x0A]) + Self.varint(UInt64(inner.count)) + inner
    }

    // 带有效当前周期（状态 1、开始早于现在、结束晚于现在）的无用量响应。
    private nonisolated static func activeNoUsagePayload(reset: UInt64, start: UInt64, end: UInt64) -> Data {
        func message(_ field: UInt8, _ body: Data) -> Data { Data([field]) + Self.varint(UInt64(body.count)) + body }
        let resetMessage = Data([0x08]) + Self.varint(reset)
        let period = Data([0x08, 0x01])
            + message(0x12, Data([0x08]) + Self.varint(start))
            + message(0x1A, Data([0x08]) + Self.varint(end))
        let inner = message(0x2A, resetMessage) + message(0x42, period)
        return message(0x0A, inner)
    }

    private nonisolated static func frame(_ payload: Data, flags: UInt8 = 0) -> Data {
        let count = UInt32(payload.count).bigEndian
        var data = Data([flags])
        withUnsafeBytes(of: count) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    private nonisolated static func varint(_ input: UInt64) -> Data {
        var value = input
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value != 0
        return Data(bytes)
    }
}

private nonisolated final class GrokRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { storage } }
    func append(_ request: URLRequest) {
        var recorded = request
        if recorded.httpBody == nil, let stream = recorded.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            recorded.httpBody = data
        }
        lock.withLock { storage.append(recorded) }
    }
}

private nonisolated final class GrokStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storageWasSet = false
    var wasSet: Bool { lock.withLock { storageWasSet } }
    func set(_: String?) { lock.withLock { storageWasSet = true } }
    func reset() { lock.withLock { storageWasSet = false } }
}

private nonisolated final class GrokIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.withLock { storage } }
    func increment() { lock.withLock { storage += 1 } }
}

private final class GrokTestURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data, [String: String]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data, headers) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
