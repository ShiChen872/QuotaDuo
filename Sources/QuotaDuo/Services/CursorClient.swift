import CommonCrypto
import Foundation
import Security
import SQLite3

struct CursorClient: Sendable {
    private let maximumPayloadSize = 1_048_576

    /// `api2.cursor.sh` is the backend the desktop client uses with a Bearer JWT.
    /// `cursor.com` sits behind Vercel and intermittently answers the same session with 403,
    /// so the cookie-based web dashboard is only the fallback.
    enum Backend: Sendable {
        case api
        case web

        var usageSummaryURL: URL {
            switch self {
            case .api: URL(string: "https://api2.cursor.sh/auth/usage-summary")!
            case .web: URL(string: "https://cursor.com/api/usage-summary")!
            }
        }

        var currentPeriodURL: URL {
            switch self {
            case .api: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!
            case .web: URL(string: "https://cursor.com/api/dashboard/get-current-period-usage")!
            }
        }

        var aggregatedUsageURL: URL {
            switch self {
            case .api: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetAggregatedUsageEvents")!
            case .web: URL(string: "https://cursor.com/api/dashboard/get-aggregated-usage-events")!
            }
        }

        var planInfoURL: URL {
            switch self {
            case .api: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetPlanInfo")!
            case .web: URL(string: "https://cursor.com/api/dashboard/get-plan-info")!
            }
        }
    }

    /// Local credential probe (no network, no Keychain prompt).
    func isConfigured() -> Bool {
        if let env = ProcessInfo.processInfo.environment["CURSOR_SESSION_TOKEN"], !env.isEmpty {
            return true
        }
        if Self.loadGrokCursorSession(from: grokAuthFileURL()) != nil {
            return true
        }
        return FileManager.default.fileExists(atPath: ideDatabaseURL().path)
    }

    func fetch() async throws -> ProviderUsage {
        let candidates = sessionCandidates()
        guard !candidates.isEmpty else {
            throw CursorError.authUnavailable(
                "未找到 Cursor / Grok CLI 本地登录状态，请先登录 Cursor 或运行 grok login"
            )
        }
        return try await Self.fetchWithFallback(candidates: candidates) { candidate in
            let session = try self.resolveSession(candidate)
            return try await self.fetchUsage(session: session)
        }
    }

    static func fetchWithFallback<Candidate, Output>(
        candidates: [Candidate],
        attempt: (Candidate) async throws -> Output
    ) async throws -> Output {
        var lastAuthError: Error?
        for candidate in candidates {
            do {
                return try await attempt(candidate)
            } catch let unconfirmed as UnconfirmedAuthFailure {
                lastAuthError = unconfirmed.underlying
                continue
            } catch {
                if isAuthFailure(error) {
                    if lastAuthError == nil || isAuthFailure(lastAuthError!) {
                        lastAuthError = error
                    }
                    continue
                }
                throw error
            }
        }
        throw lastAuthError ?? CursorError.authUnavailable(
            "Cursor / Grok 会话已失效，请重新登录 Cursor 或运行 grok login"
        )
    }

    static func decodeTokenTotals(
        from data: Data,
        autoBucketModels: [String]? = nil
    ) -> (total: Double, cursor: Double, other: Double, detailLine: String?)? {
        guard let totals = TokenTotals(decoding: data, autoBucketModels: autoBucketModels) else {
            return nil
        }
        return (totals.total, totals.cursor, totals.other, totals.detailLine())
    }

    private func fetchUsage(session: CursorSession) async throws -> ProviderUsage {
        guard session.accessToken != nil else {
            return try await fetchUsage(session: session, backend: .web)
        }
        return try await Self.fetchAcrossBackends(
            primary: { try await self.fetchUsage(session: session, backend: .api) },
            fallback: { try await self.fetchUsage(session: session, backend: .web) }
        )
    }

    /// Falls back to the web dashboard when the desktop backend cannot serve this session.
    /// Only reports an auth failure when both backends reject the session, so a blocked
    /// web request keeps the last successful reading on screen.
    static func fetchAcrossBackends<Output>(
        primary: () async throws -> Output,
        fallback: () async throws -> Output
    ) async throws -> Output {
        do {
            return try await primary()
        } catch let primaryError {
            if primaryError is CancellationError || Task.isCancelled {
                throw primaryError
            }
            do {
                return try await fallback()
            } catch let fallbackError {
                if isAuthFailure(primaryError) {
                    if isAuthFailure(fallbackError) {
                        throw fallbackError
                    }
                    throw UnconfirmedAuthFailure(underlying: fallbackError)
                }
                throw primaryError
            }
        }
    }

