// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Scenario checks for Antigravity transcripts beyond the reader's unit tests:
/// replays, half-written lines, concurrent conversations, multi-turn timing,
/// Gemini 4 model labels and unusual workspace names.
enum AntigravityScenarioTests {
    private static func line(_ json: String) -> Data { Data(json.utf8) }
    private static let clock = Date(timeIntervalSince1970: 1_790_500_000)

    private static func feed(_ lines: [Data], _ state: inout AgentLogState, into store: AgentUsageStore,
                             file: String) -> [AgentUsageEvent] {
        var events: [AgentUsageEvent] = []
        for data in lines {
            events += store.apply(AgentLogParser.parseAntigravity(data, state: &state, now: clock),
                                  file: file, provider: .antigravity, tracksTurns: true, modified: clock, now: clock)
        }
        return events
    }

    private static func durations(_ events: [AgentUsageEvent]) -> [TimeInterval] {
        events.compactMap { if case let .finished(_, duration, _, _, _) = $0 { return duration } else { return nil } }
    }

    static func run(_ suite: TestSuite) {
        let prompt = line(#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-05T10:00:00.000Z","content":"<USER_REQUEST>\nfix\n</USER_REQUEST>\n<USER_INFORMATION>\n[URI] -> [CorpusName]:\n/Users/me/app -> me/app\n</USER_INFORMATION>\nConversation ID: conv-s1"}"#)
        let work = line(#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-hydrogen-medium","created_at":"2026-12-05T10:00:02.000Z","input_tokens":1000,"cache_read_tokens":4000,"output_tokens":200,"thinking_tokens":50,"tool_calls":[{"tool_name":"run_command","args":{"Cwd":"/tmp"}}]}"#)
        let done = line(#"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-hydrogen-medium","created_at":"2026-12-05T10:00:05.000Z","input_tokens":500,"output_tokens":100,"content":"Done."}"#)
        let file = "brain/conv-s1/.system_generated/logs/transcript.jsonl"

        // 1. Gemini 4 replies: tokens counted, no fabricated price, clean label.
        do {
            var state = AgentLogState()
            let store = AgentUsageStore()
            store.reportsTransitions = true
            let events = feed([prompt, work, done], &state, into: store, file: file)
            let total = store.records.reduce(0) { $0 + $1.tokens.total }
            suite.expect(store.records.count == 2 && total == 5_850,
                         "scenario: Gemini 4 replies record measured tokens (\(store.records.count) records, \(total) tokens)")
            suite.expect(store.records.allSatisfy { $0.cost == nil },
                         "scenario: Gemini 4 replies stay unpriced rather than $0.00")
            suite.expect(durations(events) == [5.0] && store.live.isEmpty,
                         "scenario: a Gemini 4 turn finishes once after 5 s (\(durations(events)))")
            suite.expect(store.records.allSatisfy { $0.project == "app" && $0.session == "conv-s1" },
                         "scenario: records carry the named workspace and conversation")
            suite.expect(AgentPricing.displayName("gemini-4-hydrogen-medium") == "Gemini 4 Hydrogen"
                            && AgentPricing.displayName("gemini-4-carbon-high") == "Gemini 4 Carbon"
                            && AgentPricing.displayName("gemini-4-neon-low") == "Gemini 4 Neon",
                         "scenario: Gemini 4 effort suffixes drop from the label")
            let xhigh = AgentPricing.displayName("gemini-4-neon-xhigh")
            suite.expect(xhigh == "Gemini 4 Neon",
                         "scenario: the xhigh effort suffix drops from the label too (got \(xhigh))")
        }

        // 2. Replaying the whole transcript, as after a restart that lost the cursor,
        // must not double-count usage or announce the turn again.
        do {
            var state = AgentLogState()
            let store = AgentUsageStore()
            store.reportsTransitions = true
            _ = feed([prompt, work, done], &state, into: store, file: file)
            var fresh = AgentLogState()
            let replay = feed([prompt, work, done], &fresh, into: store, file: file)
            suite.expect(store.records.count == 2,
                         "scenario: replaying a transcript keeps 2 usage records (got \(store.records.count))")
            suite.expect(durations(replay).count <= 1 && store.live.isEmpty,
                         "scenario: replay leaves no live turn (\(replay))")
        }

        // 3. A line still being written is ignored, and the finished line then counts.
        do {
            var state = AgentLogState()
            let store = AgentUsageStore()
            store.reportsTransitions = true
            _ = feed([prompt], &state, into: store, file: file)
            let doneText = String(decoding: done, as: UTF8.self)
            var partials: [AgentLogEntry] = []
            for cut in [20, 60, doneText.count / 2, doneText.count - 1] {
                partials += AgentLogParser.parseAntigravity(Data(doneText.prefix(cut).utf8), state: &state, now: clock)
            }
            let usage = partials.filter { if case .usage = $0 { return true } else { return false } }
            let closes = partials.filter { if case .turnEnded = $0 { return true } else { return false } }
            suite.expect(usage.isEmpty && closes.isEmpty && state.turnOpen,
                         "scenario: half-written lines record nothing and keep the turn open")
            let events = feed([done], &state, into: store, file: file)
            suite.expect(durations(events) == [5.0] && store.records.count == 1,
                         "scenario: the completed line then finishes the turn once")
            for garbage in ["", "{", "null", "[]", #"{"type":"PLANNER_RESPONSE""#, #"{"type":"USER_INPUT","content":["a"]}"#] {
                var s = AgentLogState()
                _ = AgentLogParser.parseAntigravity(Data(garbage.utf8), state: &s, now: clock)
            }
            suite.expect(true, "scenario: malformed lines do not crash the reader")
        }

        // 4. A prompt whose content is not a string still opens a turn.
        do {
            var state = AgentLogState()
            let entries = AgentLogParser.parseAntigravity(
                line(#"{"step_index":1,"type":"USER_INPUT","created_at":"2026-12-05T10:00:00.000Z","content":[{"text":"hi"}]}"#),
                state: &state, now: clock)
            suite.expect(state.turnOpen && entries.contains { if case .turnBegan = $0 { return true } else { return false } },
                         "scenario: a prompt with non-text content still opens a turn")
        }

        // 5. Two conversations live at once, in IDE and CLI roots.
        do {
            let store = AgentUsageStore()
            store.reportsTransitions = true
            var a = AgentLogState(), b = AgentLogState()
            let fileA = "antigravity-ide/brain/conv-a/.system_generated/logs/transcript.jsonl"
            let fileB = "antigravity-cli/brain/conv-b/.system_generated/logs/transcript.jsonl"
            _ = feed([prompt, work], &a, into: store, file: fileA)
            _ = feed([prompt, work], &b, into: store, file: fileB)
            suite.expect(store.live.count == 2, "scenario: two conversations show two live turns (got \(store.live.count))")
            let endA = feed([done], &a, into: store, file: fileA)
            suite.expect(durations(endA) == [5.0] && store.live.count == 1,
                         "scenario: finishing one conversation leaves the other live")
        }

        // 6. Several turns in one conversation finish separately with their own durations.
        do {
            var state = AgentLogState()
            let store = AgentUsageStore()
            store.reportsTransitions = true
            let second = line(#"{"step_index":4,"type":"USER_INPUT","created_at":"2026-12-05T10:01:00.000Z","content":"and the tests"}"#)
            let retry = line(#"{"step_index":5,"type":"ERROR_MESSAGE","source":"SYSTEM","status":"DONE","created_at":"2026-12-05T10:01:01.000Z","error":"API error (attempt 1): UNAVAILABLE (code 503)"}"#)
            let secondDone = line(#"{"step_index":6,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-05T10:01:03.000Z","input_tokens":10,"output_tokens":5}"#)
            let events = feed([prompt, work, done, second, retry, secondDone], &state, into: store, file: file)
            suite.expect(durations(events) == [5.0, 3.0] && store.live.isEmpty,
                         "scenario: two turns, one with a retried API error, finish at 5 s and 3 s (\(durations(events)))")
        }

        // 7. Replies without step_index must not overwrite each other.
        do {
            var state = AgentLogState()
            let store = AgentUsageStore()
            let r1 = line(#"{"type":"PLANNER_RESPONSE","status":"RUNNING","created_at":"2026-12-05T10:00:01.000Z","input_tokens":100,"output_tokens":10,"tool_calls":[{"tool_name":"x","args":{}}]}"#)
            let r2 = line(#"{"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-05T10:00:02.000Z","input_tokens":200,"output_tokens":20}"#)
            _ = feed([prompt, r1, r2], &state, into: store, file: file)
            let total = store.records.reduce(0) { $0 + $1.tokens.total }
            suite.expect(total == 330,
                         "scenario: replies without step_index keep both token counts (got \(store.records.count) records, \(total) tokens)")
        }

        // 8. Workspace names with spaces and non-ASCII characters.
        do {
            var state = AgentLogState()
            let cjk = line(#"{"step_index":1,"type":"USER_INPUT","created_at":"2026-12-05T10:00:00.000Z","content":"<USER_INFORMATION>\n[URI] -> [CorpusName]:\n/Users/me/项目/My App -> me/My App\n</USER_INFORMATION>"}"#)
            _ = AgentLogParser.parseAntigravity(cjk, state: &state, now: clock)
            suite.expect(state.project == "My App", "scenario: a workspace path with spaces and CJK names the project (got \(state.project))")
        }

        // 9. A missing timestamp falls back to the read time instead of dropping the step.
        do {
            var state = AgentLogState()
            let entries = AgentLogParser.parseAntigravity(
                line(#"{"step_index":9,"type":"PLANNER_RESPONSE","status":"DONE","input_tokens":1,"output_tokens":1}"#),
                state: &state, now: clock)
            let dated = entries.contains { if case let .usage(_, record, _) = $0 { return record.date == clock } else { return false } }
            suite.expect(dated, "scenario: a step without created_at is dated at read time")
        }
    }
}
