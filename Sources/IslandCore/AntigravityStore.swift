import Foundation
import SQLite3

/// Antigravity (the `agy` CLI, its ACP server and the desktop app) lists its conversations in
/// `~/.gemini/antigravity-cli/conversation_summaries.db`, `~/.gemini/antigravity/…` and
/// `~/.gemini/antigravity-acp/…`, one row
/// per conversation with a live run status. Only status, times and workspace folders are
/// selected — never the title, preview or search index, which hold conversation text. Each
/// conversation's own database (`conversations/<id>.db`) is opened only for its model name.
public enum AntigravityStore {
    public struct Conversation: Equatable, Sendable {
        public let id: String
        /// `CASCADE_RUN_STATUS_IDLE`, `_RUNNING`, `_BUSY` or `_CANCELING`.
        public let status: String
        public let modifiedAt: Date
        public let project: String?
        /// Antigravity's `not_fully_idle`: a background task (a command still running after the
        /// agent's turn ended) or a subagent is still working. The agent is woken when it ends,
        /// and the app shows "1 task running" meanwhile.
        public let background: Bool
        public init(id: String, status: String, modifiedAt: Date, project: String?, background: Bool = false) {
            self.id = id; self.status = status; self.modifiedAt = modifiedAt; self.project = project; self.background = background
        }
        var isRunning: Bool {
            ["CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY", "CASCADE_RUN_STATUS_CANCELING"].contains(status) || background
        }
    }

    /// `agy acp` (used by editors such as T3 Code) keeps its own `antigravity-acp` folder.
    static let folders = ["antigravity-cli", "antigravity", "antigravity-acp"]

    /// The desktop app's folder. Besides its own conversations it mirrors those of the CLI and
    /// `agy acp` beside it, but always as idle and stamped with each new step, while the CLI's
    /// own row says running and keeps the previous turn's time until the turn ends (seen
    /// 2026-12-12 with Kettu). So a mirrored conversation takes its status from the CLI's row.
    static let desktopFolder = "antigravity"