    private func fetchUsage(session: CursorSession, backend: Backend) async throws -> ProviderUsage {
        let now = Date.now

        async let summaryOutcome: Result<Data, Error> = {
            do {
                return .success(
                    try await self.request(backend.usageSummaryURL, method: "GET", session: session, backend: backend, body: nil)
                )
            } catch {
                return .failure(error)
            }
        }()
        async let periodOutcome: Result<Data, Error> = {
            do {
                return .success(
                    try await self.request(
                        backend.currentPeriodURL,
                        method: "POST",
                        session: session,
                        backend: backend,
                        body: Data("{}".utf8)
                    )
                )
            } catch {
                return .failure(error)
            }
        }()
        async let aggregatedDataOutcome: Data? = {
            do {
                return try await self.request(
                    backend.aggregatedUsageURL,
                    method: "POST",
                    session: session,
                    backend: backend,
                    body: Data("{\"teamId\":0}".utf8)
                )
            } catch {
                return nil
            }
        }()

        let (summaryResult, periodResult, aggregatedData) = await (
            summaryOutcome,
            periodOutcome,
            aggregatedDataOutcome
        )

        var authFailures: [Error] = []
        var requestFailures: [Error] = []

        let summary: UsageSummary?
        switch summaryResult {
        case .success(let data):
            summary = try? JSONDecoder().decode(UsageSummary.self, from: data)
        case .failure(let error):
            summary = nil
            if Self.isAuthFailure(error) {
                authFailures.append(error)
            } else {
                requestFailures.append(error)
            }
        }

        let period: CurrentPeriodUsage?
        switch periodResult {
        case .success(let data):
            period = try? JSONDecoder().decode(CurrentPeriodUsage.self, from: data)
        case .failure(let error):
            period = nil
            if Self.isAuthFailure(error) {
                authFailures.append(error)
            } else {
                requestFailures.append(error)
            }
        }

        var lines: [UsageLine] = []
        var planName: String?
        var detail: String?
        let resetAt = period?.billingCycleEnd ?? summary?.billingCycleEnd

        planName = summary?.membershipType?.capitalized
            ?? period?.planUsage?.planName?.capitalized

        // --- Prefer usage-summary plan bucket (most stable for Pro) ---
        if let plan = summary?.individualUsage?.plan {
            let limitCents = plan.limit
            let usedPct = plan.totalPercentUsed
                ?? plan.percentUsed
                ?? percent(used: plan.used, limit: limitCents)

            if let usedPct {
                let money: String?
                if let split = bonusSplit(summaryPlan: plan, periodPlan: nil) {
                    money = split.subtitle
                    detail = split.detail
                } else if let usedCents = resolvedUsedCents(
                    reportedUsed: plan.used,
                    remaining: plan.remaining,
                    limit: limitCents,
                    percentUsed: usedPct
                ), let limitCents {
                    let text = "\(formatCents(usedCents)) / \(formatCents(limitCents))"
                    money = text
                    detail = "已用 \(text)"
                } else if let remaining = plan.remaining {
                    money = "剩余 \(formatCents(remaining))"
                    detail = money
                } else {
                    money = nil
                }
                lines.append(
                    UsageLine(
                        label: "Plan",
                        usedPercent: usedPct.clampedPercent,
                        resetsAt: resetAt ?? plan.billingCycleEnd,
                        subtitle: money
                    )
                )
            }

            if let auto = plan.autoPercentUsed {
                lines.append(
                    UsageLine(
                        label: "Auto",
                        usedPercent: auto.clampedPercent,
                        resetsAt: resetAt,
                        subtitle: nil
                    )
                )
            }
            if let api = plan.apiPercentUsed {
                lines.append(
                    UsageLine(
                        label: "API",
                        usedPercent: api.clampedPercent,
                        resetsAt: resetAt,
                        subtitle: nil
                    )
                )
            }
        }

        // --- Enrich / fallback from get-current-period-usage ---
        if let period {
            if let plan = period.planUsage {
                planName = plan.planName?.capitalized ?? planName

                let usedCents = plan.totalSpend ?? plan.includedSpend
                let limitCents = plan.limit
                let usedPct = plan.totalPercentUsed
                    ?? plan.percentUsed
                    ?? percent(used: usedCents, limit: limitCents)

                if !lines.contains(where: { $0.label == "Plan" }), let usedPct {
                    let money: String?
                    if let split = bonusSplit(summaryPlan: summary?.individualUsage?.plan, periodPlan: plan) {
                        money = split.subtitle
                        detail = split.detail
                    } else if let usedCents, let limitCents {
                        let text = "\(formatCents(usedCents)) / \(formatCents(limitCents))"
                        money = text
                        detail = detail ?? "已用 \(text)"
                    } else {
                        money = nil
                    }
                    lines.append(
                        UsageLine(
                            label: "Plan",
                            usedPercent: usedPct.clampedPercent,
                            resetsAt: resetAt,
                            subtitle: money
                        )
                    )
                } else if let split = bonusSplit(summaryPlan: summary?.individualUsage?.plan, periodPlan: plan) {
                    detail = split.detail
                    if let idx = lines.firstIndex(where: { $0.label == "Plan" }) {
                        let old = lines[idx]
                        lines[idx] = UsageLine(
                            label: old.label,
                            usedPercent: old.usedPercent,
                            resetsAt: old.resetsAt ?? resetAt,
                            subtitle: split.subtitle
                        )
                    }
                } else if let usedCents, let limitCents {
                    // Only adopt period spend when it roughly matches the ring percent.
                    let inferredPct = (usedCents / limitCents * 100).clampedPercent
                    if let planLine = lines.first(where: { $0.label == "Plan" }),
                       abs(inferredPct - planLine.usedPercent) <= 8 {
                        let money = "\(formatCents(usedCents)) / \(formatCents(limitCents))"
                        detail = "已用 \(money)"
                        if let idx = lines.firstIndex(where: { $0.label == "Plan" }) {
                            let old = lines[idx]
                            lines[idx] = UsageLine(
                                label: old.label,
                                usedPercent: old.usedPercent,
                                resetsAt: old.resetsAt ?? resetAt,
                                subtitle: money
                            )
                        }
                    }
                }

                if !lines.contains(where: { $0.label == "Auto" }), let auto = plan.autoPercentUsed {
                    lines.append(
                        UsageLine(
                            label: "Auto",
                            usedPercent: auto.clampedPercent,
                            resetsAt: resetAt,
                            subtitle: nil
                        )
                    )
                }
                if !lines.contains(where: { $0.label == "API" }), let api = plan.apiPercentUsed {
                    lines.append(
                        UsageLine(
                            label: "API",
                            usedPercent: api.clampedPercent,
                            resetsAt: resetAt,
                            subtitle: nil
                        )
                    )
                }
            }

            // Top-level percents (older response shapes).
            if !lines.contains(where: { $0.label == "Auto" }), let auto = period.autoPercentUsed {
                lines.append(
                    UsageLine(
                        label: "Auto",
                        usedPercent: auto.clampedPercent,
                        resetsAt: resetAt,
                        subtitle: nil
                    )
                )
            }
            if !lines.contains(where: { $0.label == "API" }), let api = period.apiPercentUsed {
                lines.append(
                    UsageLine(
                        label: "API",
                        usedPercent: api.clampedPercent,
                        resetsAt: resetAt,
                        subtitle: nil
                    )
                )
            }
        }

        // On-demand from summary (only when a hard limit exists).
        if let onDemand = summary?.individualUsage?.onDemand,
           onDemand.enabled != false,
           let used = onDemand.used,
           let limit = onDemand.limit,
           limit > 0 {
            lines.append(
                UsageLine(
                    label: "On-Demand",
                    usedPercent: (used / limit * 100).clampedPercent,
                    resetsAt: resetAt,
                    subtitle: "\(formatCents(used)) / \(formatCents(limit))"
                )
            )
        } else if let onDemand = summary?.individualUsage?.onDemand,
                  let used = onDemand.used,
                  used > 0 {
            let extra = "按量 \(formatCents(used))"
            detail = detail.map { "\($0) · \(extra)" } ?? extra
        }

        // Fill missing reset dates.
        if let resetAt {
            lines = lines.map { line in
                guard line.resetsAt == nil else { return line }
                return UsageLine(
                    label: line.label,
                    usedPercent: line.usedPercent,
                    resetsAt: resetAt,
                    subtitle: line.subtitle
                )
            }
        }

        guard !lines.isEmpty else {
            if let auth = authFailures.first {
                throw auth
            }
            if let request = requestFailures.first {
                throw request
            }
            if summary == nil && period == nil {
                throw CursorError.requestFailed("用量接口均无有效响应")
            }
            throw CursorError.malformedUsage
        }

        var seen: [String: UsageLine] = [:]
        for line in lines where seen[line.label] == nil {
            seen[line.label] = line
        }
        let orderedLabels = ["Plan", "Auto", "API", "On-Demand"]
        let ordered = orderedLabels.compactMap { seen[$0] }
            + seen.keys.filter { !orderedLabels.contains($0) }.sorted().compactMap { seen[$0] }

        if planName == nil,
           let data = try? await request(
               backend.planInfoURL,
               method: "POST",
               session: session,
               backend: backend,
               body: Data("{}".utf8)
           ),
           let info = try? JSONDecoder().decode(PlanInfoResponse.self, from: data) {
            planName = info.planInfo?.planName?.capitalized
        }

        let tokenTotals = aggregatedData.flatMap {
            TokenTotals(decoding: $0, autoBucketModels: period?.autoBucketModels)
        }
        if let tokenLine = tokenTotals?.detailLine() {
            detail = detail.map { "\($0)\n\(tokenLine)" } ?? tokenLine
        }
        if let resetAt {
            let when = "\(Self.refreshStamp.string(from: resetAt)) 刷新"
            detail = detail.map { "\($0)\n\(when)" } ?? when
        }

        return ProviderUsage(
            providerId: .cursor,
            plan: planName,
            lines: ordered,
            fetchedAt: now,
            detail: detail
        )
    }

