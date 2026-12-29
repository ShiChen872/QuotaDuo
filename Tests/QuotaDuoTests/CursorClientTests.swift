import Foundation
import Testing
@testable import QuotaDuo

private func makeJWT(payload: [String: Any]) -> String {
    let headerData = try! JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"])
    let payloadData = try! JSONSerialization.data(withJSONObject: payload)
    func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return "\(b64url(headerData)).\(b64url(payloadData)).signature"
}

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("QuotaDuoTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("CursorClient Grok Build CLI Support")
struct CursorClientTests {
    @Test("Loads active cursor::session from ~/.grok/auth.json and builds URL-encoded cookie")
    func loadsGrokCursorSession() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let jwt = makeJWT(payload: [
            "sub": "auth0|user_abc",
            "iss": "https://authentication.cursor.sh",
            "aud": "https://cursor.com",
            "exp": Int(now.timeIntervalSince1970) + 3600
        ])
        let authJSON: [String: Any] = [
            "cursor::session": [
                "key": jwt,
                "auth_mode": "oidc",
                "oidc_issuer": "https://cursor.com",
                "expires_at": "2027-02-01T00:56:16Z"
            ]
        ]
        let authURL = dir.appendingPathComponent("auth.json")
        try JSONSerialization.data(withJSONObject: authJSON).write(to: authURL)

        let loaded = CursorClient.loadGrokCursorSession(from: authURL, now: now)
        #expect(loaded != nil)
        #expect(loaded?.isExpired == false)
        #expect(loaded?.session.cookieValue.contains("auth0%7Cuser_abc%3A%3A") == true)
    }

    @Test("Ignores non-Cursor xAI entries in ~/.grok/auth.json")
    func ignoresNonCursorGrokEntries() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let xaiJWT = makeJWT(payload: [
            "sub": "xai-user-1",
            "iss": "https://auth.x.ai",
            "aud": "https://grok.com",
            "exp": 1_900_000_000
        ])
        let authJSON: [String: Any] = [
            "xai::session": [
                "key": xaiJWT,
                "auth_mode": "oauth",
                "oidc_issuer": "https://auth.x.ai"
            ]
        ]
        let authURL = dir.appendingPathComponent("auth.json")
        try JSONSerialization.data(withJSONObject: authJSON).write(to: authURL)

        #expect(CursorClient.loadGrokCursorSession(from: authURL) == nil)
    }

    @Test("Orders Grok auth before IDE DB when fresh, and IDE DB first when Grok token is expired")
    func ordersCandidatesByFreshness() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ideURL = dir.appendingPathComponent("state.vscdb")
        try Data("sqlite".utf8).write(to: ideURL)

        let freshJWT = makeJWT(payload: [
            "sub": "user_fresh",
            "iss": "https://authentication.cursor.sh",
            "aud": "https://cursor.com",
            "exp": Int(now.timeIntervalSince1970) + 7200
        ])
        let freshAuthURL = dir.appendingPathComponent("fresh_auth.json")
        try JSONSerialization.data(withJSONObject: [
            "cursor::session": ["key": freshJWT]
        ]).write(to: freshAuthURL)

        let freshOrder = CursorClient.buildSessionCandidates(
            envToken: nil,
            grokAuthURL: freshAuthURL,
            ideDBURL: ideURL,
            now: now
        )
        #expect(freshOrder.count == 2)
        if case .grokAuth(_, let expired) = freshOrder[0] {
            #expect(expired == false)
        } else {
            Issue.record("Expected fresh Grok auth first")
        }
        #expect(freshOrder[1] == .ideDatabase(ideURL))

        let expiredJWT = makeJWT(payload: [
            "sub": "user_old",
            "iss": "https://authentication.cursor.sh",
            "aud": "https://cursor.com",
            "exp": Int(now.timeIntervalSince1970) - 60
        ])
        let expiredAuthURL = dir.appendingPathComponent("expired_auth.json")
        try JSONSerialization.data(withJSONObject: [
            "cursor::session": ["key": expiredJWT]
        ]).write(to: expiredAuthURL)

        let expiredOrder = CursorClient.buildSessionCandidates(
            envToken: nil,
            grokAuthURL: expiredAuthURL,
            ideDBURL: ideURL,
            now: now
        )
        #expect(expiredOrder.count == 2)
        #expect(expiredOrder[0] == .ideDatabase(ideURL))
        if case .grokAuth(_, let expired) = expiredOrder[1] {
            #expect(expired == true)
        } else {
            Issue.record("Expected expired Grok auth second as fallback")
        }
    }

    @Test("Fallback helper retries next candidate on authUnavailable but propagates network errors")
    func fallbackBehavior() async throws {
        var tried: [String] = []
        let result = try await CursorClient.fetchWithFallback(candidates: ["grok", "ide"]) { name in
            tried.append(name)
            if name == "grok" {
                throw CursorError.authUnavailable("expired")
            }
            return "ok-\(name)"
        }
        #expect(result == "ok-ide")
        #expect(tried == ["grok", "ide"])

        var triedNet: [String] = []
        do {
            _ = try await CursorClient.fetchWithFallback(candidates: ["grok", "ide"]) { name -> String in
                triedNet.append(name)
                throw CursorError.requestFailed("HTTP 502")
            }
            Issue.record("Expected requestFailed to propagate without falling back")
        } catch let error as CursorError {
            if case .requestFailed(let msg) = error {
                #expect(msg == "HTTP 502")
            } else {
                Issue.record("Unexpected CursorError case")
            }
        }
        #expect(triedNet == ["grok"])
    }

    @Test("Sends the JWT as Bearer to api2 and the cookie to the web fallback")
    func backendRequests() throws {
        let jwt = makeJWT(payload: ["sub": "auth0|user_abc"])
        let session = try #require(CursorClient.makeSession(fromJWT: jwt))
        #expect(session.accessToken == jwt)

        let api = CursorClient.makeRequest(
            CursorClient.Backend.api.currentPeriodURL,
            method: "POST",
            session: session,
            backend: .api,
            body: Data("{}".utf8)
        )
        #expect(api.url?.host == "api2.cursor.sh")
        #expect(api.value(forHTTPHeaderField: "Authorization") == "Bearer \(jwt)")
        #expect(api.value(forHTTPHeaderField: "Connect-Protocol-Version") == "1")
        #expect(api.value(forHTTPHeaderField: "Cookie") == nil)

        let web = CursorClient.makeRequest(
            CursorClient.Backend.web.usageSummaryURL,
            method: "GET",
            session: session,
            backend: .web,
            body: nil
        )
        #expect(web.url?.host == "cursor.com")
        #expect(web.value(forHTTPHeaderField: "Cookie") == "WorkosCursorSessionToken=\(session.cookieValue)")
        #expect(web.value(forHTTPHeaderField: "Authorization") == nil)

        let env = CursorClient.CursorSession(cookieValue: "user_abc%3A%3A\(jwt)")
        #expect(env.accessToken == jwt)
        #expect(CursorClient.CursorSession(cookieValue: "opaque").accessToken == nil)
    }

    @Test("Treats 403 as a transient failure and 401 or the sign-in page as an expired session")
    func responseClassification() {
        #expect(CursorClient.responseError(status: 200, contentType: "application/json") == nil)
        for error in [
            CursorClient.responseError(status: 401, contentType: "application/json"),
            CursorClient.responseError(status: 200, contentType: "text/html; charset=utf-8")
        ] {
            #expect(error.map(AuthErrorDetector.isAuthUnavailable) == true)
        }
        let blocked = CursorClient.responseError(status: 403, contentType: "application/json")
        #expect(blocked != nil)
        #expect(blocked.map(AuthErrorDetector.isAuthUnavailable) == false)
    }

    @Test("Falls back to the web backend and only hides the card when both reject the session")
    func backendFallback() async throws {
        let recovered = try await CursorClient.fetchAcrossBackends(
            primary: { () async throws -> String in throw CursorError.requestFailed("HTTP 502") },
            fallback: { "web" }
        )
        #expect(recovered == "web")

        do {
            _ = try await CursorClient.fetchAcrossBackends(
                primary: { () async throws -> String in throw CursorError.authUnavailable("expired") },
                fallback: { throw CursorError.authUnavailable("expired") }
            )
            Issue.record("Expected auth failure")
        } catch {
            #expect(AuthErrorDetector.isAuthUnavailable(error))
        }

        var tried: [String] = []
        do {
            _ = try await CursorClient.fetchWithFallback(candidates: ["grok", "ide"]) { name -> String in
                tried.append(name)
                return try await CursorClient.fetchAcrossBackends(
                    primary: { throw CursorError.authUnavailable("expired") },
                    fallback: { throw CursorError.requestFailed("HTTP 403") }
                )
            }
            Issue.record("Expected failure")
        } catch {
            #expect(!AuthErrorDetector.isAuthUnavailable(error))
            #expect(error is CursorError)
        }
        #expect(tried == ["grok", "ide"])
    }

    @Test("Classifies Grok, Vega, and autoBucketModels into Cursor/Grok token pool")
    func tokenPoolClassification() throws {
        let payload: [String: Any] = [
            "aggregations": [
                [
                    "modelIntent": "grok-4.7-xhigh",
                    "inputTokens": "1000000",
                    "outputTokens": "500000",
                    "tier": 2
                ],
                [
                    "modelIntent": "custom-auto-model",
                    "inputTokens": "500000",
                    "tier": 1
                ],
                [
                    "modelIntent": "claude-opus-5-5-medium",
                    "inputTokens": "1000000",
                    "tier": 1
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let totals = CursorClient.decodeTokenTotals(
            from: data,
            autoBucketModels: ["custom-auto-model", "grok-4.7-xhigh"]
        )
        #expect(totals != nil)
        #expect(totals?.total == 3_000_000)
        #expect(totals?.cursor == 2_000_000)
        #expect(totals?.other == 1_000_000)
        #expect(totals?.detailLine == "Token 3M（Cursor/Grok 2M · 其他 1M）")
    }
}