    /// Gemini folders to search: `base` (normally `~/.gemini`) plus each one T3 Code gives its
    /// `agy acp` with `--gemini-dir` (`~/.t3/userdata/providers/antigravity/<hash>`). Listed on
    /// every poll, since T3 Code may add a folder while Sea Coffee runs.
    public static func roots(base: URL, linked: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: linked, includingPropertiesForKeys: [.isDirectoryKey],
                                                                      options: [.skipsHiddenFiles])) ?? []
        let dirs = children.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return [base] + dirs.sorted { $0.path < $1.path }
    }

    public static func conversations(under root: URL, since: Date, limit: Int = 100) -> [Conversation]? {
        conversations(under: [root], since: since, limit: limit)
    }

    /// Top-level conversations changed since `since`, newest first. A conversation in both the
    /// desktop app's table and a CLI or `agy acp` one is the CLI's, mirrored by the app: its
    /// status comes from the CLI's row, its time from whichever row moved last. Otherwise the
    /// fresher row of each id wins. Returns nil when a database exists but cannot be read right
    /// now; none at all is an empty list.
    public static func conversations(under roots: [URL], since: Date, limit: Int = 100) -> [Conversation]? {
        var mirrored: [String: Conversation] = [:], owned: [String: Conversation] = [:]
        var failed = false
        func collect(_ folder: String, also ids: [String], into table: inout [String: Conversation]) {
            for root in roots {
                let url = root.appendingPathComponent(folder).appendingPathComponent("conversation_summaries.db")
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                guard let rows = read(url, since: since, also: ids, limit: limit) else { failed = true; continue }
                for row in rows where table[row.id].map({ $0.modifiedAt < row.modifiedAt }) ?? true { table[row.id] = row }
            }
        }
        collect(desktopFolder, also: [], into: &mirrored)
        // While running, the CLI's row keeps the previous turn's time, which may be days old: the
        // app's fresh copy names the conversation, so the CLI's row is read whatever its time.
        let named = Array(mirrored.keys)
        for folder in folders where folder != desktopFolder { collect(folder, also: named, into: &owned) }
        let latest = mirrored.merging(owned) { mirror, own in
            // The app running the conversation itself would say so in its own copy.
            let source = mirror.isRunning && mirror.modifiedAt > own.modifiedAt ? mirror : own
            return Conversation(id: own.id, status: source.status, modifiedAt: max(own.modifiedAt, mirror.modifiedAt),
                                project: own.project ?? mirror.project, background: source.background)
        }
        if failed && latest.isEmpty { return nil }
        return Array(latest.values.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(limit))
    }

    /// Rows changed since `since`, plus the rows of `ids` however old.
    private static func read(_ url: URL, since: Date, also ids: [String], limit: Int) -> [Conversation]? {
        // A skipped poll is retried two seconds later.
        guard let db = open(url) else { return nil }
        defer { sqlite3_close(db) }
        let named = ids.isEmpty ? "" : " OR conversation_id IN (" + ids.indices.map { "?\($0 + 3)" }.joined(separator: ", ") + ")"
        // Times are text (`2026-11-16 12:09:36.878149+00:00`); subagent conversations are nested.
        func sql(background: String) -> String {
            """
            SELECT conversation_id, status, (julianday(last_modified_time) - 2440587.5) * 86400.0, workspace_uris, \(background)
            FROM conversation_summaries
            WHERE nesting_depth = 0 AND parent_conversation_id = ''
              AND (julianday(last_modified_time) >= julianday(?1, 'unixepoch')\(named))
            ORDER BY last_modified_time DESC LIMIT ?2
            """
        }
        var statement: OpaquePointer?
        // A table from before `not_fully_idle` existed has no background tasks to report.
        guard sqlite3_prepare_v2(db, sql(background: "not_fully_idle"), -1, &statement, nil) == SQLITE_OK
                || sqlite3_prepare_v2(db, sql(background: "0"), -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
        sqlite3_bind_int(statement, 2, Int32(limit + ids.count))
        // SQLITE_TRANSIENT: SQLite copies each id.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, id) in ids.enumerated() { sqlite3_bind_text(statement, Int32(index + 3), id, -1, transient) }
        var rows: [Conversation] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            guard let id = sqlite3_column_text(statement, 0).map({ String(cString: $0) }), !id.isEmpty,
                  sqlite3_column_type(statement, 2) != SQLITE_NULL else { continue }
            let status = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let workspaces = sqlite3_column_text(statement, 3).map { String(cString: $0) } ?? ""
            rows.append(Conversation(id: id, status: status,
                                     modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                                     project: project(workspaces), background: sqlite3_column_int(statement, 4) != 0))
        }
        return rows
    }

    /// The model behind a conversation's latest turn, e.g. `gemini-4-hydrogen-medium`, from
    /// `<folder>/conversations/<id>.db`. Only the newest `executor_metadata` row is read — the
    /// turn's run configuration — and only its model name is kept; steps, prompts and the
    /// generation log are never selected. Nil when no turn has been recorded or it is unreadable.
    public static func model(under root: URL, conversation id: String) -> String? {
        model(under: [root], conversation: id)
    }

    public static func model(under roots: [URL], conversation id: String) -> String? {
        // Ids are UUIDs; anything else must not become a path.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        let candidates = roots.flatMap { root in folders.map { root.appendingPathComponent($0).appendingPathComponent("conversations").appendingPathComponent(id + ".db") } }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { modified($0) > modified($1) }
        for url in candidates {
            if let blob = latestExecutorMetadata(url), let name = model(fromExecutorMetadata: blob) { return name }
        }
        return nil
    }

    private static func modified(_ url: URL) -> Date {
        let wal = (try? FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.modificationDate]) as? Date
        let main = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        return max(wal ?? .distantPast, main ?? .distantPast)
    }

    private static func latestExecutorMetadata(_ url: URL) -> Data? {
        guard let db = open(url) else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data FROM executor_metadata ORDER BY idx DESC LIMIT 1", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    /// The run configuration's model: protobuf field 10 → 1 → 28.
    public static func model(fromExecutorMetadata data: Data) -> String? {
        guard let raw = ProtobufText.string(in: data, path: [10, 1, 28]) else { return nil }
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 80, !name.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return name
    }

    /// Read-only, never waiting on Antigravity's writer and never leaving files in its folder.
    private static func open(_ url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        // Without a `-wal` file nobody is writing. Opening such a WAL database read-only would
        // create `-wal` and `-shm` files in Antigravity's folder; `immutable` reads it untouched.
        let idle = !FileManager.default.fileExists(atPath: url.path + "-wal")
        let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        let uri = "file:\(path)?mode=ro" + (idle ? "&immutable=1" : "")
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); return nil
        }
        // A skipped read is retried on the next state change.
        sqlite3_busy_timeout(db, 150)
        return db
    }

    /// `["file:///Users/example/api"]` → `api`.
    static func project(_ workspaces: String) -> String? {
        guard let uris = try? JSONSerialization.jsonObject(with: Data(workspaces.utf8)) as? [String],
              let first = uris.first, let url = URL(string: first), url.isFileURL else { return nil }
        let name = url.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    // MARK: - `agy acp` turns

    /// The summary row cannot be trusted while T3 Code runs several `agy acp` servers on one
    /// Gemini folder: each new server, on start-up, rewrites every row from its own view, so a
    /// turn running in another server reads as idle (seen 2026-11-23). Each server's log records
    /// its own turns — `Sending user message to conversation <id>` as one starts and
    /// `Stream goroutine exited for <id>, sending completion signal` as it ends — so a
    /// conversation with a turn open in a live server's log is shown running whatever its row says.
    public static let acpTurns = ACPTurnLog()

    /// Logs of `agy acp` servers that are still running: `<root>/<folder>/log/acp-server-<time>-<pid>.log`
    /// whose pid is alive and is still `agy`, since pids are reused. Newest launch first.
    /// Turn tracking only reads `antigravity-acp` (T3 Code); quota discovery also passes `antigravity-cli`
    /// (where Kettu's `agy acp` writes its logs, which keep one stream open across turns).
    public static func liveACPLogs(under roots: [URL], folders: [String] = ["antigravity-acp"],
                                   isLive: (Int32) -> Bool = defaultLiveACPProcess) -> [URL] {
        roots.flatMap { root in
            folders.flatMap { sub -> [URL] in
                let folder = root.appendingPathComponent(sub).appendingPathComponent("log")
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                return names.filter { name in
                    guard let pid = AntigravityHub.acpLogPID(name) else { return false }
                    return isLive(pid)
                }.map { folder.appendingPathComponent($0) }
            }
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public static func defaultLiveACPProcess(_ pid: Int32) -> Bool {
        // Signal 0 only asks whether the process exists.
        kill(pid, 0) == 0 && isAntigravity(pid)
    }

    static func isAntigravity(_ pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let name = URL(fileURLWithPath: String(cString: buffer)).lastPathComponent.lowercased()
        return name == "agy" || name.contains("antigravity")
    }

    /// Applies one stretch of an `agy acp` log to the set of conversations with a turn open.
    /// Only the conversation id is taken from a line; titles and other text are never kept.
    public static func applyTurns(_ text: Substring, to open: inout Set<String>) {
        func id(after marker: String, in line: Substring) -> String? {
            guard let range = line.range(of: marker) else { return nil }
            let id = line[range.upperBound...].prefix { $0.isHexDigit || $0 == "-" }
            return id.isEmpty || id.count > 64 ? nil : String(id)
        }
        for line in text.split(separator: "\n") {
            if let started = id(after: "] Sending user message to conversation ", in: line) {
                open.insert(started)
            } else if let ended = id(after: "] Stream goroutine exited for ", in: line) {
                open.remove(ended)
            }
        }
    }

    /// Rows whose conversation has a turn open in a live server: shown running, last active
    /// when that server last wrote its log. Other rows are left as Antigravity wrote them.
    public static func marking(_ rows: [Conversation], open: [String: Date]) -> [Conversation] {
        rows.map { row in
            guard let active = open[row.id] else { return row }
            let running = ["CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY", "CASCADE_RUN_STATUS_CANCELING"].contains(row.status)
            return Conversation(id: row.id, status: running ? row.status : "CASCADE_RUN_STATUS_RUNNING",
                                modifiedAt: max(row.modifiedAt, active), project: row.project, background: row.background)
        }
    }
}

/// Follows `agy acp` logs from where the last poll stopped, so a long log is read once.
public final class ACPTurnLog: @unchecked Sendable {
    private struct File { var offset: UInt64 = 0; var pending = Data(); var open: Set<String> = [] }
    private var files: [String: File] = [:]
    private let lock = NSLock()

    public init() {}

    /// Conversations with a turn open in any of `logs`, each with that log's last write. Logs
    /// no longer passed (their server exited) are forgotten.
    public func openTurns(in logs: [URL]) -> [String: Date] {
        lock.lock(); defer { lock.unlock() }
        var kept: [String: File] = [:]
        var result: [String: Date] = [:]
        for url in logs {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value else { continue }
            var file = files[url.path] ?? File()
            if size < file.offset { file = File() } // replaced or truncated
            if size > file.offset, let handle = FileHandle(forReadingAtPath: url.path) {
                try? handle.seek(toOffset: file.offset)
                let chunk = (try? handle.read(upToCount: Int(min(size - file.offset, 16 << 20)))) ?? Data()
                try? handle.close()
                file.offset += UInt64(chunk.count)
                let data = file.pending + chunk
                if let newline = data.lastIndex(of: 0x0a) {
                    AntigravityStore.applyTurns(Substring(String(decoding: data[data.startIndex..<newline], as: UTF8.self)), to: &file.open)
                    file.pending = Data(data[data.index(after: newline)...])
                } else {
                    file.pending = data
                }
                // A line this long is not a turn boundary.
                if file.pending.count > 64 * 1024 { file.pending = Data() }
            }
            kept[url.path] = file
            let modified = attributes[.modificationDate] as? Date ?? .distantPast
            for id in file.open { result[id] = max(result[id] ?? .distantPast, modified) }
        }
        files = kept
        return result
    }
}

extension SessionState {
    /// `model` looks up the latest turn's model; it is asked on first sight and on each state
    /// change, not on every poll, since it opens the conversation's own database.
    public mutating func consumeAntigravity(_ conversation: AntigravityStore.Conversation, model: () -> String? = { nil }) {
        if let project = conversation.project { self.project = project }
        let firstSight = updatedAt == .distantPast
        // A phase of a running turn, kept as the transition's prefix: `canceling` (ends
        // interrupted), `background` (turn over, background work left) and `settling`.
        let phase = transitionID.prefix { $0 != ":" }
        let next: RunState
        var mark: String?
        switch conversation.status {
        case "CASCADE_RUN_STATUS_CANCELING": next = .running; mark = "canceling"
        case "CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY":
            next = .running
            if phase == "background" || phase == "settling" { mark = RunState.running.rawValue } // woken up
        // The agent's turn ended but a background command or subagent still works, and the agent
        // is woken when it ends (Antigravity shows "1 task running"): not done yet.
        case "CASCADE_RUN_STATUS_IDLE" where conversation.background:
            next = .running
            if phase != "canceling" { mark = "background" }
        // A conversation returns to idle after each turn; one first seen idle has no known outcome.
        case "CASCADE_RUN_STATUS_IDLE":
            if state != .running { next = state }
            else if phase == "canceling" { next = .interrupted }
            // Background work just ended and the agent is about to be woken (a moment later):
            // one more poll before calling the task done, so it is not announced twice.
            else if phase == "background" { next = .running; mark = "settling" }
            else { next = .completed }
        default: next = .unknown
        }
        let changed = next != state
        if changed || mark.map({ $0 != phase }) == true {
            state = next
            transitionID = "\(mark ?? next.rawValue):\(conversation.modifiedAt.timeIntervalSince1970)"
        }
        // A turn can switch models; the one that ran it is read again as it ends.
        if firstSight || changed, let name = model() { self.model = name }
        updatedAt = max(updatedAt, conversation.modifiedAt)
    }
}

/// Just enough protobuf wire-format reading to pull one string out of a nested message.
enum ProtobufText {
    /// The first length-delimited field at `path` that holds valid UTF-8; nil on malformed input.
    static func string(in data: Data, path: [Int]) -> String? {
        guard let field = path.first else { return nil }
        let bytes = [UInt8](data)
        var index = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]; index += 1
                result |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
            return nil
        }
        while index < bytes.count {
            guard let key = varint(), key >> 3 > 0 else { return nil }
            switch key & 7 {
            case 0: guard varint() != nil else { return nil }
            case 1: index += 8
            case 5: index += 4
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - index) else { return nil }
                let payload = Data(bytes[index..<index + Int(length)])
                index += Int(length)
                guard key >> 3 == UInt64(field) else { continue }
                if path.count == 1 {
                    if let text = String(data: payload, encoding: .utf8) { return text }
                } else if let found = string(in: payload, path: Array(path.dropFirst())) {
                    return found
                }
            default: return nil
            }
            if index > bytes.count { return nil }
        }
        return nil
    }
}
