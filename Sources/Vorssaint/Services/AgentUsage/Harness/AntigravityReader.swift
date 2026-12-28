// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Reads Antigravity's append-only conversation transcripts under
/// `~/.gemini/antigravity/brain/<conversation_id>/.system_generated/logs/transcript.jsonl`.
/// Only step metadata, model names, timestamps, token counts and turn
/// boundaries are decoded; prompts, replies, thinking and tool payloads are
/// ignored.
struct AntigravityReader: AgentHarnessReader {
    var provider: AgentProvider { .antigravity }

    /// Derives the conversation ID from the transcript path and looks up its
    /// workspace project and optional parent conversation in the sibling
    /// `conversation_summaries.db`.
    static func adopt(path: String, into state: inout AgentLogState) {
        let file = URL(fileURLWithPath: path, isDirectory: false)
        let logs = file.deletingLastPathComponent()
        let sysgen = logs.deletingLastPathComponent()
        let conversation = sysgen.deletingLastPathComponent()
        let brain = conversation.deletingLastPathComponent()
        let session = conversation.lastPathComponent
        guard logs.lastPathComponent == "logs", sysgen.lastPathComponent == ".system_generated",
              !session.isEmpty, !session.hasPrefix(".") else { return }
        state.session = AgentLogParser.native(session)
        let dbURL = brain.deletingLastPathComponent().appending(path: "conversation_summaries.db", directoryHint: .notDirectory)
        guard let summary = readSummary(for: session, in: dbURL.path) else { return }
        if !summary.project.isEmpty { state.project = summary.project }
        if !summary.parent.isEmpty { state.parentSession = AgentLogParser.native(summary.parent) }
    }

    func parse(_ line: Data, state: inout AgentLogState, now: Date) -> [AgentLogEntry] {
        guard let obj = AgentLogObject(line), let type = obj.string("type") else { return [] }
        let date = AgentLogParser.timestamp(obj.value("created_at")) ?? now
        switch type {
        case "USER_INPUT":
            let entry: AgentLogEntry = state.turnOpen ? .turnActive(date) : .turnBegan(date)
            state.turnOpen = true
            if !state.model.isEmpty || !state.project.isEmpty {
                return [entry, .turnContext(model: state.model, project: state.project)]
            }
            return [entry]
        case "PLANNER_RESPONSE":
            let model = obj.string("model").flatMap { $0.isEmpty ? nil : AgentLogParser.native($0) } ?? state.model
            if !model.isEmpty { state.model = model }
            var entries: [AgentLogEntry] = []
            let tokens = AgentTokens(
                input: AgentLogParser.int(obj.value("input_tokens")),
                cacheWrite: 0,
                cacheRead: AgentLogParser.int(obj.value("cache_read_tokens")),
                output: AgentLogParser.int(obj.value("output_tokens")),
                reasoning: 0
            )
            if tokens.total > 0 {
                let stepID = obj.value("step_index").map { String(AgentLogParser.int($0)) }
                    ?? String(date.timeIntervalSince1970)
                let key = "antigravity:\(state.session):\(stepID)"
                let billable = AgentBillable(tokens: tokens)
                let priced = AgentPricing.cost(billable, model: model)
                let record = AgentUsageRecord(
                    provider: .antigravity, date: date, model: model, project: state.project,
                    session: state.session, tokens: tokens, cost: priced.cost, savings: priced.savings
                )
                entries.append(.usage(key: key, record: record, billable: billable))
            }
            let status = obj.string("status") ?? ""
            let hasTools = obj.hasItems("tool_calls")
            if status == "RUNNING" || hasTools {
                if !state.turnOpen {
                    state.turnOpen = true
                    entries.append(.turnBegan(date))
                }
                entries.append(.turnContext(model: state.model, project: state.project))
                entries.append(.turnActive(date))
            } else if status == "DONE" {
                if state.turnOpen {
                    state.turnOpen = false
                    entries.append(.turnContext(model: state.model, project: state.project))
                    entries.append(.turnEnded(date, completed: true, duration: nil))
                }
            } else if status == "ERROR" {
                if state.turnOpen {
                    state.turnOpen = false
                    entries.append(.turnEnded(date, completed: false, duration: nil))
                }
            } else if state.turnOpen {
                entries.append(.turnActive(date))
            }
            return entries
        case "ERROR_MESSAGE":
            guard state.turnOpen else { return [] }
            state.turnOpen = false
            return [.turnEnded(date, completed: false, duration: nil)]
        case "SYSTEM_MESSAGE", "CHECKPOINT", "GENERIC":
            return state.turnOpen ? [.turnActive(date)] : []
        default:
            return []
        }
    }

    private static func readSummary(for conversationID: String, in dbPath: String) -> (project: String, parent: String)? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_busy_timeout(db, 200)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT workspace_uris, parent_conversation_id FROM conversation_summaries WHERE conversation_id = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, conversationID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let urisRaw = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let parent = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        return (project: projectName(fromWorkspaceURIs: urisRaw), parent: parent)
    }

    static func projectName(fromWorkspaceURIs raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let uris = (try? JSONSerialization.jsonObject(with: data)) as? [String],
              let first = uris.first(where: { !$0.isEmpty }) else { return "" }
        if let url = URL(string: first), url.isFileURL {
            return AgentLogParser.projectName(url.path)
        }
        return AgentLogParser.projectName(first)
    }
}