    /// The desktop backend rejected the session, but the web fallback failed for another reason.
    /// The next candidate is still tried; if none works, the non-auth error is reported.
    struct UnconfirmedAuthFailure: Error {
        let underlying: Error
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        if let cursor = error as? CursorError, case .authUnavailable = cursor {
            return true
        }
        return false
    }

    private func percent(used: Double?, limit: Double?) -> Double? {
        guard let used, let limit, limit > 0 else { return nil }
        return (used / limit * 100).clampedPercent
    }

    /// When `used == limit` but percent is much lower (bonus/included quirks),
    /// prefer percent-inferred spend for display.
    private func resolvedUsedCents(
        reportedUsed: Double?,
        remaining: Double?,
        limit: Double?,
        percentUsed: Double
    ) -> Double? {
        if let limit {
            let inferred = limit * percentUsed / 100.0
            if let remaining {
                let fromRemaining = max(0, limit - remaining)
                // Trust remaining only when it agrees with the ring percent.
                if abs(fromRemaining - inferred) <= max(1.0, limit * 0.08) {
                    return fromRemaining
                }
            }
            if let reportedUsed,
               abs(reportedUsed - limit) < 0.5,
               percentUsed < 99 {
                return inferred
            }
            if let reportedUsed {
                let reportedPct = (reportedUsed / limit * 100).clampedPercent
                if abs(reportedPct - percentUsed) <= 8 {
                    return reportedUsed
                }
                return inferred
            }
            return inferred
        }
        return reportedUsed
    }

