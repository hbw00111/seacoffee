import Foundation
import IslandCore

final class AgentSessionTests {
    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    private func claude(_ type: String, at time: String, _ message: [String: Any], extra: [String: Any] = [:]) -> Data {
        json(["type": type, "timestamp": time, "cwd": "/Users/example/seacoffee", "message": message].merging(extra) { $1 })
    }

    func claudeTurns() {
        var s = SessionState(id: "c", agent: .claude)
        expectEqual(s.project, "Claude Code")
        s.consumeClaude(claude("user", at: "2026-09-26T03:00:00Z", ["role": "user", "content": "fix the bug"]))
        expectEqual(s.state, .running)
        expectEqual(s.project, "seacoffee")
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:00:05Z", ["id": "m1", "model": "claude-opus-5-5", "stop_reason": "tool_use", "content": [["type": "tool_use"]]]))
        expectEqual(s.modelName, "claude-opus-5-5")
        s.consumeClaude(claude("user", at: "2026-09-26T03:00:09Z", ["content": [["type": "tool_result", "content": "ok"]]]))
        expectEqual(s.state, .running, "tool calls and results keep the turn running")
        expectEqual(s.updatedAt, UsageDecoder.date("2026-09-26T03:00:09Z"))
        // Subagent transcripts and meta lines never end the parent turn.
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:00:10Z", ["id": "side", "stop_reason": "end_turn"], extra: ["isSidechain": true]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:00:10Z", ["content": "<command>"], extra: ["isMeta": true]))
        expectEqual(s.state, .running)
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:00:12Z", ["id": "m2", "stop_reason": "end_turn", "content": [["type": "thinking"]]]))
        expectEqual(s.state, .completed)
        let finished = s.transitionID
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:00:12Z", ["id": "err", "model": "<synthetic>", "stop_reason": "end_turn"]))
        expectEqual(s.modelName, "claude-opus-5-5", "error placeholders are not a model")
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:00:12Z", ["id": "m2", "stop_reason": "end_turn", "content": [["type": "text"]]]))
        expectEqual(s.transitionID, finished, "split blocks of one message complete once")
        s.consumeClaude(claude("user", at: "2026-09-26T03:01:00Z", ["content": [["type": "text", "text": "again"]]]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:01:04Z", ["content": [["type": "text", "text": "[Request interrupted by user for tool use]"]]]))
        expectEqual(s.state, .interrupted)
        s.consumeClaude(claude("user", at: "2026-09-26T02:00:00Z", ["content": "older"]))
        expectEqual(s.state, .interrupted, "out-of-order lines are ignored")
        s.consumeClaude(Data("not json".utf8))
        expectEqual(s.state, .interrupted)
        // Local slash commands and `!` shell commands write user lines but no model turn.
        s.consumeClaude(claude("user", at: "2026-09-26T03:02:00Z", ["content": "<command-name>/context</command-name>\n<command-message>context</command-message>"]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:02:01Z", ["content": "<local-command-stdout>Compacted </local-command-stdout>"]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:02:02Z", ["content": [["type": "text", "text": "<bash-input>ls</bash-input>"]]]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:02:03Z", ["content": "<bash-stdout>a</bash-stdout><bash-stderr></bash-stderr>"]))
        s.consumeClaude(claude("user", at: "2026-09-26T03:02:04Z", ["content": "This session is being continued from a previous conversation."],
                               extra: ["isCompactSummary": true, "isVisibleInTranscriptOnly": true]))
        expectEqual(s.state, .interrupted, "local commands and compact summaries do not start a turn")
        // A prompt-style command is marked running by its first assistant line.
        s.consumeClaude(claude("user", at: "2026-09-26T03:03:00Z", ["content": "<command-name>/review</command-name>"]))
        s.consumeClaude(claude("assistant", at: "2026-09-26T03:03:02Z", ["id": "m3", "content": [["type": "thinking"]]]))
        expectEqual(s.state, .running)
    }

    /// Claude Code over its usage limit: the failed request is a `<synthetic>` reply, and the
    /// finished background tasks it queues afterwards are recorded but never sent.
    func claudeRateLimit() {
        var s = SessionState(id: "c", agent: .claude)
        let request: (String) -> Data = { self.json(["type": "api-request", "timestamp": $0, "querySource": "sdk"]) }
        let limit: [String: Any] = ["isApiErrorMessage": true, "error": "rate_limit", "apiError": "usage_limit_reached"]
        s.consumeClaude(claude("user", at: "2026-11-30T08:16:28.258Z", ["content": "<task-notification> <task-id>a1</task-id>"]))
        s.consumeClaude(request("2026-11-30T08:16:28.281Z"))
        expectEqual(s.state, .running)
        s.consumeClaude(claude("assistant", at: "2026-11-30T08:16:28.923Z", ["id": "e1", "model": "<synthetic>", "stop_reason": "stop_sequence",
                                                                              "content": [["type": "text", "text": "You've hit your 5-hour limit"]]], extra: limit))
        expectEqual(s.state, .failed, "a request that hit the limit fails the turn")
        let failed = s.transitionID
        s.consumeClaude(claude("user", at: "2026-11-30T08:16:30.559Z", ["content": "<task-notification> <task-id>a2</task-id>"]))
        s.consumeClaude(claude("user", at: "2026-11-30T08:19:28.568Z", ["content": [["type": "text", "text": "keep going"]]]))
        expectEqual(s.state, .failed, "prompts queued over the limit are never sent")
        expectEqual(s.transitionID, failed)
        // Once the limit resets, the request that goes out starts the turn.
        s.consumeClaude(claude("user", at: "2026-11-30T10:31:00.000Z", ["content": "again"]))
        expectEqual(s.state, .failed)
        s.consumeClaude(request("2026-11-30T10:31:00.040Z"))
        expectEqual(s.state, .running)
        s.consumeClaude(claude("assistant", at: "2026-11-30T10:31:04Z", ["id": "m1", "model": "claude-opus-5-5", "stop_reason": "end_turn"]))
        expectEqual(s.state, .completed)
        // Back to normal: a prompt starts the turn by itself.
        s.consumeClaude(claude("user", at: "2026-11-30T10:32:00Z", ["content": "next"]))
        expectEqual(s.state, .running)

        // Older Claude Code writes no request lines: the first reply starts the turn.
        var old = SessionState(id: "o", agent: .claude)
        old.consumeClaude(claude("user", at: "2026-11-30T08:00:00Z", ["content": "go"]))
        old.consumeClaude(claude("assistant", at: "2026-11-30T08:00:01Z", ["id": "e2", "model": "<synthetic>", "stop_reason": "stop_sequence"], extra: limit))
        old.consumeClaude(claude("user", at: "2026-11-30T10:31:00Z", ["content": "again"]))
        expectEqual(old.state, .failed)
        old.consumeClaude(claude("assistant", at: "2026-11-30T10:31:03Z", ["id": "m2", "model": "claude-opus-5-5", "stop_reason": "tool_use", "content": [["type": "tool_use"]]]))
        expectEqual(old.state, .running)

        // Other failed requests end the turn too, but the next prompt is sent as usual.
        var auth = SessionState(id: "a", agent: .claude)
        auth.consumeClaude(claude("user", at: "2026-11-30T08:00:00Z", ["content": "go"]))
        auth.consumeClaude(claude("assistant", at: "2026-11-30T08:00:01Z", ["id": "e3", "model": "<synthetic>", "stop_reason": "stop_sequence"],
                                  extra: ["isApiErrorMessage": true, "error": "authentication_failed"]))
        expectEqual(auth.state, .failed)
        auth.consumeClaude(claude("user", at: "2026-11-30T08:01:00Z", ["content": "try again"]))
        expectEqual(auth.state, .running)
        // A response cut off mid-stream is retried within the same turn.
        auth.consumeClaude(claude("assistant", at: "2026-11-30T08:01:05Z", ["id": "e4", "model": "<synthetic>", "stop_reason": "tool_use"],
                                  extra: ["isApiErrorMessage": true, "error": "server_error", "apiError": "connection_failed"]))
        expectEqual(auth.state, .running)
    }

    private func askUserQuestion(_ id: String, at time: String, extra: [String: Any] = [:]) -> Data {
        claude("assistant", at: time, ["id": "m-\(id)", "model": "claude-opus-5-5", "stop_reason": "tool_use",
                                        "content": [["type": "tool_use", "id": id, "name": "AskUserQuestion", "input": ["questions": []]]]], extra: extra)
    }
    private func toolResult(_ id: String, at time: String) -> Data {
        claude("user", at: time, ["content": [["type": "tool_result", "tool_use_id": id, "content": "ok"]]])
    }

    func claudeQuestions() {
        var s = SessionState(id: "c", agent: .claude)
        s.consumeClaude(claude("user", at: "2026-09-29T03:00:00Z", ["content": "plan it"]))
        expectNil(s.question)
        expectEqual(s.awaitingAnswer, false)
        s.consumeClaude(askUserQuestion("toolu_1", at: "2026-09-29T03:00:05Z"))
        expectEqual(s.question?.id, "toolu_1")
        expectEqual(s.question?.blocking, true)
        expectEqual(s.awaitingAnswer, true, "the tool call is unanswered until its result arrives")
        expectEqual(s.state, .running, "waiting on the user is still a running turn")
        // Streamed blocks of the same call repeat the id; other tools never count as questions.
        s.consumeClaude(askUserQuestion("toolu_1", at: "2026-09-29T03:00:05Z"))
        s.consumeClaude(claude("assistant", at: "2026-09-29T03:00:06Z", ["id": "m2", "stop_reason": "tool_use",
            "content": [["type": "tool_use", "id": "toolu_bash", "name": "Bash"]]]))
        expectEqual(s.question?.id, "toolu_1")
        s.consumeClaude(toolResult("toolu_other", at: "2026-09-29T03:00:07Z"))
        expectEqual(s.awaitingAnswer, true, "a result for another call does not answer it")
        s.consumeClaude(toolResult("toolu_1", at: "2026-09-29T03:00:20Z"))
        expectEqual(s.awaitingAnswer, false)
        expectEqual(s.state, .running)
        s.consumeClaude(askUserQuestion("toolu_1", at: "2026-09-29T03:00:20Z"))
        expectEqual(s.awaitingAnswer, false, "an answered call is not asked again")

        s.consumeClaude(askUserQuestion("toolu_2", at: "2026-09-29T03:00:30Z"))
        expectEqual(s.awaitingAnswer, true)
        s.consumeClaude(claude("user", at: "2026-09-29T03:00:35Z", ["content": [["type": "text", "text": "[Request interrupted by user for tool use]"]]]))
        expectEqual(s.state, .interrupted)
        expectEqual(s.awaitingAnswer, false, "interrupting the question ends the wait")

        s.consumeClaude(claude("user", at: "2026-09-29T03:01:00Z", ["content": [["type": "text", "text": "again"]]]))
        s.consumeClaude(askUserQuestion("toolu_3", at: "2026-09-29T03:01:05Z"))
        expectEqual(s.awaitingAnswer, true)
        s.consumeClaude(claude("assistant", at: "2026-09-29T03:01:30Z", ["id": "m9", "stop_reason": "end_turn"]))
        expectEqual(s.state, .completed)
        expectEqual(s.awaitingAnswer, false, "a finished turn is not waiting")

        // A question raised by a subagent is not the user's to answer here.
        var side = SessionState(id: "side", agent: .claude)
        side.consumeClaude(claude("user", at: "2026-09-29T04:00:00Z", ["content": "go"]))
        side.consumeClaude(askUserQuestion("toolu_side", at: "2026-09-29T04:00:05Z", extra: ["isSidechain": true]))
        expectNil(side.question)
        // A history that starts mid-turn (tail of a long file) still notices the question.
        var tail = SessionState(id: "tail", agent: .claude)
        tail.consumeClaude(askUserQuestion("toolu_tail", at: "2026-09-29T05:00:05Z"))
        expectEqual(tail.state, .running)
        expectEqual(tail.awaitingAnswer, true)
    }

    func codexQuestions() {
        func call(_ name: String, id: String, at time: String) -> Data {
            json(["type": "response_item", "timestamp": time,
                  "payload": ["type": "function_call", "name": name, "call_id": id, "arguments": "{\"questions\":[]}"]])
        }
        var s = SessionState(id: "x")
        s.consume(json(["type": "event_msg", "timestamp": "2026-09-29T03:00:00Z", "payload": ["type": "task_started", "turn_id": "t1"]]))
        s.consume(call("exec", id: "call_exec", at: "2026-09-29T03:00:02Z"))
        expectNil(s.question)
        s.consume(call("request_user_input_async", id: "call_q1", at: "2026-09-29T03:00:05Z"))
        expectEqual(s.question?.id, "call_q1")
        expectEqual(s.question?.blocking, false)
        expectEqual(s.awaitingAnswer, false, "Codex keeps working after asking")
        expectEqual(s.state, .running)
        s.consume(call("request_user_input_async", id: "call_q1", at: "2026-09-29T03:00:05Z"))
        s.consume(call("request_user_input", id: "call_q2", at: "2026-09-29T03:00:09Z"))
        expectEqual(s.question?.id, "call_q2")
        s.consume(call("request_user_input_async", id: "call_old", at: "2026-09-29T02:00:00Z"))
        expectEqual(s.question?.id, "call_q2", "out-of-order lines are ignored")
    }

    func monitorReportsQuestions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("claude/-Users-example-web")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("s1.jsonl")
        func stamp(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset)) }
        func write(_ lines: [Data], append: Bool = true) throws {
            let data = lines.reduce(Data()) { $0 + $1 + Data([10]) }
            if append, fm.fileExists(atPath: file.path) {
                let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: data)
            } else { try data.write(to: file) }
        }
        // History: a question that was never answered before Sea Coffee started.
        try write([claude("user", at: stamp(-3600), ["content": "old"]), askUserQuestion("toolu_old", at: stamp(-3590))], append: false)
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(sources: [SessionSource(agent: .claude, path: root.appendingPathComponent("claude").path)]) { received = $0 }
        monitor.poll()
        expectEqual(received?.asked.count, 0, "questions from before launch never interrupt")

        try write([claude("user", at: stamp(1), ["content": "new"]), askUserQuestion("toolu_a", at: stamp(2))])
        monitor.poll()
        expectEqual(received?.asked.map(\.agent), [.claude])
        expectEqual(received?.asked.first?.question?.id, "toolu_a")
        expectEqual(received?.sessions.first?.awaitingAnswer, true)
        expectEqual(received?.finished.count, 0)
        monitor.poll()
        expectEqual(received?.asked.count, 0, "polling must not repeat the notice")
        expectEqual(received?.sessions.first?.awaitingAnswer, true)

        // Asked and answered between two scans: nothing left to tell the user.
        try write([toolResult("toolu_a", at: stamp(3)), askUserQuestion("toolu_b", at: stamp(4)), toolResult("toolu_b", at: stamp(5))])
        monitor.poll()
        expectEqual(received?.asked.count, 0)
        expectEqual(received?.sessions.first?.awaitingAnswer, false)

        try write([askUserQuestion("toolu_c", at: stamp(6))])
        monitor.poll()
        expectEqual(received?.asked.first?.question?.id, "toolu_c")
        try write([claude("assistant", at: stamp(7), ["id": "end", "stop_reason": "end_turn"])])
        monitor.poll()
        expectEqual(received?.finished.count, 1)
        expectEqual(received?.sessions.first?.awaitingAnswer, false)

        // Codex asks without stopping.
        let codexRoot = root.appendingPathComponent("codex")
        try fm.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let rollout = codexRoot.appendingPathComponent("rollout-q.jsonl")
        func codex(_ payload: [String: Any], type: String = "event_msg", at offset: TimeInterval) -> Data {
            json(["type": type, "timestamp": stamp(offset), "payload": payload]) + Data([10])
        }
        try codex(["type": "task_started", "turn_id": "t"], at: -30).write(to: rollout)
        var codexReceived: MonitorSnapshot?
        let codexMonitor = SessionMonitor(path: codexRoot.path) { codexReceived = $0 }
        codexMonitor.poll()
        let handle = try FileHandle(forWritingTo: rollout); defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: codex(["type": "function_call", "name": "request_user_input_async", "call_id": "q"], type: "response_item", at: 2))
        codexMonitor.poll()
        expectEqual(codexReceived?.asked.map(\.agent), [.codex])
        expectEqual(codexReceived?.sessions.first?.awaitingAnswer, false)
        expectEqual(codexReceived?.sessions.first?.state, .running)
        codexMonitor.poll()
        expectEqual(codexReceived?.asked.count, 0)
    }

    func piTurns() {
        func pi(_ time: String, _ message: [String: Any]) -> Data {
            json(["type": "message", "id": UUID().uuidString, "timestamp": time, "message": message])
        }
        var s = SessionState(id: "p", agent: .pi)
        s.consumePi(json(["type": "session", "version": 3, "timestamp": "2026-09-22T09:08:58.266Z", "cwd": "/Users/example/notes"]))
        expectEqual(s.project, "notes")
        expectEqual(s.state, .unknown)
        s.consumePi(pi("2026-09-22T09:09:00.000Z", ["role": "user", "content": [["type": "text"]]]))
        expectEqual(s.state, .running)
        s.consumePi(pi("2026-09-22T09:09:05.000Z", ["role": "assistant", "provider": "cline-pass-vmissla",
                                                    "model": "cline-pass/glm-5.3-flash", "stopReason": "toolUse"]))
        s.consumePi(pi("2026-09-22T09:09:09.000Z", ["role": "toolResult", "content": [["type": "text"]]]))
        expectEqual(s.state, .running)
        expectEqual(s.updatedAt, UsageDecoder.date("2026-09-22T09:09:09.000Z"))
        s.consumePi(pi("2026-09-22T09:09:20.000Z", ["role": "assistant", "model": "cline-pass/glm-5.3-flash", "stopReason": "stop"]))
        expectEqual(s.state, .completed)
        expectEqual(s.modelName, "glm-5.3-flash")
        expectEqual(s.channelName, "Cline Pass", "Pi routes Cline Pass models through a cline-pass/ prefix")
        s.consumePi(pi("2026-09-22T09:10:00.000Z", ["role": "user"]))
        s.consumePi(pi("2026-09-22T09:10:03.000Z", ["role": "assistant", "stopReason": "aborted"]))
        expectEqual(s.state, .interrupted)
        s.consumePi(pi("2026-09-22T09:11:00.000Z", ["role": "user"]))
        s.consumePi(pi("2026-09-22T09:11:03.000Z", ["role": "assistant", "model": "gpt-6-sol", "stopReason": "error"]))
        expectEqual(s.state, .failed)
        expectNil(s.channelName)
        var other = SessionState(id: "x", agent: .cline)
        other.model = "deepseek/deepseek-v4.1-flash"
        // Only subscriptions Sea Coffee tracks are named as a channel.
        expectNil(other.channelName)
    }

    func clineStatuses() {
        var s = SessionState(id: "l", agent: .cline)
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        s.consumeCline(json(["status": "idle", "cwd": "/Users/example/app", "model": "deepseek/deepseek-v4.1-flash"]), modified: t0)
        expectEqual(s.model, "deepseek/deepseek-v4.1-flash")
        expectEqual(s.modelName, "deepseek-v4.1-flash", "routing prefix is dropped for display")
        expectEqual(s.state, .unknown, "an idle session seen at launch has no known outcome")
        expectEqual(s.project, "app")
        s.consumeCline(json(["status": "running"]), modified: t0 + 5)
        expectEqual(s.state, .running)
        s.consumeCline(json(["status": "pending"]), modified: t0 + 8)
        expectEqual(s.state, .running)
        expectEqual(s.updatedAt, t0 + 8)
        s.consumeCline(json(["status": "idle"]), modified: t0 + 10)
        expectEqual(s.state, .completed, "running back to idle is a finished answer")
        s.consumeCline(json(["status": "running"]), modified: t0 + 20)
        s.consumeCline(json(["status": "cancelled"]), modified: t0 + 21)
        expectEqual(s.state, .interrupted)
        s.consumeCline(json(["status": "error"]), modified: t0 + 30)
        expectEqual(s.state, .failed)
        s.consumeCline(json(["nostatus": true]), modified: t0 + 40)
        expectEqual(s.state, .failed)
    }

    func monitorsAllAgents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let now = ISO8601DateFormatter().string(from: Date().addingTimeInterval(1))
        let claudeRoot = root.appendingPathComponent("claude")
        let clineRoot = root.appendingPathComponent("cline")
        let project = claudeRoot.appendingPathComponent("-Users-example-web")
        try fm.createDirectory(at: project.appendingPathComponent("s1/subagents"), withIntermediateDirectories: true)
        try (claude("user", at: now, ["content": "hi"]) + Data([10])).write(to: project.appendingPathComponent("s1.jsonl"))
        // A subagent transcript must not count as a separate conversation.
        try (claude("user", at: now, ["content": "sub"]) + Data([10])).write(to: project.appendingPathComponent("s1/subagents/a.jsonl"))
        let clineSession = clineRoot.appendingPathComponent("session_1")
        try fm.createDirectory(at: clineSession, withIntermediateDirectories: true)
        try json(["status": "running", "cwd": "/Users/example/cli"]).write(to: clineSession.appendingPathComponent("session_1.json"))
        try Data("[]".utf8).write(to: clineSession.appendingPathComponent("session_1.messages.json"))

        var received: MonitorSnapshot?
        let monitor = SessionMonitor(sources: [SessionSource(agent: .claude, path: claudeRoot.path),
                                               SessionSource(agent: .cline, path: clineRoot.path),
                                               SessionSource(agent: .codex, path: root.appendingPathComponent("missing").path)]) { received = $0 }
        monitor.poll()
        let sessions = received?.sessions ?? []
        expectEqual(sessions.count, 2)
        expectEqual(Set(sessions.map(\.agent)), [.claude, .cline])
        expectEqual(Set(sessions.map(\.state)), [.running])
        // Claude takes the project from each line's cwd.
        expectEqual(Set(sessions.map(\.project)), ["seacoffee", "cli"])

        try json(["status": "idle", "cwd": "/Users/example/cli"]).write(to: clineSession.appendingPathComponent("session_1.json"))
        let later = Date().addingTimeInterval(5)
        try fm.setAttributes([.modificationDate: later], ofItemAtPath: clineSession.appendingPathComponent("session_1.json").path)
        monitor.poll()
        expectEqual(received?.finished.map(\.agent), [.cline])
        expectEqual(received?.finished.first?.state, .completed)
    }

    func backgroundSubagents() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("-Users-example-seacoffee")
        try fm.createDirectory(at: project.appendingPathComponent("s1/subagents"), withIntermediateDirectories: true)
        let main = project.appendingPathComponent("s1.jsonl"), sub = project.appendingPathComponent("s1/subagents/agent-a1.jsonl")
        func stamp(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset)) }
        func append(_ url: URL, _ data: Data) throws {
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data + Data([10]))
        }
        try append(main, claude("user", at: stamp(1), ["content": "research this"]))
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(sources: [SessionSource(agent: .claude, path: root.path)]) { received = $0 }
        monitor.poll()
        expectEqual(received?.sessions.map(\.state), [.running])

        // The main turn ends while a background subagent is still calling tools.
        try append(sub, claude("user", at: stamp(2), ["content": "look up X"], extra: ["isSidechain": true]))
        try append(sub, claude("assistant", at: stamp(3), ["id": "m-sub", "stop_reason": "tool_use", "model": "claude-sonnet-5-5"], extra: ["isSidechain": true]))
        try append(main, claude("assistant", at: stamp(4), ["id": "m-main", "stop_reason": "end_turn", "model": "claude-opus-5-5"]))
        monitor.poll()
        expectEqual(received?.sessions.count, 1, "the subagent is not a separate conversation")
        expectEqual(received?.sessions.first?.state, .running)
        expectEqual(received?.finished.count, 0, "completion waits for the subagent")

        // The subagent finishes by handing back its report (no end_turn), then gets the tool result.
        try append(sub, claude("assistant", at: stamp(5), ["id": "m-sub2", "content": [["type": "tool_use", "id": "t1", "name": "SubagentHandback"]]],
                               extra: ["isSidechain": true]))
        try append(sub, claude("user", at: stamp(6), ["content": [["type": "tool_result", "tool_use_id": "t1"]]], extra: ["isSidechain": true]))
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .completed)
        expectEqual(received?.finished.map(\.agent), [.claude])
        monitor.poll()
        expectEqual(received?.finished.count, 0)

        // A subagent that went silent long ago does not keep a finished conversation running.
        try append(project.appendingPathComponent("s1/subagents/agent-b2.jsonl"),
                   claude("user", at: stamp(-2000), ["content": "stale"], extra: ["isSidechain": true]))
        let other = SessionMonitor(sources: [SessionSource(agent: .claude, path: root.path)]) { received = $0 }
        other.poll()
        expectEqual(received?.sessions.first?.state, .completed)
    }
}
