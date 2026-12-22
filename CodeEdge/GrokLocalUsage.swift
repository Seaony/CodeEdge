import Foundation

/// 本机 Grok CLI 会话的 Token 与按公开价估算的金额，对齐 CodexBar 的 GrokLocalSessionScanner。
/// 只是本地统计，和订阅额度无关。
nonisolated enum GrokLocalUsageScanner {
    private static let maximumFoldGap: TimeInterval = 30 * 60

    private struct Turn: Sendable {
        let endedAt: Date
        let tokens: Int
        let models: [String]
        var rows: [ModelTokenUsage] = []
        var cost: Double?
        /// CLI 自己标了用量不完整。
        var partial = false
    }

    private struct Session: Sendable {
        var turns: [Turn] = []
        var parent: String?
        var signals = false

        // 迁移过的会话两处都有，相同轮次只算一份；有没有价格不影响判重。
        mutating func mergeMigrated(_ other: Session) {
            var copies = Dictionary(grouping: other.turns) { "\($0.endedAt.timeIntervalSince1970)|\($0.tokens)|\($0.models)" }
            for index in turns.indices {
                let turn = turns[index]
                let key = "\(turn.endedAt.timeIntervalSince1970)|\(turn.tokens)|\(turn.models)"
                guard let copy = copies[key]?.popLast() else { continue }
                if copy.cost != nil {
                    turns[index].cost = copy.cost
                    turns[index].rows = copy.rows
                }
                turns[index].partial = turn.partial || copy.partial
            }
            turns += copies.values.joined()
        }
    }

    private struct Stamp: Equatable {
        let modified: Date
        let size: Int

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? Int else { return nil }
            self.modified = modified
            self.size = size
        }
    }

    private final class CachedFile {
        let stamp: Stamp
        let summary: Stamp?
        let session: Session
        let partial: Bool

        init(stamp: Stamp, summary: Stamp?, session: Session, partial: Bool) {
            self.stamp = stamp
            self.summary = summary
            self.session = session
            self.partial = partial
        }
    }

    // NSCache 本身线程安全。
    private nonisolated(unsafe) static let cache = NSCache<NSURL, CachedFile>()

    private struct Bucket {
        var tokens: Int64 = 0
        var cost = 0.0
        var priced = false
        var lowerBound = false
        var models: [String: ModelTokenUsage] = [:]

        mutating func add(_ turn: Turn) {
            tokens += Int64(turn.tokens)
            if let value = turn.cost {
                cost += value
                priced = true
            }
            if turn.cost == nil || turn.partial { lowerBound = true }
            for row in turn.rows { ModelUsageBreakdown.add(row, to: &models) }
        }

        // 算不全价钱时只给“至少多少”。
        func usage(incomplete: Bool) -> DailyTokenUsage {
            let full = priced && !lowerBound && !incomplete
            return DailyTokenUsage(
                tokens: tokens, valueUSD: full ? cost : nil, partialValueUSD: !full && priced ? cost : nil)
        }

        func rows(incomplete: Bool) -> [ModelTokenUsage] {
            ModelUsageBreakdown.sorted(models.values.map { row in
                guard incomplete, let value = row.valueUSD else { return row }
                var row = row
                row.valueUSD = nil
                row.partialValueUSD = value
                return row
            })
        }
    }

    /// 返回 nil 表示没有可用的本地记录；读漏了东西时，金额只作下限，没读到今天也不当成 0。
    static func scan(environment: [String: String], now: Date, calendar: Calendar = .current) -> LocalTokenUsageSummary? {
        let home = GrokCredentialsStore.authURL(environment: environment).deletingLastPathComponent()
        let today = calendar.startOfDay(for: now)
        let cutoff = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        // 零点刚过的父会话轮次，可能包含零点前结束的子代理。
        let scanWindow = cutoff.addingTimeInterval(-maximumFoldGap)..<end
        var partial = false
        var sessions = readSessions(home: home, window: scanWindow, partial: &partial)
        // 对账的不确定只影响金额，读漏了才会连“今天是 0”都不能说。
        let unread = partial
        reconcileChildren(&sessions, window: scanWindow, partial: &partial)

        var total = Bucket()
        var days: [Date: Bucket] = [:]
        for session in sessions.values {
            for turn in session.turns where turn.endedAt >= cutoff && turn.endedAt < end {
                guard Int64(turn.tokens) <= Int64.max - total.tokens else {
                    partial = true
                    continue
                }
                total.add(turn)
                days[calendar.startOfDay(for: turn.endedAt), default: Bucket()].add(turn)
            }
        }
        guard !days.isEmpty else { return nil }
        return LocalTokenUsageSummary(
            today: days[today]?.usage(incomplete: partial)
                ?? (unread ? nil : DailyTokenUsage(tokens: 0, valueUSD: 0)),
            last30Days: total.usage(incomplete: partial),
            currentWeek: nil,
            last30DaysDaily: days.sorted { $0.key < $1.key }.map { date, bucket in
                DailyTokenUsagePoint(date: date, usage: bucket.usage(incomplete: partial), models: bucket.rows(incomplete: partial))
            },
            todayByModel: days[today]?.rows(incomplete: partial)
        )
    }

    private static func readSessions(home: URL, window: Range<Date>, partial: inout Bool) -> [String: Session] {
        var result: [String: Session] = [:]
        for (path, depth) in [("agent-host/sessions", 1), ("sessions", 2)] {
            let root = home.appendingPathComponent(path, isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            var failed = false
            let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) { _, _ in
                failed = true
                return true
            }
            while let url = entries?.nextObject() as? URL {
                guard entries?.level == depth else { continue }
                entries?.skipDescendants()
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let id = url.lastPathComponent
                let legacy = depth == 2
                var session = read(url.appendingPathComponent("usage.json"), window: window, legacy: legacy, partial: &partial)
                if legacy, session == nil, result[id] == nil {
                    session = read(url.appendingPathComponent("signals.json"), window: window, legacy: true, partial: &partial)
                }
                guard var session else { continue }
                if let other = result[id] { session.mergeMigrated(other) }
                result[id] = session
            }
            partial = partial || failed
        }
        return result
    }

    private static func read(_ url: URL, window: Range<Date>, legacy: Bool, partial: inout Bool) -> Session? {
        let signals = url.lastPathComponent == "signals.json"
        guard let stamp = Stamp(url), stamp.modified >= window.lowerBound,
              !signals || stamp.modified < window.upperBound else { return nil }
        let metadata = url.deletingLastPathComponent().appendingPathComponent("summary.json")
        let summary = legacy ? Stamp(metadata) : nil
        if let cached = cache.object(forKey: url as NSURL), cached.stamp == stamp, cached.summary == summary {
            partial = partial || cached.partial
            return cached.session.turns.isEmpty ? nil : cached.session
        }
        guard let json = object(url) else {
            partial = true
            return nil
        }
        let turns: [Turn]
        var incomplete: Bool
        if signals {
            turns = signalsTurns(json, modified: stamp.modified)
            incomplete = turns.isEmpty
        } else {
            let records = json["turns"] as? [Any]
            turns = (records ?? []).compactMap { ($0 as? [String: Any]).flatMap(turn) }
            incomplete = records?.count != turns.count
        }
        var session = Session(turns: turns, signals: signals)
        if !turns.isEmpty, summary != nil {
            // 不知道是不是子代理，算进去可能和父会话重复，“至少多少”就不成立了。
            guard let info = object(metadata) else {
                partial = true
                return nil
            }
            if (info["session_kind"] as? String)?.hasPrefix("subagent") == true {
                session.parent = info["parent_session_id"] as? String
                if session.parent == nil { incomplete = true }
            }
        }
        partial = partial || incomplete
        cache.setObject(CachedFile(stamp: stamp, summary: summary, session: session, partial: incomplete), forKey: url as NSURL)
        return turns.isEmpty ? nil : session
    }

    private static func object(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Grok 把子代理的用量并进父会话的下一轮；间隔超过 30 分钟视为后来续开的会话，不对账。
    private static func reconcileChildren(_ sessions: inout [String: Session], window: Range<Date>, partial: inout Bool) {
        var children: [String: [String]] = [:]
        for (id, session) in sessions {
            guard let parent = session.parent, sessions[parent]?.signals == false, parent != id else { continue }
            children[parent, default: []].append(id)
        }
        // 先处理上层：嵌套的轮次可能已经由更上层的祖先计过价。
        var pending = Array(Set(children.keys).subtracting(children.values.joined()))
        var kept: [String: [Turn]] = [:]
        var charges: [String: [Int: (date: Date, priced: Bool)]] = [:]
        while let parent = pending.popLast() {
            guard let ids = children.removeValue(forKey: parent), let ledger = sessions[parent] else { continue }
            pending += ids.filter { children[$0] != nil }
            let inherited = charges.removeValue(forKey: parent)
            var candidates = ledger.turns.enumerated().filter { window.contains($0.element.endedAt) }
                .sorted { $0.element.endedAt < $1.element.endedAt }[...]
            var ordered: [(id: String, offset: Int, turn: Turn)] = []
            for id in ids {
                guard let session = sessions[id] else { continue }
                kept[id] = []
                for (offset, turn) in session.turns.enumerated() where window.contains(turn.endedAt) {
                    ordered.append((id, offset, turn))
                }
            }
            ordered.sort { $0.turn.endedAt < $1.turn.endedAt }
            // 子轮次也可能并进更靠后的父轮次，账本认不出来，只能标成不完整。
            if !partial {
                var remaining = candidates
                var largest: [String: Int] = [:]
                for (_, _, child) in ordered.reversed() where child.tokens > 0 {
                    while let turn = remaining.last?.element, turn.endedAt >= child.endedAt {
                        remaining.removeLast()
                        for model in turn.models {
                            largest[model] = max(largest[model] ?? 0, turn.tokens)
                        }
                    }
                    if !child.models.isEmpty, child.models.allSatisfy({ largest[$0, default: 0] >= child.tokens }) {
                        partial = true
                        break
                    }
                }
            }
            var consumed = 0
            for (id, offset, child) in ordered {
                while let turn = candidates.first?.element, turn.endedAt < child.endedAt {
                    candidates.removeFirst()
                    consumed = 0
                }
                if let (slot, turn) = candidates.first, !child.models.isEmpty,
                   turn.endedAt.timeIntervalSince(child.endedAt) <= maximumFoldGap,
                   child.tokens <= turn.tokens - consumed,
                   child.models.allSatisfy(turn.models.contains) {
                    consumed += child.tokens
                    let (date, priced) = inherited?[slot] ?? (turn.endedAt, turn.cost != nil)
                    if children[id] != nil {
                        charges[id, default: [:]][offset] = (date, priced || child.cost != nil)
                    }
                    // 父轮次没算出价时，只补子代理的金额，Token 已经在父轮次里。
                    if !priced, let cost = child.cost {
                        let rows = child.rows.map {
                            ModelTokenUsage(
                                model: $0.model, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0,
                                outputTokens: 0, inputIncludesCache: true, valueUSD: $0.valueUSD)
                        }
                        kept[id, default: []].append(Turn(endedAt: date, tokens: 0, models: child.models, rows: rows, cost: cost))
                    }
                    continue
                }
                kept[id, default: []].append(child)
            }
        }
        if !children.isEmpty { partial = true }
        for (id, turns) in kept {
            sessions[id]?.turns = turns
        }
    }

    private static func signalsTurns(_ json: [String: Any], modified: Date) -> [Turn] {
        guard json["totalTokensBeforeCompaction"] != nil || json["contextTokensUsed"] != nil,
              let before = counter(json["totalTokensBeforeCompaction"] ?? 0),
              let context = counter(json["contextTokensUsed"] ?? 0), context <= Int.max - before
        else { return [] }
        let primary = (json["primaryModelId"] as? String).map { [$0] } ?? []
        let models = cleaned(primary + (json["modelsUsed"] as? [String] ?? []))
        let tokens = before + context
        // signals 没有按模型拆分，记到主模型上。
        return [Turn(endedAt: modified, tokens: tokens, models: models,
                     rows: [row(model: models.first ?? ModelUsageBreakdown.unknownModel, usage: [:], tokens: tokens)])]
    }

    private static func turn(_ record: [String: Any]) -> Turn? {
        guard let text = record["endedAt"] as? String, let endedAt = date(text) else { return nil }
        let usage = record["modelUsage"] as? [String: [String: Any]] ?? [:]
        let total: Int
        if let raw = record["totalTokens"] {
            guard let tokens = counter(raw) else { return nil }
            total = tokens
        } else {
            // agent-host 的轮次可能只有按模型的计数。
            guard !usage.isEmpty else { return nil }
            var sum = 0
            for row in usage.values {
                guard let tokens = modelTokens(row), tokens <= Int.max - sum else { return nil }
                sum += tokens
            }
            total = sum
        }
        let primary = (record["primaryModelId"] as? String).map { [$0] } ?? []
        let models = cleaned(usage.isEmpty ? primary : Array(usage.keys)).sorted()
        let priced = pricedRows(record, models: models, total: total)
        return Turn(
            endedAt: endedAt,
            tokens: total,
            models: models,
            rows: priced ?? unpricedRows(record, models: models, total: total),
            cost: priced.map { $0.reduce(0) { $0 + ($1.valueUSD ?? 0) } },
            partial: record["usageIsIncomplete"] as? Bool == true)
    }

    // 有一个模型算不出价，整轮就算不知道。CLI 自带的 costUsdTicks 含折扣，不用。
    private static func pricedRows(_ turn: [String: Any], models: [String], total: Int) -> [ModelTokenUsage]? {
        if let rows = turn["modelUsage"] {
            guard let usage = rows as? [String: Any], usage.isEmpty || usage.count == models.count else { return nil }
        }
        if models.count == 1, let model = models.first, let cost = price(model: model, usage: turn, tokens: total) {
            return [row(model: model, usage: turn, tokens: total, cost: cost)]
        }
        guard let usage = turn["modelUsage"] as? [String: [String: Any]], !usage.isEmpty else { return nil }
        var remaining = total
        var result: [ModelTokenUsage] = []
        for (model, counters) in usage {
            var counters = counters
            if usage.count == 1, counters["modelCalls"] == nil { counters["modelCalls"] = turn["modelCalls"] }
            guard let tokens = modelTokens(counters), tokens <= remaining,
                  let cost = price(model: model, usage: counters, tokens: tokens) else { return nil }
            remaining -= tokens
            result.append(row(model: model, usage: counters, tokens: tokens, cost: cost))
        }
        return remaining == 0 ? result : nil
    }

    private static func unpricedRows(_ turn: [String: Any], models: [String], total: Int) -> [ModelTokenUsage] {
        if models.count == 1 { return [row(model: models[0], usage: turn, tokens: total)] }
        let usage = turn["modelUsage"] as? [String: [String: Any]] ?? [:]
        let split = usage.compactMap { model, counters in
            modelTokens(counters).map { row(model: model, usage: counters, tokens: $0) }
        }
        // 拆分对不上总数时不硬分。
        if !split.isEmpty, split.count == usage.count, split.reduce(0, { $0 + $1.tokens }) == Int64(total) { return split }
        return [row(model: ModelUsageBreakdown.unknownModel, usage: [:], tokens: total)]
    }

    private static func price(model: String, usage: [String: Any], tokens: Int) -> Double? {
        guard let input = counter(usage["inputTokens"]), input <= tokens,
              let output = counter(usage["outputTokens"]), output == tokens - input,
              let cached = counter(usage["cachedReadTokens"]), cached <= input,
              counter(usage["cacheCreationTokens"] ?? 0) == 0 else { return nil }
        let name = model.hasSuffix("-build") ? String(model.dropLast("-build".count)) : model
        // 汇总了多次调用的大轮次判断不出每次的长上下文档位。
        guard name.hasPrefix("grok-"), input <= 199_999 || counter(usage["modelCalls"]) == 1 else { return nil }
        return CursorListPricing.costCents(
            model: name, input: Int64(input - cached), output: Int64(output),
            cacheRead: Int64(cached), cacheWrite: 0).map { $0 / 100 }
    }

    private static func row(model: String, usage: [String: Any], tokens: Int, cost: Double? = nil) -> ModelTokenUsage {
        var row = ModelTokenUsage(
            model: model,
            inputTokens: Int64(counter(usage["inputTokens"]) ?? 0),
            cacheReadTokens: Int64(counter(usage["cachedReadTokens"]) ?? 0),
            cacheWriteTokens: 0,
            outputTokens: Int64(counter(usage["outputTokens"]) ?? 0),
            inputIncludesCache: true,
            valueUSD: cost)
        if row.tokens != Int64(tokens) { row.reportedTotalTokens = Int64(tokens) }
        return row
    }

    private static func modelTokens(_ row: [String: Any]) -> Int? {
        if let total = row["totalTokens"] { return counter(total) }
        guard let input = counter(row["inputTokens"]), let output = counter(row["outputTokens"]),
              output <= Int.max - input else { return nil }
        return input + output
    }

    // JSON 里的 true 也能转成 Int，要单独排除。
    private static func counter(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let count = number as? Int, count >= 0 else { return nil }
        return count
    }

    private static func cleaned(_ models: [String]) -> [String] {
        models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
