import Foundation
import IslandCore
import SQLite3

final class AntigravityTests {
    private func data(_ value: String) -> Data { Data(value.utf8) }

    func hubDiscovery() {
        let hub = AntigravityHub.parse(data(#"{"pid":1858,"httpsPort":49800,"httpPort":49801,"lsVersion":"2.32.1","csrfToken":"sample-token"}"#))
        expectEqual(hub?.pid, 1858)
        expectEqual(hub?.csrfToken, "sample-token")
        expectEqual(hub?.endpoints.map(\.absoluteString) ?? [], [
            "https://127.0.0.1:49800/exa.language_server_pb.LanguageServerService/",
            "http://127.0.0.1:49801/exa.language_server_pb.LanguageServerService/"])
        expectEqual(AntigravityHub.parse(data(#"{"pid":7,"httpPort":49801,"csrfToken":"t"}"#))?.endpoints.count, 1)
        for bad in [#"{"pid":7,"httpPort":49801}"#, #"{"pid":7,"csrfToken":"t"}"#, #"{"pid":0,"httpPort":1,"csrfToken":"t"}"#,
                    #"{"pid":7,"httpPort":70000,"csrfToken":"t"}"#, "[]"] {
            expectNil(AntigravityHub.parse(data(bad)))
        }
    }

    func quotaSummary() throws {
        // The shape the desktop app's local server returned on 2026-11-17, values changed.
        let usage = try AntigravityProtocol.usage(data(#"""
            {"response":{"description":"…","groups":[
              {"displayName":"Gemini Models","buckets":[
                {"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.808,"resetTime":"2026-11-21T00:55:05Z"},
                {"bucketId":"gemini-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.96,"resetTime":"2026-11-17T04:22:48Z"},
                {"bucketId":"gemini-unknown","window":"weekly","resetTime":"2026-11-22T14:55:31Z"},
                {"bucketId":"gemini-off","window":"daily","remainingFraction":0.5,"disabled":true},
                {"bucketId":"gemini-new","displayName":"Burst","window":"burst","remainingFraction":1.4}]},
              {"displayName":"Claude and GPT models","buckets":[
                {"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.25,"resetTime":"2026-11-22T14:55:31Z"},
                {"bucketId":"3p-5h","window":"5h","remainingFraction":0.1}]}]}}
            """#))
        // Only Gemini, even when Claude/GPT is tighter. Five-hour first (the notch), weekly second
        // (the panel), then the rest; unknown and disabled buckets are left out; an unknown window keeps its own name.
        expectEqual(usage.quotas.map(\.label), ["Gemini 5 小时", "Gemini 每周", "Gemini Burst"])
        expectEqual(usage.quotas.map(\.percent), [96, 81, 100])
        expectEqual(usage.quotas.first?.id, "antigravity-gemini-5h")
        expectEqual(usage.quotas[1].resetsAt, UsageDecoder.date("2026-11-21T00:55:05Z"))
        expectEqual(usage.quotas.first?.monetary, false)
        expectAntigravityError(.usageUnavailable, try AntigravityProtocol.usage(data(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"a"}]}]}}"#)))
        expectAntigravityError(.usageUnavailable, try AntigravityProtocol.usage(data(#"{"response":{"groups":[{"displayName":"Claude and GPT models","buckets":[{"bucketId":"b","window":"5h","remainingFraction":0.5}]}]}}"#)))
        expectAntigravityError(.invalidResponse, try AntigravityProtocol.usage(data(#"{"response":{}}"#)))
        expectAntigravityError(.invalidResponse, try AntigravityProtocol.usage(data("nope")))
    }

    func identityAndStatus() {
        let identity = AntigravityProtocol.identity(data(#"{"userStatus":{"email":"a@example.com","userTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"},"planStatus":{"planInfo":{"planName":"Pro"}}}}"#))
        expectEqual(identity.email, "a@example.com")
        expectEqual(identity.plan, "Google AI Ultra")
        expectEqual(AntigravityProtocol.identity(data(#"{"userStatus":{"planStatus":{"planInfo":{"planName":"Pro"}}}}"#)).plan, "Pro")
        expectNil(AntigravityProtocol.identity(data("{}")).email)
        expectNoThrow(try AntigravityProtocol.validate(status: 200))
        expectAntigravityError(.http(500, nil), try AntigravityProtocol.validate(status: 500))
        let refused = data(#"{"code":"unauthenticated","message":"unauthenticated: missing CSRF token"}"#)
        expectAntigravityError(.http(401, "unauthenticated · unauthenticated: missing CSRF token"), try AntigravityProtocol.validate(status: 401, body: refused))
        expectEqual(AntigravityError.http(401, "unauthenticated").errorDescription, "Antigravity 请求失败（HTTP 401：unauthenticated）。")
    }

    /// Antigravity's own table, trimmed to the columns Sea Coffee selects plus the title it must not need.
    /// `backgroundColumn: false` is a table from before Antigravity added `not_fully_idle`.
    private func makeDatabase(_ url: URL, _ rows: [String], backgroundColumn: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '',
                last_modified_time datetime NOT NULL, workspace_uris text NOT NULL, status text NOT NULL DEFAULT '',
                parent_conversation_id text NOT NULL DEFAULT '', nesting_depth integer NOT NULL DEFAULT 0\(backgroundColumn ? ", not_fully_idle numeric NOT NULL DEFAULT false" : ""));
            """
        precondition(sqlite3_exec(db, schema + rows.joined(separator: ";"), nil, nil, nil) == SQLITE_OK)
    }
    private func insert(into url: URL, _ rows: [String]) {
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, rows.joined(separator: ";"), nil, nil, nil) == SQLITE_OK)
    }
    private func row(_ id: String, _ status: String, _ time: Date, workspace: String = #"["file:///Users/example/api"]"#,
                     parent: String = "", depth: Int = 0, background: Bool = false) -> String {
        let columns = "conversation_id, title, last_modified_time, workspace_uris, status, parent_conversation_id, nesting_depth" + (background ? ", not_fully_idle" : "")
        return "INSERT OR REPLACE INTO conversation_summaries (\(columns)) VALUES ('\(id)', 'secret title', '\(stamp(time))', '\(workspace)', '\(status)', '\(parent)', \(depth)\(background ? ", true" : ""))"
    }
    /// Go's text form: `2026-11-16 12:09:36.878149+00:00`.
    private func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS'000+00:00'"
        return formatter.string(from: date)
    }

    func conversations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        expectEqual(AntigravityStore.conversations(under: root, since: .distantPast)?.count, 0, "no database is no conversations")
        let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000)
        try makeDatabase(root.appendingPathComponent("antigravity-cli/conversation_summaries.db"), [
            row("run", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-5)),
            row("waiting", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-7), background: true),
            row("both", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-10), workspace: #"["file:///Users/example/%E8%AE%BA%E6%96%87"]"#),
            row("child", "CASCADE_RUN_STATUS_RUNNING", now, parent: "run", depth: 1),
            row("old", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-400_000)),
            row("never", "CASCADE_RUN_STATUS_IDLE", Date(timeIntervalSince1970: -62_135_596_800)),
        ])
        // The desktop app mirrors CLI conversations; its copy of `both` is older and must lose.
        try makeDatabase(root.appendingPathComponent("antigravity/conversation_summaries.db"), [
            row("both", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-60)),
            row("app", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-20), workspace: ""),
        ], backgroundColumn: false)
        let found = AntigravityStore.conversations(under: root, since: now.addingTimeInterval(-172800)) ?? []
        expectEqual(found.map(\.id), ["run", "waiting", "both", "app"], "top-level conversations of two days, newest first")
        expectEqual(found.map(\.status), ["CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_IDLE", "CASCADE_RUN_STATUS_IDLE", "CASCADE_RUN_STATUS_IDLE"])
        expectEqual(found.map(\.background), [false, true, false, false], "not_fully_idle read; a table without it reports none")
        expectEqual(found.map(\.project), ["api", "api", "论文", nil])
        // Julian-day arithmetic is good to well under a millisecond.
        expectEqual(abs((found.first?.modifiedAt ?? .distantPast).timeIntervalSince(now.addingTimeInterval(-5))) < 0.001, true, "text time decodes to the same instant")

        // Kettu's `agy acp` writes the CLI's table: running rows keep the previous turn's time while
        // the app's copy is stamped with every step but always idle.
        insert(into: root.appendingPathComponent("antigravity-cli/conversation_summaries.db"), [
            row("kettu", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-300), background: true),
            row("resumed", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-400_000), workspace: #"["file:///Users/example/old"]"#),
            row("forgotten", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-400_000)),
            row("continued", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-90)),
        ])
        insert(into: root.appendingPathComponent("antigravity/conversation_summaries.db"), [
            row("kettu", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-2)),
            row("resumed", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-1), workspace: ""),
            row("continued", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-30)),
        ])
        let mirrored = AntigravityStore.conversations(under: root, since: now.addingTimeInterval(-172800)) ?? []
        expectEqual(mirrored.map(\.id), ["resumed", "kettu", "run", "waiting", "both", "app", "continued"],
                    "a running CLI row days old is read when the app's copy is fresh; one nobody touches is not")
        let byID = Dictionary(uniqueKeysWithValues: mirrored.map { ($0.id, $0) })
        expectEqual(byID["kettu"]?.status, "CASCADE_RUN_STATUS_RUNNING", "the CLI's running row beats the app's fresher idle copy")
        expectEqual(byID["kettu"]?.background, true)
        expectEqual(abs((byID["kettu"]?.modifiedAt ?? .distantPast).timeIntervalSince(now.addingTimeInterval(-2))) < 0.001, true,
                    "active as of the app's latest copy")
        expectEqual(byID["resumed"]?.status, "CASCADE_RUN_STATUS_RUNNING")
        expectEqual(byID["resumed"]?.project, "old", "the CLI's workspace")
        expectEqual(byID["both"]?.status, "CASCADE_RUN_STATUS_IDLE", "the app's older running copy still loses")
        expectEqual(byID["continued"]?.status, "CASCADE_RUN_STATUS_RUNNING", "the app running it itself, newer than the CLI's row")

        try Data("not a database".utf8).write(to: root.appendingPathComponent("antigravity-cli/conversation_summaries.db"))
        expectEqual(AntigravityStore.conversations(under: root, since: now.addingTimeInterval(-172800))?.map(\.id), ["resumed", "kettu", "app", "continued", "both"],
                    "one unreadable database does not hide the other")
        try Data("not a database".utf8).write(to: root.appendingPathComponent("antigravity/conversation_summaries.db"))
        expectNil(AntigravityStore.conversations(under: root, since: .distantPast))
    }

    /// `agy acp` writes no discovery file; its log names the ports, its file name the pid.
    func acpServerDiscovery() {
        let log = Data("""
            I1121 14:38:51.828277      82 server.go:1269] Language server will attempt to listen on host localhost
            I1121 14:38:51.830134      82 server.go:1284] Language server listening on random port at 56294 for HTTPS (gRPC)
            I1121 14:38:51.830293      82 server.go:1292] Language server listening on random port at 56295 for HTTP
            I1121 14:38:59.000000      82 server.go:1284] Language server listening on random port at 60000 for HTTPS (gRPC)
            """.utf8)
        let hub = AntigravityHub.acpServer(log: log, pid: 45082)
        expectEqual(hub?.endpoints.map(\.absoluteString), ["https://127.0.0.1:56294/exa.language_server_pb.LanguageServerService/",
                                                          "http://127.0.0.1:56295/exa.language_server_pb.LanguageServerService/"],
                    "first ports of the launch, HTTPS first")
        expectEqual(hub?.csrfToken, "", "agy acp needs no token")
        expectNil(AntigravityHub.acpServer(log: Data("starting\nport at 99999 for HTTPS\n".utf8), pid: 1)) // no listening line is no server
        expectNil(AntigravityHub.acpServer(log: Data("listening on random port at 70000 for HTTP\n".utf8), pid: 1)) // out-of-range port
        expectNil(AntigravityHub.acpServer(log: log, pid: 0))
        expectEqual(AntigravityHub.acpLogPID("acp-server-20261121_143851-45082.log"), 45082)
        expectNil(AntigravityHub.acpLogPID("acp-server-20261121_143851-x.log"))
        expectNil(AntigravityHub.acpLogPID("language-server-45082.log"))
    }

    /// T3 Code runs `agy acp --gemini-dir ~/.t3/userdata/providers/antigravity/<hash>`.
    func linkedFolders() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = home.appendingPathComponent(".gemini"), linked = home.appendingPathComponent("providers")
        expectEqual(AntigravityStore.roots(base: base, linked: linked), [base], "no T3 folder is just ~/.gemini")
        let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000)
        let t3 = linked.appendingPathComponent("0f3a9c1e")
        try makeDatabase(t3.appendingPathComponent("antigravity-acp/conversation_summaries.db"), [
            row("t3", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(-3)),
        ])
        try makeDatabase(base.appendingPathComponent("antigravity/conversation_summaries.db"), [
            row("app", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-20)),
        ])
        try Data().write(to: linked.appendingPathComponent("stray-file"))
        let roots = AntigravityStore.roots(base: base, linked: linked)
        expectEqual(roots.map(\.lastPathComponent), [".gemini", "0f3a9c1e"], "subfolders only, files ignored")
        expectEqual(AntigravityStore.conversations(under: roots, since: now.addingTimeInterval(-172800))?.map(\.id), ["t3", "app"],
                    "T3 Code's conversations join the app's")
        let id = "0b90e9b2-ff91-4b88-9c9b-6481423ecbcd"
        try makeConversation(t3.appendingPathComponent("antigravity-acp/conversations/\(id).db"), [executorMetadata("gemini-4-neon-high")])
        expectEqual(AntigravityStore.model(under: roots, conversation: id), "gemini-4-neon-high", "model read from T3 Code's folder")
    }

    /// Several `agy acp` servers share T3 Code's folder; a new one rewrites every summary row as
    /// idle, so turns are taken from each live server's own log.
    func acpTurnsFromLog() throws {
        let a = "01cffd57-8cd1-446b-9be3-267ca78d0cfe", b = "eeb7619a-01f9-448b-8191-e618b9580dea"
        var open: Set<String> = []
        AntigravityStore.applyTurns("""
            I1123 09:30:45.589967     203 server.go:1242] Created conversation \(a) (backend=BACKEND_TYPE_UNSPECIFIED)
            I1123 09:30:45.707318     319 server.go:1826] Sending user message to conversation \(a) (items=2, media=0)
            I1123 09:30:47.987737     134 server.go:2352] Sending session_info_update for session \(a): title="secret title"
            I1123 09:30:54.713519     667 server.go:2738] Tool confirmation for conversation \(a) step 2 (approved=true)
            I1123 09:35:19.224471     240 server.go:1826] Sending user message to conversation \(b) (items=2, media=0)
            I1123 09:36:20.229766     390 server.go:1323] Stream goroutine exited for \(a), sending completion signal
            """, to: &open)
        expectEqual(open, [b], "a turn is open from its message to its stream's exit")
        AntigravityStore.applyTurns("x] Sending user message to conversation (items=1)\n", to: &open)
        expectEqual(open, [b], "a line without an id changes nothing")

        let now = Date(timeIntervalSince1970: 1_000)
        let rows = [AntigravityStore.Conversation(id: a, status: "CASCADE_RUN_STATUS_IDLE", modifiedAt: now, project: "api"),
                    AntigravityStore.Conversation(id: b, status: "CASCADE_RUN_STATUS_IDLE", modifiedAt: now, project: "seacoffee")]
        let marked = AntigravityStore.marking(rows, open: [b: now.addingTimeInterval(30)])
        expectEqual(marked.map(\.status), ["CASCADE_RUN_STATUS_IDLE", "CASCADE_RUN_STATUS_RUNNING"], "an overwritten idle row runs again")
        expectEqual(marked[1].modifiedAt, now.addingTimeInterval(30), "active as of the log's last write")
        expectEqual(marked[1].project, "seacoffee")

        // Read incrementally: a half-written line waits for the rest; a log no longer live is dropped.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("acp-server-20261123_093512-79695.log")
        try Data("I1123 server.go:1826] Sending user message to conversation \(b) (items=2)\nI1123 server.go:1323] Stream goroutine exi".utf8).write(to: log)
        let turns = ACPTurnLog()
        expectEqual(Array(turns.openTurns(in: [log]).keys), [b])
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("ted for \(b), sending completion signal\n".utf8))
        try handle.close()
        expectEqual(turns.openTurns(in: [log]).count, 0, "the split line ends the turn")
        try Data("I1123 server.go:1826] Sending user message to conversation \(a) (items=1)\n".utf8).write(to: log)
        expectEqual(Array(turns.openTurns(in: [log]).keys), [a], "a shorter file is read again from the start")
        expectEqual(turns.openTurns(in: []).count, 0, "an exited server keeps nothing open")
        expectEqual(AntigravityStore.liveACPLogs(under: [folder]).count, 0, "no antigravity-acp/log folder, no live servers")
    }

    /// Kettu's `agy acp` writes logs under `antigravity-cli/log` while T3 Code writes under
    /// `antigravity-acp/log`. Quota discovery scans both (newest launch first); turn tracking keeps
    /// scanning only `antigravity-acp/log` because Kettu's ACP servers keep one stream across turns.
    func liveACPLogFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let acpLogDir = root.appendingPathComponent("antigravity-acp/log")
        let cliLogDir = root.appendingPathComponent("antigravity-cli/log")
        try FileManager.default.createDirectory(at: acpLogDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliLogDir, withIntermediateDirectories: true)
        let files = [
            acpLogDir.appendingPathComponent("acp-server-20261216_150000-1001.log"),
            cliLogDir.appendingPathComponent("acp-server-20261216_161420-2002.log"),
            cliLogDir.appendingPathComponent("acp-server-20261216_162805-2003.log"),
            cliLogDir.appendingPathComponent("acp-server-20261216_163000-9999.log"),
            cliLogDir.appendingPathComponent("cli-20261216_162900.log"),
        ]
        for url in files { try Data().write(to: url) }
        let alive: Set<Int32> = [1001, 2002, 2003]

        let defaultLogs = AntigravityStore.liveACPLogs(under: [root], isLive: { alive.contains($0) })
        expectEqual(defaultLogs.map(\.lastPathComponent), ["acp-server-20261216_150000-1001.log"],
                    "default turn-tracking scan keeps antigravity-acp only")

        let quotaLogs = AntigravityStore.liveACPLogs(under: [root], folders: ["antigravity-acp", "antigravity-cli"],
                                                     isLive: { alive.contains($0) })
        expectEqual(quotaLogs.map(\.lastPathComponent), [
            "acp-server-20261216_162805-2003.log",
            "acp-server-20261216_161420-2002.log",
            "acp-server-20261216_150000-1001.log",
        ], "quota discovery finds live acp-server logs across both folders, newest first, ignoring dead pids and cli logs")
    }

    func runStates() {
        func conversation(_ status: String, _ seconds: TimeInterval) -> AntigravityStore.Conversation {
            AntigravityStore.Conversation(id: "c", status: "CASCADE_RUN_STATUS_" + status, modifiedAt: Date(timeIntervalSince1970: seconds), project: "api")
        }
        var s = SessionState(id: "antigravity:c", agent: .antigravity)
        s.consumeAntigravity(conversation("IDLE", 100))
        expectEqual(s.state, .unknown, "idle on first sight has no known outcome")
        expectEqual(s.transitionID, "")
        expectEqual(s.project, "api")
        s.consumeAntigravity(conversation("RUNNING", 110))
        expectEqual(s.state, .running)
        let started = s.transitionID
        s.consumeAntigravity(conversation("BUSY", 120))
        expectEqual(s.transitionID, started, "more work in the same turn is not a new transition")
        expectEqual(s.updatedAt, Date(timeIntervalSince1970: 120))
        s.consumeAntigravity(conversation("IDLE", 130))
        expectEqual(s.state, .completed)
        let finished = s.transitionID
        s.consumeAntigravity(conversation("IDLE", 130))
        expectEqual(s.transitionID, finished)
        s.consumeAntigravity(conversation("RUNNING", 140))
        s.consumeAntigravity(conversation("CANCELING", 150))
        expectEqual(s.state, .running)
        s.consumeAntigravity(conversation("IDLE", 151))
        expectEqual(s.state, .interrupted, "a turn seen canceling ends interrupted")
        s.consumeAntigravity(conversation("SOMETHING_NEW", 160))
        expectEqual(s.state, .unknown)

        // Background work (`not_fully_idle`): the turn ends while a command still runs, and the
        // agent is woken when it finishes (seen 2026-11-30 with a `brew install`).
        func waiting(_ seconds: TimeInterval) -> AntigravityStore.Conversation {
            AntigravityStore.Conversation(id: "c", status: "CASCADE_RUN_STATUS_IDLE", modifiedAt: Date(timeIntervalSince1970: seconds),
                                          project: "api", background: true)
        }
        s.consumeAntigravity(conversation("RUNNING", 200))
        s.consumeAntigravity(waiting(210))
        expectEqual(s.state, .running, "idle with a background task still running is not done")
        s.consumeAntigravity(waiting(220))
        expectEqual(s.state, .running)
        s.consumeAntigravity(conversation("IDLE", 230))
        expectEqual(s.state, .running, "the agent is about to be woken: wait one more poll")
        s.consumeAntigravity(conversation("RUNNING", 231))
        s.consumeAntigravity(conversation("IDLE", 240))
        expectEqual(s.state, .completed, "woken, then done")
        let done = s.transitionID
        s.consumeAntigravity(conversation("RUNNING", 250))
        s.consumeAntigravity(waiting(260))
        s.consumeAntigravity(conversation("IDLE", 270))
        expectEqual(s.state, .running)
        s.consumeAntigravity(conversation("IDLE", 270))
        expectEqual(s.state, .completed, "not woken: done on the next poll")
        expectEqual(s.transitionID != done, true, "a new completion")
        s.consumeAntigravity(conversation("RUNNING", 280))
        s.consumeAntigravity(conversation("CANCELING", 281))
        s.consumeAntigravity(waiting(282))
        expectEqual(s.state, .running)
        s.consumeAntigravity(conversation("IDLE", 290))
        expectEqual(s.state, .interrupted, "a canceled turn stays interrupted after its background work")

        var fresh = SessionState(id: "antigravity:d", agent: .antigravity)
        fresh.consumeAntigravity(waiting(300))
        expectEqual(fresh.state, .running, "first seen with a background task: running")
    }

    /// Protobuf wire format: a length-delimited field.
    private func field(_ number: Int, _ payload: [UInt8]) -> [UInt8] {
        func varint(_ value: Int) -> [UInt8] {
            var value = value, out: [UInt8] = []
            while value >= 0x80 { out.append(UInt8(value & 0x7f) | 0x80); value >>= 7 }
            return out + [UInt8(value)]
        }
        return varint(number << 3 | 2) + varint(payload.count) + payload
    }
    /// An `executor_metadata` blob: unrelated fields around the run configuration's model.
    private func executorMetadata(_ model: String) -> Data {
        let config = [0x08, 0x96, 0x01] + field(2, Array("secret prompt".utf8)) + field(28, Array(model.utf8))
        let other = field(28, Array("not-this".utf8))
        return Data([0x09, 1, 2, 3, 4, 5, 6, 7, 8] + field(3, other) + field(10, [0x15, 1, 2, 3, 4] + field(1, config)))
    }
    private func makeConversation(_ url: URL, _ blobs: [Data]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TABLE executor_metadata (idx integer PRIMARY KEY, data blob); CREATE TABLE steps (idx integer, step_payload blob)", nil, nil, nil) == SQLITE_OK)
        for (index, blob) in blobs.enumerated() {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO executor_metadata VALUES (?1, ?2)", -1, &statement, nil)
            sqlite3_bind_int(statement, 1, Int32(index))
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            precondition(sqlite3_step(statement) == SQLITE_DONE)
            sqlite3_finalize(statement)
        }
    }

    func conversationModel() throws {
        expectEqual(AntigravityStore.model(fromExecutorMetadata: executorMetadata("gemini-4-hydrogen-medium")), "gemini-4-hydrogen-medium")
        expectNil(AntigravityStore.model(fromExecutorMetadata: Data()))
        expectNil(AntigravityStore.model(fromExecutorMetadata: Data([0x52, 0x7f, 0x01])))
        expectNil(AntigravityStore.model(fromExecutorMetadata: Data(field(10, field(1, field(28, Array("two words".utf8)))))))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "0b90e9b2-ff91-4b88-9c9b-6481423ecbcd"
        expectNil(AntigravityStore.model(under: root, conversation: id))
        try makeConversation(root.appendingPathComponent("antigravity-cli/conversations/\(id).db"),
                             [executorMetadata("gemini-3.8-flash-high"), executorMetadata("gemini-4-neon-high")])
        expectEqual(AntigravityStore.model(under: root, conversation: id), "gemini-4-neon-high", "the latest turn's model")
        try makeConversation(root.appendingPathComponent("antigravity/conversations/empty.db"), [])
        expectNil(AntigravityStore.model(under: root, conversation: "empty"))
        expectNil(AntigravityStore.model(under: root, conversation: "../antigravity-cli/conversations/\(id)"))

        var asked = 0
        func conversation(_ status: String, _ seconds: TimeInterval) -> AntigravityStore.Conversation {
            AntigravityStore.Conversation(id: "c", status: "CASCADE_RUN_STATUS_" + status, modifiedAt: Date(timeIntervalSince1970: seconds), project: "api")
        }
        var s = SessionState(id: "antigravity:c", agent: .antigravity)
        var current = "gemini-4-hydrogen-medium"
        let lookup = { () -> String? in asked += 1; return current }
        s.consumeAntigravity(conversation("IDLE", 100), model: lookup)
        expectEqual(s.model, "gemini-4-hydrogen-medium", "read on first sight")
        s.consumeAntigravity(conversation("IDLE", 100), model: lookup)
        s.consumeAntigravity(conversation("RUNNING", 110), model: lookup)
        s.consumeAntigravity(conversation("BUSY", 120), model: lookup)
        expectEqual(asked, 2, "not read again until the state changes")
        current = "gemini-4-neon-high"
        s.consumeAntigravity(conversation("IDLE", 130), model: lookup)
        expectEqual(s.state, .completed)
        expectEqual(s.modelName, "gemini-4-neon-high", "the model that finished the turn")
        s.consumeAntigravity(conversation("RUNNING", 140), model: { nil })
        expectEqual(s.model, "gemini-4-neon-high", "an unreadable lookup keeps the last known model")
    }

    func monitorReportsCompletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("antigravity-cli/conversation_summaries.db")
        let now = Date()
        try makeDatabase(db, [row("a", "CASCADE_RUN_STATUS_RUNNING", now), row("idle", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(-30))])
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(sources: [SessionSource(agent: .antigravity, path: root.path, isDatabase: true)]) { received = $0 }
        monitor.poll()
        expectEqual(received?.sessions.map(\.state), [.running, .unknown])
        expectEqual(received?.sessions.first?.id, "antigravity:a")
        expectEqual(received?.finished.count, 0)
        var handle: OpaquePointer?
        precondition(sqlite3_open(db.path, &handle) == SQLITE_OK)
        sqlite3_exec(handle, row("a", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(2)), nil, nil, nil)
        sqlite3_close(handle)
        monitor.poll()
        expectEqual(received?.finished.map(\.state), [.completed])
        expectEqual(received?.finished.first?.agent, .antigravity)
        expectEqual(received?.finished.first?.project, "api")
        expectNil(received?.finished.first?.model)
        monitor.poll()
        expectEqual(received?.finished.count, 0, "a finished turn is announced once")

        // A background command outlives the turn: nothing is announced until it is done.
        func write(_ sql: String) {
            precondition(sqlite3_open(db.path, &handle) == SQLITE_OK)
            sqlite3_exec(handle, sql, nil, nil, nil)
            sqlite3_close(handle)
        }
        write(row("a", "CASCADE_RUN_STATUS_RUNNING", now.addingTimeInterval(4)))
        monitor.poll()
        write(row("a", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(6), background: true))
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .running, "Antigravity still shows a task running")
        expectEqual(received?.finished.count, 0)
        write(row("a", "CASCADE_RUN_STATUS_IDLE", now.addingTimeInterval(8)))
        monitor.poll()
        expectEqual(received?.finished.count, 0, "held one poll for the agent to be woken")
        monitor.poll()
        expectEqual(received?.finished.map(\.state), [.completed])
        monitor.poll()
        expectEqual(received?.finished.count, 0)
    }

    /// Kettu's turn as recorded on 2026-12-12: the CLI's row runs with the last turn's time while
    /// the desktop app restamps its idle copy at every step. The turn ends once, when the CLI says so.
    func desktopMirrorKeepsTurnRunning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("antigravity-cli/conversation_summaries.db")
        let app = root.appendingPathComponent("antigravity/conversation_summaries.db")
        let start = Date()
        try makeDatabase(cli, [row("k", "CASCADE_RUN_STATUS_IDLE", start)])
        try makeDatabase(app, [row("k", "CASCADE_RUN_STATUS_IDLE", start)])
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(sources: [SessionSource(agent: .antigravity, path: root.path, isDatabase: true)]) { received = $0 }
        monitor.poll()
        insert(into: cli, [row("k", "CASCADE_RUN_STATUS_RUNNING", start, background: true)])
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .running)
        var finished = 0
        for step in 1...4 {
            insert(into: app, [row("k", "CASCADE_RUN_STATUS_IDLE", start.addingTimeInterval(Double(step) * 5))])
            monitor.poll()
            finished += received?.finished.count ?? 0
            expectEqual(received?.sessions.first?.state, .running, "step \(step): the app's idle copy does not end the turn")
        }
        expectEqual(finished, 0, "nothing announced mid-turn")
        insert(into: cli, [row("k", "CASCADE_RUN_STATUS_IDLE", start.addingTimeInterval(23))])
        insert(into: app, [row("k", "CASCADE_RUN_STATUS_IDLE", start.addingTimeInterval(23))])
        monitor.poll()
        expectEqual(received?.finished.map(\.state), [.completed], "announced when the CLI's row goes idle")
        monitor.poll()
        expectEqual(received?.finished.count, 0, "and only once")
    }

    private func expectAntigravityError<T>(_ expected: AntigravityError, _ expression: @autoclosure () throws -> T,
                                           file: StaticString = #filePath, line: UInt = #line) {
        do { _ = try expression(); expectEqual("no error", "\(expected)", file: file, line: line) }
        catch let error as AntigravityError { expectEqual(error, expected, file: file, line: line) }
        catch { expectEqual("\(error)", "\(expected)", file: file, line: line) }
    }
}
