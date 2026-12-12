import Foundation
import IslandCore

final class SessionMonitorTests {
    func testIncrementalWritesCompletionDeduplicationAndNoHistoricalNotification() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout-fixture.jsonl")
        let old = line("task_complete", at: Date().addingTimeInterval(-60))
        try old.write(to: file)
        var received: [MonitorSnapshot] = []
        let monitor = SessionMonitor(path: root.path) { received.append($0) }
        monitor.poll()
        expectEqual(received.last?.sessions.first?.state, .completed)
        expectEqual(received.last?.finished.count, 0, "Historical completions should never interrupt the user")

        let start = line("task_started", at: Date().addingTimeInterval(1))
        try append(start, to: file)
        monitor.poll()
        expectEqual(received.last?.sessions.first?.state, .running)

        let complete = line("task_complete", at: Date().addingTimeInterval(2))
        try append(complete.prefix(complete.count / 2), to: file)
        monitor.poll()
        expectEqual(received.last?.sessions.first?.state, .running, "A partial line cannot end a task")
        try append(complete.suffix(complete.count - complete.count / 2), to: file)
        monitor.poll()
        expectEqual(received.last?.finished.count, 1)
        expectEqual(received.last?.finished.first?.state, .completed)

        monitor.poll()
        expectEqual(received.last?.finished.count, 0, "Polling must not repeat notifications")
        try append(complete, to: file)
        monitor.poll()
        expectEqual(received.last?.finished.count, 0, "Duplicate event must not repeat notifications")
    }

    func testTruncatedFileAndStaleRunningState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("fixture.jsonl")
        try line("task_started", at: Date().addingTimeInterval(-3600)).write(to: file)
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(path: root.path) { received = $0 }
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .unknown)
        expectEqual(received?.finished.count, 0)
        try Data().write(to: file)
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .unknown)
        try append(line("task_started", at: Date().addingTimeInterval(1)), to: file)
        monitor.poll()
        expectEqual(received?.sessions.first?.state, .running)
    }

    func testResumedOldConversationSurvivesOtherConversationCompletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let oldFolder = root.appendingPathComponent("2020/01/01")
        try FileManager.default.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldConversation = oldFolder.appendingPathComponent("resumed.jsonl")
        let otherConversation = root.appendingPathComponent("other.jsonl")
        try line("task_started", at: Date()).write(to: oldConversation)
        try line("task_started", at: Date()).write(to: otherConversation)
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(path: root.path) { received = $0 }
        monitor.poll()
        expectEqual(received?.sessions.filter { $0.state == .running }.count, 2)
        expectEqual(received?.finished.count, 0)

        try append(line("task_complete", at: Date().addingTimeInterval(1)), to: otherConversation)
        monitor.poll()
        expectEqual(received?.finished.count, 1)
        expectEqual(received?.sessions.filter { $0.state == .running }.map(\.id), ["resumed.jsonl"])
        monitor.poll()
        expectEqual(received?.finished.count, 0)
        expectEqual(received?.sessions.filter { $0.state == .running }.count, 1)

        // Restart must rediscover the old conversation without an in-memory cursor.
        let restarted = SessionMonitor(path: root.path) { received = $0 }
        restarted.poll()
        expectEqual(received?.sessions.filter { $0.state == .running }.count, 1)
        expectEqual(received?.finished.count, 0)
        try append(line("task_complete", at: Date().addingTimeInterval(2)), to: oldConversation)
        restarted.poll()
        expectEqual(received?.sessions.filter { $0.state == .running }.count, 0)
        expectEqual(received?.finished.map(\.id), ["resumed.jsonl"])
    }

    func testAuxiliaryCodexCallsStayOffTheIsland() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Claudian asks Codex for a title; the call can start and never write its end.
        let aux = root.appendingPathComponent("aux.jsonl")
        try (Data(#"{"type":"session_meta","payload":{"cwd":"/Users/example/Vault","originator":"claudian-aux"}}"#.utf8 + [10])
             + line("task_started", at: Date())).write(to: aux)
        let user = root.appendingPathComponent("user.jsonl")
        try (Data(#"{"type":"session_meta","payload":{"cwd":"/Users/example/seacoffee","originator":"Codex Desktop"}}"#.utf8 + [10])
             + line("task_started", at: Date())).write(to: user)
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(path: root.path) { received = $0 }
        monitor.poll()
        expectEqual(received?.sessions.map(\.id), ["user.jsonl"], "An auxiliary call is not a running conversation")
        try append(line("task_complete", at: Date().addingTimeInterval(1)), to: aux)
        monitor.poll()
        expectEqual(received?.finished.count, 0, "Finishing an auxiliary call announces nothing")
    }

    func testCodexHelperThreadsStayOffTheIsland() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func meta(_ source: String) -> Data {
            Data(#"{"type":"session_meta","payload":{"cwd":"/Users/example/scratch","originator":"codex_cli_rs","source":\#(source)}}"#.utf8 + [10])
        }
        let start = Date()
        // Kettu's Codex under auto-review: the parent turn runs while a guardian thread reviews each command.
        let parent = root.appendingPathComponent("parent.jsonl")
        try (meta(#""vscode""#) + line("task_started", at: start)).write(to: parent)
        let guardian = root.appendingPathComponent("guardian.jsonl")
        try (meta(#"{"subagent":{"other":"guardian"}}"#) + line("task_started", at: start.addingTimeInterval(1))).write(to: guardian)
        let review = root.appendingPathComponent("review.jsonl")
        try (meta(#"{"subagent":"review"}"#) + line("task_started", at: start.addingTimeInterval(1))).write(to: review)
        // A guardian thread that has reviewed for hours: its first line is far behind the last 4 MB.
        let long = root.appendingPathComponent("long.jsonl")
        let filler = Data(String(repeating: #"{"type":"response_item","payload":{"type":"message"}}"# + "\n", count: 90_000).utf8)
        try (meta(#"{"subagent":{"other":"guardian"}}"#) + filler + line("task_started", at: start.addingTimeInterval(1))).write(to: long)
        let spawned = root.appendingPathComponent("spawned.jsonl")
        try (meta(#"{"subagent":{"thread_spawn":{"parent_thread_id":"p","depth":1}}}"#)
             + line("task_started", at: start.addingTimeInterval(1))).write(to: spawned)
        var received: MonitorSnapshot?
        let monitor = SessionMonitor(path: root.path) { received = $0 }
        monitor.poll()
        expectEqual(Set(received?.sessions.map(\.id) ?? []), ["parent.jsonl", "spawned.jsonl"], "A helper thread is not a task of its own")
        for step in 2...3 {
            try append(line("task_complete", at: start.addingTimeInterval(Double(step) * 10)), to: guardian)
            try append(line("task_complete", at: start.addingTimeInterval(Double(step) * 10)), to: review)
            monitor.poll()
            expectEqual(received?.finished.count, 0, "A finished review is not a finished task")
            try append(line("task_started", at: start.addingTimeInterval(Double(step) * 10 + 5)), to: guardian)
            monitor.poll()
        }
        expectEqual(received?.sessions.first { $0.id == "parent.jsonl" }?.state, .running)
        try append(line("task_complete", at: start.addingTimeInterval(40)), to: spawned)
        monitor.poll()
        expectEqual(received?.finished.map(\.id), ["spawned.jsonl"], "A spawned agent's work is still announced")
    }

    private func line(_ kind: String, at date: Date) -> Data {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return Data("{\"type\":\"event_msg\",\"timestamp\":\"\(formatter.string(from: date))\",\"payload\":{\"type\":\"\(kind)\"}}\n".utf8)
    }
    private func append(_ data: Data, to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd(); try file.write(contentsOf: data)
    }
}
