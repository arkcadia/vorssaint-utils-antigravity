// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

enum AntigravityAgentTests {
    static func run(_ suite: TestSuite) {
        parsing(suite)
        discoveryAndAdoption(suite)
        archiveRoundTrip(suite)
    }

    private static func line(_ json: String) -> Data { Data(json.utf8) }

    private static func parsing(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_798_493_400)
        var state = AgentLogState()
        state.session = "conv-1"
        state.project = "vorssaint"
        let reader = AgentProvider.antigravity.reader

        let prompt = line(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-28T21:28:31Z","content":"ignored"}"#)
        let promptEntries = reader.parse(prompt, state: &state, now: now)
        suite.expect(state.turnOpen && promptEntries.first == .turnBegan(AgentLogParser.timestamp("2026-12-28T21:28:31Z")!),
                     "Antigravity USER_INPUT opens a live turn")

        let toolTurn = line(#"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-28T21:28:38Z","model":"gemini-4-neon-medium","input_tokens":2412,"cache_read_tokens":36198,"output_tokens":344,"tool_calls":[{"name":"read_file"}]}"#)
        let toolEntries = reader.parse(toolTurn, state: &state, now: now)
        suite.expect(state.turnOpen && state.model == "gemini-4-neon-medium",
                     "Antigravity PLANNER_RESPONSE with tool_calls keeps the turn open and adopts the model")
        if case .usage(let key, let record, _) = toolEntries.first {
            suite.expect(key == "antigravity:conv-1:2" && record.provider == .antigravity
                         && record.tokens.input == 2412 && record.tokens.cacheRead == 36198 && record.tokens.output == 344
                         && record.project == "vorssaint" && record.session == "conv-1",
                         "Antigravity PLANNER_RESPONSE records exact tokens and deterministic step key")
        } else {
            suite.expect(false, "Antigravity PLANNER_RESPONSE emits a usage entry")
        }

        let sysMsg = line(#"{"step_index":3,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-28T21:28:40Z","content":"ignored"}"#)
        suite.expect(reader.parse(sysMsg, state: &state, now: now)
                     == [.turnActive(AgentLogParser.timestamp("2026-12-28T21:28:40Z")!)],
                     "Antigravity SYSTEM_MESSAGE keeps an open turn active")

        let finalReply = line(#"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-28T21:28:45Z","model":"gemini-4-neon-medium","input_tokens":4025,"cache_read_tokens":38611,"output_tokens":310}"#)
        let finalEntries = reader.parse(finalReply, state: &state, now: now)
        suite.expect(!state.turnOpen
                     && finalEntries.last == .turnEnded(AgentLogParser.timestamp("2026-12-28T21:28:45Z")!,
                                                        completed: true, duration: nil),
                     "Antigravity final PLANNER_RESPONSE without tool_calls closes the turn as completed")

        // ERROR_MESSAGE closes an open turn unfinished.
        _ = reader.parse(prompt, state: &state, now: now)
        let err = line(#"{"step_index":6,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"ERROR","created_at":"2026-12-28T21:28:50Z"}"#)
        let errEntries = reader.parse(err, state: &state, now: now)
        suite.expect(!state.turnOpen
                     && errEntries == [.turnEnded(AgentLogParser.timestamp("2026-12-28T21:28:50Z")!,
                                                  completed: false, duration: nil)],
                     "Antigravity ERROR_MESSAGE ends an open turn unfinished")

        suite.expect(reader.parse(line(#"{"type":"UNKNOWN"}"#), state: &state, now: now).isEmpty,
                     "unknown Antigravity entry types parse to nothing")
    }

    private static func discoveryAndAdoption(_ suite: TestSuite) {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("vorssaint-antigravity-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }

        let appData = tempHome.appending(path: ".gemini/antigravity", directoryHint: .isDirectory)
        let brain = appData.appending(path: "brain", directoryHint: .isDirectory)
        let mainLogs = brain.appending(path: "conv-main/.system_generated/logs", directoryHint: .isDirectory)
        let subLogs = brain.appending(path: "conv-sub/.system_generated/logs", directoryHint: .isDirectory)
        let scratch = brain.appending(path: "conv-main/scratch", directoryHint: .isDirectory)
        try? fm.createDirectory(at: mainLogs, withIntermediateDirectories: true)
        try? fm.createDirectory(at: subLogs, withIntermediateDirectories: true)
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        let mainFile = mainLogs.appending(path: "transcript.jsonl")
        let fullFile = mainLogs.appending(path: "transcript_full.jsonl")
        let subFile = subLogs.appending(path: "transcript.jsonl")
        let scratchFile = scratch.appending(path: "ignored.jsonl")
        let sampleLine = "{\"step_index\":1,\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"2026-12-28T21:28:31Z\",\"model\":\"gemini-4-neon-medium\",\"input_tokens\":100,\"cache_read_tokens\":50,\"output_tokens\":25}\n"
        try? Data(sampleLine.utf8).write(to: mainFile)
        try? Data(sampleLine.utf8).write(to: fullFile)
        try? Data(sampleLine.utf8).write(to: subFile)
        try? Data(sampleLine.utf8).write(to: scratchFile)

        // Create sibling conversation_summaries.db
        let dbPath = appData.appending(path: "conversation_summaries.db").path
        var db: OpaquePointer?
        if sqlite3_open(dbPath, &db) == SQLITE_OK {
            sqlite3_exec(db, "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT NOT NULL, parent_conversation_id TEXT NOT NULL DEFAULT '');", nil, nil, nil)
            sqlite3_exec(db, "INSERT INTO conversation_summaries VALUES ('conv-main', '[\"file:///Users/me/code/my-app\"]', '');", nil, nil, nil)
            sqlite3_exec(db, "INSERT INTO conversation_summaries VALUES ('conv-sub', '[\"file:///Users/me/code/my-app\"]', 'conv-main');", nil, nil, nil)
            sqlite3_close(db)
        }

        let roots = AgentLogRoot.all(home: tempHome, providers: [.antigravity])
        let discovered = AgentLogReader.discover(roots, since: .distantPast)
        let paths = Set(discovered.map(\.path))
        let canonicalMain = AgentLogRoot.canonical(mainLogs).appending(path: "transcript.jsonl").path
        let canonicalSub = AgentLogRoot.canonical(subLogs).appending(path: "transcript.jsonl").path
        suite.expect(discovered.count == 2 && paths == [canonicalMain, canonicalSub],
                     "Antigravity discovery admits only transcript.jsonl and ignores transcript_full.jsonl and scratch files")

        let mainCursor = AgentLogCursor(path: canonicalMain, provider: .antigravity)
        suite.expect(mainCursor.state.session == "conv-main" && mainCursor.state.project == "my-app"
                     && mainCursor.tracksTurns,
                     "Antigravity top-level cursor adopts session ID, workspace project, and tracks turns")

        let subCursor = AgentLogCursor(path: canonicalSub, provider: .antigravity)
        suite.expect(subCursor.state.session == "conv-sub" && subCursor.state.parentSession == "conv-main"
                     && !subCursor.tracksTurns,
                     "Antigravity subagent cursor adopts parent session and does not open independent turns")
    }

    private static func archiveRoundTrip(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_798_493_400)
        let store = AgentUsageStore()
        let record = AgentUsageRecord(
            provider: .antigravity, date: now, model: "gemini-4-neon-medium",
            project: "my-app", session: "conv-1",
            tokens: AgentTokens(input: 1000, cacheWrite: 0, cacheRead: 2000, output: 300, reasoning: 0),
            cost: nil, savings: 0
        )
        _ = store.apply([.usage(key: "antigravity:conv-1:1", record: record, billable: AgentBillable(tokens: record.tokens))],
                        file: "/tmp/transcript.jsonl", provider: .antigravity, tracksTurns: true, modified: now, now: now)
        let contents = AgentUsageArchive.Contents(providers: [.antigravity], store: store.saved, cursors: [])
        let encoded = AgentUsageArchive.encode(contents, build: "test")
        let decoded = AgentUsageArchive.decode(encoded, build: "test")
        suite.expect(decoded == contents, "AgentUsageArchive round-trips Antigravity records cleanly")
    }
}