    /// Included plan is full and Cursor is also spending bonus credit.
    /// The ring percent is of that combined pool, so do not print bonus spend as `$147 / $20`.
    private func bonusSplit(
        summaryPlan: PlanBucket?,
        periodPlan: PeriodPlanUsage?
    ) -> (detail: String, subtitle: String)? {
        let bonus = periodPlan?.bonusSpend ?? summaryPlan?.breakdownBonus
        let included = periodPlan?.includedSpend ?? summaryPlan?.breakdownIncluded ?? summaryPlan?.used
        let limit = periodPlan?.limit ?? summaryPlan?.limit
        let total = periodPlan?.totalSpend ?? summaryPlan?.breakdownTotal
        guard let bonus, bonus > 50, let included, let limit, limit > 0, let total, total > limit else {
            return nil
        }
        let text = "合计 \(formatCents(total))（套餐 \(formatCents(min(included, limit)))/\(formatCents(limit)) · 赠送 \(formatCents(bonus))）"
        return ("已用 \(text)", "合计 \(formatCents(total))")
    }

    private static let refreshStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M/d HH:mm"
        return formatter
    }()

    /// API monetary fields are USD cents.
    private func formatCents(_ cents: Double) -> String {
        String(format: "$%.2f", cents / 100.0)
    }

    /// Compact token counts: 1591475 → 1.6M, 193135750 → 193M.
    private static func formatTokenCount(_ value: Double) -> String {
        let magnitude = abs(value)
        let scaled: Double
        let suffix: String
        if magnitude >= 1_000_000 {
            scaled = value / 1_000_000
            suffix = "M"
        } else if magnitude >= 1_000 {
            scaled = value / 1_000
            suffix = "K"
        } else {
            return String(Int(value.rounded()))
        }
        let digits = abs(scaled) >= 100 ? 0 : 1
        var text = String(format: "%.\(digits)f", scaled)
        if text.hasSuffix(".0") {
            text.removeLast(2)
        }
        return text + suffix
    }

    enum SessionCandidate: Sendable, Equatable {
        case environment(String)
        case grokAuth(CursorSession, isExpired: Bool)
        case ideDatabase(URL)
    }

    struct CursorSession: Sendable, Equatable {
        let cookieValue: String

        /// The JWT inside `sub::jwt`, used as the Bearer token for `api2.cursor.sh`.
        var accessToken: String? {
            var decoded = cookieValue.removingPercentEncoding ?? cookieValue
            if let range = decoded.range(of: "WorkosCursorSessionToken=") {
                decoded = String(decoded[range.upperBound...])
                decoded = decoded.removingPercentEncoding ?? decoded
            }
            let jwt = decoded.components(separatedBy: "::").last?
                .split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            return jwt.split(separator: ".").count == 3 ? jwt : nil
        }
    }

    func grokAuthFileURL() -> URL {
        let home = ProcessInfo.processInfo.environment["GROK_HOME"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".grok", isDirectory: true)
        return home.appendingPathComponent("auth.json", isDirectory: false)
    }

    func ideDatabaseURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/Cursor/User/globalStorage/state.vscdb",
                isDirectory: false
            )
    }

    func sessionCandidates(now: Date = .now) -> [SessionCandidate] {
        Self.buildSessionCandidates(
            envToken: ProcessInfo.processInfo.environment["CURSOR_SESSION_TOKEN"],
            grokAuthURL: grokAuthFileURL(),
            ideDBURL: ideDatabaseURL(),
            now: now
        )
    }

    static func buildSessionCandidates(
        envToken: String?,
        grokAuthURL: URL,
        ideDBURL: URL,
        now: Date = .now
    ) -> [SessionCandidate] {
        if let envToken, !envToken.isEmpty {
            return [.environment(envToken)]
        }

        var candidates: [SessionCandidate] = []
        let grok = loadGrokCursorSession(from: grokAuthURL, now: now)
        let hasIDE = FileManager.default.fileExists(atPath: ideDBURL.path)

        if let grok, !grok.isExpired {
            candidates.append(.grokAuth(grok.session, isExpired: false))
            if hasIDE {
                candidates.append(.ideDatabase(ideDBURL))
            }
        } else {
            if hasIDE {
                candidates.append(.ideDatabase(ideDBURL))
            }
            if let grok {
                candidates.append(.grokAuth(grok.session, isExpired: grok.isExpired))
            }
        }
        return candidates
    }

    private func resolveSession(_ candidate: SessionCandidate) throws -> CursorSession {
        switch candidate {
        case .environment(let raw):
            return CursorSession(cookieValue: Self.normalizeCookie(raw))
        case .grokAuth(let session, _):
            return session
        case .ideDatabase(let dbURL):
            return try loadIDESession(from: dbURL)
        }
    }

    /// Reads Cursor OIDC session stored by Grok Build CLI (`~/.grok/auth.json`, mode 0600).
    /// Prefers `"cursor::session"`, falling back to any Cursor OIDC entry (`cursor.com`).
    static func loadGrokCursorSession(
        from url: URL,
        now: Date = .now
    ) -> (session: CursorSession, isExpired: Bool)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              ((attributes[.size] as? NSNumber)?.intValue ?? 0) <= 262_144,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let orderedEntries: [(String, [String: Any])] = {
            var list: [(String, [String: Any])] = []
            if let direct = root["cursor::session"] as? [String: Any] {
                list.append(("cursor::session", direct))
            }
            for (name, raw) in root.sorted(by: { $0.key < $1.key }) where name != "cursor::session" {
                if let entry = raw as? [String: Any] {
                    list.append((name, entry))
                }
            }
            return list
        }()

        for (name, entry) in orderedEntries {
            guard let jwt = (entry["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !jwt.isEmpty,
                  jwt.split(separator: ".").count == 3 else {
                continue
            }
            guard isCursorGrokAuthEntry(name: name, entry: entry, jwt: jwt),
                  let session = makeSession(fromJWT: jwt) else {
                continue
            }
            let expiresAt = (entry["expires_at"] as? String).flatMap(parseISO8601)
                ?? JWT.expiration(of: jwt)
            let isExpired = expiresAt.map { $0 <= now } ?? false
            return (session, isExpired)
        }
        return nil
    }

    private static func isCursorGrokAuthEntry(
        name: String,
        entry: [String: Any],
        jwt: String
    ) -> Bool {
        if name == "cursor::session" {
            return true
        }
        if let issuer = (entry["oidc_issuer"] as? String)?.lowercased(),
           issuer.contains("cursor.com") || issuer.contains("cursor.sh") {
            return true
        }
        guard let payload = JWT.decodePayload(jwt) else { return false }
        let iss = (payload["iss"] as? String)?.lowercased() ?? ""
        let aud = (payload["aud"] as? String)?.lowercased() ?? ""
        return iss.contains("cursor.sh") || iss.contains("cursor.com") || aud.contains("cursor.com")
    }

    static func makeSession(fromJWT jwt: String) -> CursorSession? {
        let trimmed = jwt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let payload = JWT.decodePayload(trimmed)
        let sub = payload?["sub"] as? String
        let cookie: String
        if let sub, !sub.isEmpty {
            cookie = "\(sub)::\(trimmed)"
        } else {
            cookie = trimmed
        }
        return CursorSession(cookieValue: normalizeCookie(cookie))
    }

    private func loadIDESession(from dbURL: URL) throws -> CursorSession {
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            throw CursorError.authUnavailable(
                "未找到 Cursor / Grok CLI 本地登录状态，请先登录 Cursor 或运行 grok login"
            )
        }

        let jwt = try unwrapAccessToken(try readAccessToken(from: dbURL))
        guard let session = Self.makeSession(fromJWT: jwt) else {
            throw CursorError.authUnavailable("Cursor accessToken 为空，请重新登录")
        }
        return session
    }

    /// Prefer URL-encoded cookie value so `|` in OAuth subject is valid in Cookie header.
    static func normalizeCookie(_ raw: String) -> String {
        if raw.contains("%") {
            return raw
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func readAccessToken(from dbURL: URL) throws -> String {
        // Copy DB (and WAL/SHM if present) so reads don't fight the Cursor IDE.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(
            "QuotaDuo-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tempDB = tempDir.appendingPathComponent("state.vscdb")
        try fm.copyItem(at: dbURL, to: tempDB)
        for suffix in ["-wal", "-shm"] {
            let side = URL(fileURLWithPath: dbURL.path + suffix)
            if fm.fileExists(atPath: side.path) {
                try? fm.copyItem(
                    at: side,
                    to: URL(fileURLWithPath: tempDB.path + suffix)
                )
            }
        }

        return try readAccessTokenDirect(from: tempDB)
    }

    private func readAccessTokenDirect(from dbURL: URL) throws -> String {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let openResult = sqlite3_open_v2(dbURL.path, &db, flags, nil)
        guard openResult == SQLITE_OK, let db else {
            throw CursorError.authUnavailable("无法打开 Cursor state.vscdb")
        }
        defer { sqlite3_close(db) }

        let sql = "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken' LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CursorError.authUnavailable("无法读取 Cursor accessToken")
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw CursorError.authUnavailable("未找到 cursorAuth/accessToken，请在 Cursor 中登录")
        }

        if let cString = sqlite3_column_text(statement, 0) {
            return String(cString: cString)
        }

        let bytes = sqlite3_column_bytes(statement, 0)
        if bytes > 0, let blob = sqlite3_column_blob(statement, 0) {
            let data = Data(bytes: blob, count: Int(bytes))
            if let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        throw CursorError.authUnavailable("accessToken 格式无法解析")
    }

    /// Cursor 3.27+ stores `cursorAuth/accessToken` as `cursor-safe-storage:v1:`
    /// plus base64 Chromium Safe Storage ciphertext. The cookie still needs the JWT.
    private func unwrapAccessToken(_ stored: String) throws -> String {
        guard stored.hasPrefix(Self.sealedPrefix) else { return stored }
        let encoded = String(stored.dropFirst(Self.sealedPrefix.count))
        guard let blob = Data(base64Encoded: encoded) else {
            throw CursorError.authUnavailable(Self.safeStorageMessage)
        }
        if let key = Self.safeStorage.encryptionKey(),
           let plain = try? decryptSafeStorage(blob, key: key) {
            return plain
        }
        for account in ["Cursor", "Cursor Key"] {
            switch keychainPassword(account: account) {
            case .found(let password):
                let key = try deriveSafeStorageKey(password)
                if let plain = try? decryptSafeStorage(blob, key: key) {
                    Self.safeStorage.store(encryptionKey: key)
                    return plain
                }
            case .missing:
                continue
            case .denied:
                throw CursorError.authUnavailable(Self.safeStorageMessage)
            }
        }
        throw CursorError.authUnavailable(Self.safeStorageMessage)
    }

    private func keychainPassword(account: String) -> KeychainPassword {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cursor Safe Storage",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, !data.isEmpty {
            return .found(data)
        }
        if status == errSecItemNotFound {
            return .missing
        }
        return .denied
    }

    private func deriveSafeStorageKey(_ password: Data) throws -> Data {
        var derived = Data(count: 16)
        let salt = Data("saltysalt".utf8)
        let deriveStatus = derived.withUnsafeMutableBytes { derivedBytes in
            password.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.bindMemory(to: Int8.self).baseAddress,
                        password.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                        16
                    )
                }
            }
        }
        guard deriveStatus == kCCSuccess else {
            throw CursorError.authUnavailable(Self.safeStorageMessage)
        }
        return derived
    }

    /// Chromium `v10` / `v11` payload. Do not drop a leading SHA-256; that step is Chrome cookie DB v24 only.
    private func decryptSafeStorage(_ blob: Data, key: Data) throws -> String {
        let prefix = blob.prefix(3)
        guard prefix == Data("v10".utf8) || prefix == Data("v11".utf8) else {
            throw CursorError.authUnavailable("Cursor 登录态加密格式不支持")
        }
        let ciphertext = blob.dropFirst(3)
        let iv = Data(repeating: 0x20, count: 16)
        var output = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var outputLength: size_t = 0
        let cipherCount = ciphertext.count
        let keyCount = key.count
        let outputCapacity = output.count
        let status = output.withUnsafeMutableBytes { outputBytes in
            ciphertext.withUnsafeBytes { cipherBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            keyCount,
                            ivBytes.baseAddress,
                            cipherBytes.baseAddress,
                            cipherCount,
                            outputBytes.baseAddress,
                            outputCapacity,
                            &outputLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw CursorError.authUnavailable(Self.safeStorageMessage)
        }
        let plain = output.prefix(outputLength)
        guard let text = String(data: plain, encoding: .utf8), text.split(separator: ".").count == 3 else {
            throw CursorError.authUnavailable("Cursor 登录态解密结果无效")
        }
        return text
    }

    static func makeRequest(
        _ url: URL,
        method: String,
        session: CursorSession,
        backend: Backend,
        body: Data?
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch backend {
        case .api:
            request.setValue("Bearer \(session.accessToken ?? "")", forHTTPHeaderField: "Authorization")
            if body != nil {
                request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            }
        case .web:
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com/dashboard", forHTTPHeaderField: "Referer")
            request.setValue(
                "WorkosCursorSessionToken=\(session.cookieValue)",
                forHTTPHeaderField: "Cookie"
            )
        }
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    /// 401 means the session is invalid. 403 is also what the edge returns for a valid
    /// session, so it is reported as a request failure and the previous reading stays.
    static func responseError(status: Int, contentType: String?) -> CursorError? {
        let expired = CursorError.authUnavailable(
            "Cursor / Grok 会话已失效，请重新登录 Cursor 或运行 grok login，或设置 CURSOR_SESSION_TOKEN"
        )
        switch status {
        case 200:
            // An expired web session can be answered with the HTML sign-in page.
            return contentType?.lowercased().contains("text/html") == true ? expired : nil
        case 401:
            return expired
        case 403:
            return .requestFailed("HTTP 403，服务端暂时拒绝访问")
        default:
            return .requestFailed("HTTP \(status)")
        }
    }

    private func request(
        _ url: URL,
        method: String,
        session: CursorSession,
        backend: Backend,
        body: Data?
    ) async throws -> Data {
        let request = Self.makeRequest(url, method: method, session: session, backend: backend, body: body)
        let (data, response) = try await ReachableHTTP.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CursorError.requestFailed("无响应")
        }
        if let error = Self.responseError(
            status: http.statusCode,
            contentType: backend == .web ? http.value(forHTTPHeaderField: "Content-Type") : nil
        ) {
            throw error
        }
        guard data.count <= maximumPayloadSize else {
            throw CursorError.requestFailed("响应过大")
        }
        return data
    }
}

enum CursorError: LocalizedError {
    case authUnavailable(String)
    case requestFailed(String)
    case malformedUsage

    var errorDescription: String? {
        switch self {
        case .authUnavailable(let message): return message
        case .requestFailed(let message): return "Cursor 请求失败：\(message)"
        case .malformedUsage: return "Cursor 用量数据为空或格式异常"
        }
    }
}

private extension CursorClient {
    static let sealedPrefix = "cursor-safe-storage:v1:"
    static let safeStorageMessage = "无法读取 Cursor Safe Storage。若弹出钥匙串请点一次「始终允许」"
    static let safeStorage = SafeStorageKey()

    final class SafeStorageKey: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedEncryptionKey: Data?

        func encryptionKey() -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return cachedEncryptionKey
        }

        func store(encryptionKey: Data) {
            lock.lock()
            cachedEncryptionKey = encryptionKey
            lock.unlock()
        }
    }

    enum KeychainPassword {
        case found(Data)
        case missing
        case denied
    }

    struct UsageSummary: Decodable {
        let membershipType: String?
        let billingCycleStart: Date?
        let billingCycleEnd: Date?
        let individualUsage: IndividualUsage?

        enum CodingKeys: String, CodingKey {
            case membershipType
            case billingCycleStart
            case billingCycleEnd
            case individualUsage
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            membershipType = try container.decodeIfPresent(String.self, forKey: .membershipType)
            individualUsage = try container.decodeIfPresent(IndividualUsage.self, forKey: .individualUsage)
            billingCycleStart = Self.decodeFlexibleDate(container, key: .billingCycleStart)
            billingCycleEnd = Self.decodeFlexibleDate(container, key: .billingCycleEnd)
        }

        static func decodeFlexibleDate(
            _ container: KeyedDecodingContainer<CodingKeys>,
            key: CodingKeys
        ) -> Date? {
            if let seconds = try? container.decodeIfPresent(Double.self, forKey: key) {
                return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
            }
            if let text = try? container.decodeIfPresent(String.self, forKey: key) {
                return parseISO8601(text)
            }
            return nil
        }
    }

    struct IndividualUsage: Decodable {
        let plan: PlanBucket?
        let onDemand: PlanBucket?
    }

    struct PlanBucket: Decodable {
        let planName: String?
        let enabled: Bool?
        let used: Double?
        let limit: Double?
        let remaining: Double?
        let totalSpend: Double?
        let percentUsed: Double?
        let totalPercentUsed: Double?
        let autoPercentUsed: Double?
        let apiPercentUsed: Double?
        let numRequests: Double?
        let billingCycleEnd: Date?
        let breakdownIncluded: Double?
        let breakdownBonus: Double?
        let breakdownTotal: Double?

        enum CodingKeys: String, CodingKey {
            case planName
            case enabled
            case used
            case limit
            case remaining
            case totalSpend
            case percentUsed
            case totalPercentUsed
            case autoPercentUsed
            case apiPercentUsed
            case numRequests
            case billingCycleEnd
            case breakdown
        }

        enum BreakdownKeys: String, CodingKey {
            case included
            case bonus
            case total
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            planName = try container.decodeIfPresent(String.self, forKey: .planName)
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            used = try container.decodeIfPresent(Double.self, forKey: .used)
            limit = try container.decodeIfPresent(Double.self, forKey: .limit)
            remaining = try container.decodeIfPresent(Double.self, forKey: .remaining)
            totalSpend = try container.decodeIfPresent(Double.self, forKey: .totalSpend)
            numRequests = try container.decodeIfPresent(Double.self, forKey: .numRequests)
            percentUsed = try container.decodeIfPresent(Double.self, forKey: .percentUsed)
            totalPercentUsed = try container.decodeIfPresent(Double.self, forKey: .totalPercentUsed)
            autoPercentUsed = try container.decodeIfPresent(Double.self, forKey: .autoPercentUsed)
            apiPercentUsed = try container.decodeIfPresent(Double.self, forKey: .apiPercentUsed)
            if let breakdown = try? container.nestedContainer(keyedBy: BreakdownKeys.self, forKey: .breakdown) {
                breakdownIncluded = try breakdown.decodeIfPresent(Double.self, forKey: .included)
                breakdownBonus = try breakdown.decodeIfPresent(Double.self, forKey: .bonus)
                breakdownTotal = try breakdown.decodeIfPresent(Double.self, forKey: .total)
            } else {
                breakdownIncluded = nil
                breakdownBonus = nil
                breakdownTotal = nil
            }
            if let seconds = try? container.decodeIfPresent(Double.self, forKey: .billingCycleEnd) {
                billingCycleEnd = Date(
                    timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds
                )
            } else if let text = try? container.decodeIfPresent(String.self, forKey: .billingCycleEnd) {
                billingCycleEnd = parseISO8601(text)
            } else {
                billingCycleEnd = nil
            }
        }
    }

    struct CurrentPeriodUsage: Decodable {
        let autoPercentUsed: Double?
        let apiPercentUsed: Double?
        let planUsage: PeriodPlanUsage?
        let billingCycleEnd: Date?
        let autoBucketModels: [String]?

        enum CodingKeys: String, CodingKey {
            case autoPercentUsed
            case apiPercentUsed
            case planUsage
            case billingCycleEnd
            case billingCycleEndDate
            case autoBucketModels
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            autoPercentUsed = try container.decodeIfPresent(Double.self, forKey: .autoPercentUsed)
            apiPercentUsed = try container.decodeIfPresent(Double.self, forKey: .apiPercentUsed)
            planUsage = try container.decodeIfPresent(PeriodPlanUsage.self, forKey: .planUsage)
            autoBucketModels = try container.decodeIfPresent([String].self, forKey: .autoBucketModels)
            if let seconds = try? container.decodeIfPresent(Double.self, forKey: .billingCycleEnd) {
                billingCycleEnd = Date(
                    timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds
                )
            } else if let text = try container.decodeIfPresent(String.self, forKey: .billingCycleEnd)
                ?? container.decodeIfPresent(String.self, forKey: .billingCycleEndDate) {
                if let seconds = Double(text) {
                    billingCycleEnd = Date(
                        timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds
                    )
                } else {
                    billingCycleEnd = parseISO8601(text)
                }
            } else {
                billingCycleEnd = nil
            }
        }
    }

    struct PlanInfoResponse: Decodable {
        struct PlanInfo: Decodable {
            let planName: String?
        }
        let planInfo: PlanInfo?
    }

    struct PeriodPlanUsage: Decodable {
        let planName: String?
        let totalSpend: Double?
        let includedSpend: Double?
        let bonusSpend: Double?
        let limit: Double?
        let percentUsed: Double?
        let totalPercentUsed: Double?
        let autoPercentUsed: Double?
        let apiPercentUsed: Double?
    }

    struct TokenTotals: Sendable, Equatable {
        let total: Double
        let cursor: Double
        let other: Double

        init?(decoding data: Data, autoBucketModels: [String]? = nil) {
            guard let payload = try? JSONDecoder().decode(AggregatedUsage.self, from: data) else {
                return nil
            }
            let autoSet = Set((autoBucketModels ?? []).map { $0.lowercased() })
            let headline = (payload.totalInputTokens ?? 0)
                + (payload.totalOutputTokens ?? 0)
                + (payload.totalCacheWriteTokens ?? 0)
                + (payload.totalCacheReadTokens ?? 0)
            var cursor = 0.0
            var other = 0.0
            for row in payload.aggregations ?? [] {
                let amount = row.tokenCount
                if Self.isCursorModel(row, autoBucketModels: autoSet) {
                    cursor += amount
                } else {
                    other += amount
                }
            }
            let total = headline > 0 ? headline : cursor + other
            guard total > 0 else { return nil }
            self.total = total
            self.cursor = cursor
            self.other = other
        }

        /// Billing page: Cursor / Grok models vs third-party models.
        func detailLine() -> String? {
            guard total > 0 else { return nil }
            let totalText = "Token \(CursorClient.formatTokenCount(total))"
            var parts: [String] = []
            if cursor > 0 { parts.append("Cursor/Grok \(CursorClient.formatTokenCount(cursor))") }
            if other > 0 { parts.append("其他 \(CursorClient.formatTokenCount(other))") }
            guard !parts.isEmpty else { return totalText }
            return "\(totalText)（\(parts.joined(separator: " · "))）"
        }

        /// Grok, Composer, and Vega draw from the Cursor auto bucket.
        /// Prefer `autoBucketModels` from current-period-usage when present; fall back to name/tier rules.
        private static func isCursorModel(
            _ row: ModelAggregation,
            autoBucketModels: Set<String>
        ) -> Bool {
            let name = row.modelIntent?.lowercased() ?? ""
            if !name.isEmpty, autoBucketModels.contains(name) {
                return true
            }
            if name.contains("grok")
                || name.contains("composer")
                || name.hasPrefix("cursor-")
                || name == "vega"
                || name.hasPrefix("vega-") {
                return true
            }
            return row.tier == 2
        }
    }

    struct AggregatedUsage: Decodable {
        let totalInputTokens: Double?
        let totalOutputTokens: Double?
        let totalCacheWriteTokens: Double?
        let totalCacheReadTokens: Double?
        let aggregations: [ModelAggregation]?

        enum CodingKeys: String, CodingKey {
            case totalInputTokens
            case totalOutputTokens
            case totalCacheWriteTokens
            case totalCacheReadTokens
            case aggregations
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            totalInputTokens = decodeFlexibleCount(container, .totalInputTokens)
            totalOutputTokens = decodeFlexibleCount(container, .totalOutputTokens)
            totalCacheWriteTokens = decodeFlexibleCount(container, .totalCacheWriteTokens)
            totalCacheReadTokens = decodeFlexibleCount(container, .totalCacheReadTokens)
            aggregations = try container.decodeIfPresent([ModelAggregation].self, forKey: .aggregations)
        }
    }

    struct ModelAggregation: Decodable {
        let modelIntent: String?
        let tier: Int?
        let inputTokens: Double?
        let outputTokens: Double?
        let cacheWriteTokens: Double?
        let cacheReadTokens: Double?

        var tokenCount: Double {
            (inputTokens ?? 0) + (outputTokens ?? 0) + (cacheWriteTokens ?? 0) + (cacheReadTokens ?? 0)
        }

        enum CodingKeys: String, CodingKey {
            case modelIntent
            case tier
            case inputTokens
            case outputTokens
            case cacheWriteTokens
            case cacheReadTokens
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            modelIntent = try container.decodeIfPresent(String.self, forKey: .modelIntent)
            tier = try container.decodeIfPresent(Int.self, forKey: .tier)
            inputTokens = decodeFlexibleCount(container, .inputTokens)
            outputTokens = decodeFlexibleCount(container, .outputTokens)
            cacheWriteTokens = decodeFlexibleCount(container, .cacheWriteTokens)
            cacheReadTokens = decodeFlexibleCount(container, .cacheReadTokens)
        }
    }
}

private func decodeFlexibleCount<Key: CodingKey>(
    _ container: KeyedDecodingContainer<Key>,
    _ key: Key
) -> Double? {
    if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
        return value
    }
    if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
        return Double(value)
    }
    if let raw = try? container.decodeIfPresent(String.self, forKey: key) {
        return Double(raw.replacingOccurrences(of: ",", with: ""))
    }
    return nil
}

private func parseISO8601(_ value: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: value) { return date }
    let basic = ISO8601DateFormatter()
    basic.formatOptions = [.withInternetDateTime]
    return basic.date(from: value)
}
