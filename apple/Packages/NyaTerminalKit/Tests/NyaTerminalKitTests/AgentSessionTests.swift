import Foundation
@testable import NyaAgentUI
@testable import NyaCore
import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif

final class AgentSessionTests: XCTestCase {
    private let prefKeys = [
        "nyaterminal.v2.pref.defaultSessionLaunchMode",
        "nyaterminal.v2.pref.defaultAgentProvider",
    ]
    private var savedDefaults: [String: Any?] = [:]

    override func setUp() {
        super.setUp()
        savedDefaults = [:]
        for key in prefKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    // MARK: - Rust Wire JSON Fixtures

    private static let sampleSnapshotJSON = """
    {
      "info": {
        "session_id": "01JAGENT000000000000000001",
        "node_id": "ntn_host_1",
        "provider": "agy",
        "title": "Refactor agent transport",
        "cwd": "/Users/lyn/Code/nyaterminal",
        "external_session_id": "ext-session-42",
        "agent": {
          "status": "waiting",
          "agent_name": "Antigravity",
          "summary": "Waiting for approval",
          "updated_at": 1700000010,
          "unread": true,
          "blocked_kind": "permission",
          "progress": 65
        },
        "capabilities": {
          "supports_thinking": true,
          "supports_subagents": true,
          "supports_steer": true,
          "supports_rewind": false,
          "supports_context_breakdown": true,
          "supports_quota": true,
          "supports_images": true,
          "supports_slash_commands": true,
          "supports_session_resume": true
        },
        "current_model": "gemini-4-neon",
        "current_mode": "default",
        "active_subagents": 1,
        "pending_interactions": 1,
        "context_used": 12000,
        "context_window": 1048576,
        "labels": {
          "nyaterminal.pinned": "true"
        },
        "created_at": 1700000000,
        "last_activity_at": 1700000010,
        "epoch": 3
      },
      "seq": 5,
      "items": [
        {
          "message": {
            "item_id": "m1",
            "node_id": "root",
            "role": "assistant",
            "kind": "thinking",
            "text": "Inspecting workspace files",
            "streaming": false,
            "created_at": 1700000001
          }
        },
        {
          "tool_call": {
            "call_id": "t1",
            "node_id": "root",
            "name": "edit_file",
            "title": "Edit src/main.rs",
            "category": "file_edit",
            "status": "completed",
            "input_json": "{\\"path\\":\\"src/main.rs\\"}",
            "output": "ok",
            "diff": {
              "path": "src/main.rs",
              "old_text": "old_fn()",
              "new_text": "new_fn()",
              "unified_diff": "@@ -1 +1 @@\\n-old_fn()\\n+new_fn()"
            },
            "child_node_id": null,
            "started_at": 1700000002,
            "updated_at": 1700000003
          }
        },
        {
          "plan": {
            "item_id": "p1",
            "node_id": "root",
            "entries": [
              {
                "content": "Add unit tests",
                "status": "in_progress",
                "priority": "high"
              }
            ],
            "updated_at": 1700000004
          }
        },
        {
          "notice": {
            "item_id": "n1",
            "node_id": "root",
            "level": "info",
            "text": "Context compacted",
            "created_at": 1700000005
          }
        }
      ],
      "subagents": [
        {
          "node_id": "sub-1",
          "parent_node_id": "root",
          "role": "Codebase Researcher",
          "agent_type": "research",
          "title": "Survey crate",
          "status": "running",
          "summary": "Scanning proto definitions",
          "tool_uses": 3,
          "usage": {
            "input_tokens": 1000,
            "output_tokens": 200,
            "cached_read_tokens": 500,
            "cached_write_tokens": 0,
            "reasoning_tokens": 50,
            "total_tokens": 1200
          },
          "started_at": 1700000002,
          "updated_at": 1700000005
        }
      ],
      "pending_interactions": [
        {
          "request_id": "req-1",
          "node_id": "root",
          "kind": "permission",
          "title": "Run cargo test",
          "detail": "Execute workspace tests",
          "tool_name": "run_command",
          "tool_input_json": "{\\"cmd\\":\\"cargo test\\"}",
          "diff": null,
          "options": [
            {
              "id": "allow_once",
              "label": "Allow once",
              "description": "Permit this command",
              "style": "allow"
            },
            {
              "id": "deny",
              "label": "Deny",
              "description": null,
              "style": "deny"
            }
          ],
          "questions": [],
          "created_at": 1700000005
        }
      ],
      "config_options": [
        {
          "id": "model",
          "name": "Model",
          "category": "model",
          "current_value": "gemini-4-neon",
          "options": [
            {
              "value": "gemini-4-neon",
              "name": "Gemini Neon",
              "description": "Fast flagship"
            }
          ]
        }
      ],
      "commands": [
        {
          "name": "compact",
          "description": "Compact context window",
          "argument_hint": "[instructions]"
        }
      ],
      "usage": {
        "context_used": 12000,
        "context_window": 1048576,
        "last_turn": {
          "input_tokens": 11000,
          "output_tokens": 1000,
          "cached_read_tokens": 5000,
          "cached_write_tokens": 0,
          "reasoning_tokens": 300,
          "total_tokens": 12000
        },
        "cumulative": {
          "input_tokens": 11000,
          "output_tokens": 1000,
          "cached_read_tokens": 5000,
          "cached_write_tokens": 0,
          "reasoning_tokens": 300,
          "total_tokens": 12000
        },
        "cost_usd": 0.012,
        "breakdown": [
          { "category": "system", "tokens": 2000 },
          { "category": "conversation", "tokens": 10000 }
        ],
        "updated_at": 1700000005
      },
      "quota": {
        "buckets": [
          {
            "id": "5h",
            "group": "Gemini",
            "name": "5-hour window",
            "window": "5h",
            "used_fraction": 0.25,
            "reset_time": "2026-12-29T17:00:00Z",
            "detail": "Nominal"
          }
        ],
        "credits_summary": "Pro tier",
        "updated_at": 1700000005
      },
      "prompt_suggestions": ["Run cargo clippy", "Summarize diff"]
    }
    """

    private func decodeSnapshot(_ json: String = sampleSnapshotJSON) throws -> AgentSessionSnapshotModel {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try JSONDecoder().decode(AgentSessionSnapshotModel.self, from: data)
    }

    private func decodeEvents(_ json: String) throws -> [SequencedAgentEventModel] {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try JSONDecoder().decode([SequencedAgentEventModel].self, from: data)
    }

    // MARK: - Snapshot & Event JSON Decoding

    func testDecodeRustShapedSnapshotJSON() throws {
        let snapshot = try decodeSnapshot()

        XCTAssertEqual(snapshot.info.sessionId, "01JAGENT000000000000000001")
        XCTAssertEqual(snapshot.info.nodeId, "ntn_host_1")
        XCTAssertEqual(snapshot.info.provider, .agy)
        XCTAssertEqual(snapshot.info.title, "Refactor agent transport")
        XCTAssertEqual(snapshot.info.externalSessionId, "ext-session-42")
        XCTAssertEqual(snapshot.info.agent.status, "waiting")
        XCTAssertEqual(snapshot.info.agent.blockedKind, "permission")
        XCTAssertEqual(snapshot.info.agent.progress, 65)
        XCTAssertTrue(snapshot.info.capabilities.supportsThinking)
        XCTAssertTrue(snapshot.info.capabilities.supportsSteer)
        XCTAssertTrue(snapshot.info.capabilities.supportsQuota)
        XCTAssertFalse(snapshot.info.capabilities.supportsRewind)
        XCTAssertEqual(snapshot.info.epoch, 3)
        XCTAssertEqual(snapshot.seq, 5)

        XCTAssertEqual(snapshot.items.count, 4)
        if case .message(let m) = snapshot.items[0] {
            XCTAssertEqual(m.kind, .thinking)
            XCTAssertEqual(m.role, .assistant)
            XCTAssertFalse(m.streaming)
        } else {
            XCTFail("Expected message at index 0")
        }

        if case .toolCall(let t) = snapshot.items[1] {
            XCTAssertEqual(t.callId, "t1")
            XCTAssertEqual(t.category, .fileEdit)
            XCTAssertEqual(t.status, .completed)
            XCTAssertEqual(t.diff?.path, "src/main.rs")
        } else {
            XCTFail("Expected toolCall at index 1")
        }

        if case .plan(let p) = snapshot.items[2] {
            XCTAssertEqual(p.entries.count, 1)
            XCTAssertEqual(p.entries[0].priority, "high")
        } else {
            XCTFail("Expected plan at index 2")
        }

        if case .notice(let n) = snapshot.items[3] {
            XCTAssertEqual(n.level, .info)
            XCTAssertEqual(n.text, "Context compacted")
        } else {
            XCTFail("Expected notice at index 3")
        }

        XCTAssertEqual(snapshot.subagents.count, 1)
        XCTAssertEqual(snapshot.subagents[0].status, .running)
        XCTAssertEqual(snapshot.subagents[0].usage?.totalTokens, 1200)
        XCTAssertEqual(snapshot.pendingInteractions.count, 1)
        XCTAssertEqual(snapshot.pendingInteractions[0].kind, .permission)
        XCTAssertEqual(snapshot.configOptions.count, 1)
        XCTAssertEqual(snapshot.commands.count, 1)
        XCTAssertEqual(snapshot.commands[0].argumentHint, "[instructions]")
        XCTAssertEqual(snapshot.usage.breakdown.count, 2)
        XCTAssertEqual(snapshot.usage.costUsd, 0.012)
        XCTAssertEqual(snapshot.quota?.buckets.count, 1)
        XCTAssertEqual(snapshot.quota?.creditsSummary, "Pro tier")
        XCTAssertEqual(snapshot.promptSuggestions, ["Run cargo clippy", "Summarize diff"])
    }

    func testDecodeAllAgentEventKindVariantsFromRustJSON() throws {
        let eventsJSON = """
        [
          {
            "seq": 1,
            "timestamp": 1700000101,
            "event": {
              "item_upsert": {
                "tool_call": {
                  "call_id": "call-1",
                  "node_id": "root",
                  "name": "run_command",
                  "title": "Run swift test",
                  "category": "shell",
                  "status": "running",
                  "input_json": "{\\"cmd\\":\\"swift test\\"}",
                  "output": null,
                  "diff": null,
                  "child_node_id": null,
                  "started_at": 1700000101,
                  "updated_at": 1700000101
                }
              }
            }
          },
          {
            "seq": 2,
            "timestamp": 1700000102,
            "event": {
              "message_append": {
                "item_id": "msg-2",
                "node_id": "root",
                "role": "assistant",
                "kind": "text",
                "delta": "Hello ",
                "finished": false
              }
            }
          },
          {
            "seq": 3,
            "timestamp": 1700000103,
            "event": {
              "tool_output_append": {
                "call_id": "call-1",
                "node_id": "root",
                "delta": "line 1\\n"
              }
            }
          },
          {
            "seq": 4,
            "timestamp": 1700000104,
            "event": {
              "subagent_upsert": {
                "node_id": "sub-2",
                "parent_node_id": "sub-1",
                "role": "Test Runner",
                "agent_type": "verifier",
                "title": null,
                "status": "completed",
                "summary": "All passed",
                "tool_uses": 2,
                "usage": null,
                "started_at": 1700000100,
                "updated_at": 1700000104
              }
            }
          },
          {
            "seq": 5,
            "timestamp": 1700000105,
            "event": {
              "interaction_requested": {
                "request_id": "req-q",
                "node_id": "root",
                "kind": "question",
                "title": "Choose target",
                "detail": null,
                "tool_name": null,
                "tool_input_json": null,
                "diff": null,
                "options": [],
                "questions": [
                  {
                    "id": "q1",
                    "header": "Platform",
                    "question": "Which platform?",
                    "multi_select": true,
                    "options": [
                      { "id": "macos", "label": "macOS", "description": null, "style": null },
                      { "id": "ios", "label": "iOS", "description": null, "style": null }
                    ]
                  }
                ],
                "created_at": 1700000105
              }
            }
          },
          {
            "seq": 6,
            "timestamp": 1700000106,
            "event": {
              "interaction_resolved": { "request_id": "req-q" }
            }
          },
          {
            "seq": 7,
            "timestamp": 1700000107,
            "event": {
              "usage_updated": {
                "context_used": 24000,
                "context_window": 200000,
                "last_turn": {
                  "input_tokens": 20000,
                  "output_tokens": 4000,
                  "cached_read_tokens": 1000,
                  "cached_write_tokens": 500,
                  "reasoning_tokens": 800,
                  "total_tokens": 24000
                },
                "cumulative": {
                  "input_tokens": 31000,
                  "output_tokens": 5000,
                  "cached_read_tokens": 6000,
                  "cached_write_tokens": 500,
                  "reasoning_tokens": 1100,
                  "total_tokens": 36000
                },
                "cost_usd": 0.045,
                "breakdown": [{ "category": "tools", "tokens": 4000 }],
                "updated_at": 1700000107
              }
            }
          },
          {
            "seq": 8,
            "timestamp": 1700000108,
            "event": {
              "quota_updated": {
                "buckets": [
                  {
                    "id": "7d",
                    "group": "Claude",
                    "name": "Weekly",
                    "window": "7d",
                    "used_fraction": 0.62,
                    "reset_time": null,
                    "detail": null
                  }
                ],
                "credits_summary": "$12.50 remaining",
                "updated_at": 1700000108
              }
            }
          },
          {
            "seq": 9,
            "timestamp": 1700000109,
            "event": {
              "config_options_updated": [
                {
                  "id": "effort",
                  "name": "Effort",
                  "category": "effort",
                  "current_value": "high",
                  "options": [
                    { "value": "low", "name": "Low", "description": null },
                    { "value": "high", "name": "High", "description": "Deep reasoning" }
                  ]
                }
              ]
            }
          },
          {
            "seq": 10,
            "timestamp": 1700000110,
            "event": {
              "commands_updated": [
                { "name": "review", "description": "Review changes", "argument_hint": null }
              ]
            }
          },
          {
            "seq": 11,
            "timestamp": 1700000111,
            "event": {
              "status_updated": {
                "agent": {
                  "status": "done",
                  "agent_name": "Antigravity",
                  "summary": "Finished",
                  "updated_at": 1700000111,
                  "unread": true,
                  "blocked_kind": null,
                  "progress": 100
                },
                "title": "Updated title",
                "external_session_id": "ext-new"
              }
            }
          },
          {
            "seq": 12,
            "timestamp": 1700000112,
            "event": {
              "prompt_suggestions_updated": ["Open PR", "Run benchmarks"]
            }
          },
          {
            "seq": 13,
            "timestamp": 1700000113,
            "event": {
              "session_error": { "message": "Provider exited unexpectedly" }
            }
          }
        ]
        """

        let events = try decodeEvents(eventsJSON)
        XCTAssertEqual(events.count, 13)

        // Verify round-trip re-encoding preserves equality for every variant
        let encoded = try JSONEncoder().encode(events)
        let redecoded = try JSONDecoder().decode([SequencedAgentEventModel].self, from: encoded)
        XCTAssertEqual(redecoded, events)
    }

    func testInteractionReplyAndAttachmentSnakeCaseEncoding() throws {
        let reply = InteractionReplyModel(
            requestId: "req-42",
            selectedOptionId: "allow_once",
            answers: ["q1": ["macos", "ios"]],
            freeText: "Looks good",
            allow: true
        )
        let data = try JSONEncoder().encode(reply)
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(jsonObj["request_id"] as? String, "req-42")
        XCTAssertEqual(jsonObj["selected_option_id"] as? String, "allow_once")
        XCTAssertEqual(jsonObj["free_text"] as? String, "Looks good")
        XCTAssertEqual(jsonObj["allow"] as? Bool, true)

        let attachment = AgentAttachment(kind: .image, path: "/tmp/shot.png", mimeType: "image/png")
        let attData = try JSONEncoder().encode(attachment)
        let attObj = try XCTUnwrap(JSONSerialization.jsonObject(with: attData) as? [String: Any])
        XCTAssertEqual(attObj["kind"] as? String, "image")
        XCTAssertEqual(attObj["mime_type"] as? String, "image/png")
    }

    // MARK: - Incremental ViewState Folding

    func testViewStateIncrementalFoldingAndEpochProtection() throws {
        var state = AgentSessionViewState()
        state.closedReason = "Previous disconnect"

        let snapshot = try decodeSnapshot()
        state.apply(snapshot: snapshot)

        XCTAssertEqual(state.epoch, 3)
        XCTAssertEqual(state.lastSeq, 5)
        XCTAssertNil(state.closedReason)
        XCTAssertEqual(state.items.count, 4)

        // 1. Streaming message append (text + thinking) + tool output append + child node items
        let batch1JSON = """
        [
          {
            "seq": 4,
            "timestamp": 1700000010,
            "event": {
              "session_error": { "message": "Stale seq must be ignored" }
            }
          },
          {
            "seq": 6,
            "timestamp": 1700000011,
            "event": {
              "message_append": {
                "item_id": "m-stream",
                "node_id": "root",
                "role": "assistant",
                "kind": "text",
                "delta": "Hello ",
                "finished": false
              }
            }
          },
          {
            "seq": 7,
            "timestamp": 1700000012,
            "event": {
              "message_append": {
                "item_id": "m-stream",
                "node_id": "root",
                "role": "assistant",
                "kind": "text",
                "delta": "world!",
                "finished": true
              }
            }
          },
          {
            "seq": 8,
            "timestamp": 1700000013,
            "event": {
              "message_append": {
                "item_id": "think-sub",
                "node_id": "sub-1",
                "role": "assistant",
                "kind": "thinking",
                "delta": "Analyzing crate",
                "finished": false
              }
            }
          },
          {
            "seq": 9,
            "timestamp": 1700000014,
            "event": {
              "tool_output_append": {
                "call_id": "t1",
                "node_id": "root",
                "delta": "\\nmore output"
              }
            }
          },
          {
            "seq": 10,
            "timestamp": 1700000015,
            "event": {
              "subagent_upsert": {
                "node_id": "sub-1",
                "parent_node_id": "root",
                "role": "Codebase Researcher",
                "agent_type": "research",
                "title": "Survey crate",
                "status": "completed",
                "summary": "Done scanning",
                "tool_uses": 5,
                "usage": {
                  "input_tokens": 2000,
                  "output_tokens": 400,
                  "cached_read_tokens": 500,
                  "cached_write_tokens": 0,
                  "reasoning_tokens": 50,
                  "total_tokens": 2400
                },
                "started_at": 1700000002,
                "updated_at": 1700000015
              }
            }
          },
          {
            "seq": 11,
            "timestamp": 1700000016,
            "event": {
              "subagent_upsert": {
                "node_id": "sub-2",
                "parent_node_id": "sub-1",
                "role": "Verifier",
                "agent_type": "test",
                "title": null,
                "status": "running",
                "summary": null,
                "tool_uses": 1,
                "usage": null,
                "started_at": 1700000016,
                "updated_at": 1700000016
              }
            }
          },
          {
            "seq": 12,
            "timestamp": 1700000017,
            "event": {
              "interaction_resolved": { "request_id": "req-1" }
            }
          },
          {
            "seq": 13,
            "timestamp": 1700000018,
            "event": {
              "usage_updated": {
                "context_used": 32000,
                "context_window": 1048576,
                "last_turn": {
                  "input_tokens": 20000,
                  "output_tokens": 1000,
                  "cached_read_tokens": 0,
                  "cached_write_tokens": 0,
                  "reasoning_tokens": 0,
                  "total_tokens": 21000
                },
                "cumulative": {
                  "input_tokens": 31000,
                  "output_tokens": 2000,
                  "cached_read_tokens": 5000,
                  "cached_write_tokens": 0,
                  "reasoning_tokens": 300,
                  "total_tokens": 33000
                },
                "cost_usd": 0.03,
                "breakdown": [],
                "updated_at": 1700000018
              }
            }
          },
          {
            "seq": 14,
            "timestamp": 1700000019,
            "event": {
              "config_options_updated": [
                {
                  "id": "mode",
                  "name": "Mode",
                  "category": "mode",
                  "current_value": "auto",
                  "options": [
                    { "value": "default", "name": "Default", "description": null },
                    { "value": "auto", "name": "Auto", "description": null }
                  ]
                }
              ]
            }
          },
          {
            "seq": 15,
            "timestamp": 1700000020,
            "event": {
              "commands_updated": [
                { "name": "help", "description": "Show help", "argument_hint": null }
              ]
            }
          },
          {
            "seq": 16,
            "timestamp": 1700000021,
            "event": {
              "quota_updated": {
                "buckets": [],
                "credits_summary": "Updated",
                "updated_at": 1700000021
              }
            }
          },
          {
            "seq": 17,
            "timestamp": 1700000022,
            "event": {
              "status_updated": {
                "agent": {
                  "status": "done",
                  "agent_name": "Antigravity",
                  "summary": "Complete",
                  "updated_at": 1700000022,
                  "unread": false,
                  "blocked_kind": null,
                  "progress": 100
                },
                "title": "New Title",
                "external_session_id": "ext-99"
              }
            }
          }
        ]
        """

        state.apply(epoch: 3, events: try decodeEvents(batch1JSON))

        // Stale seq 4 was ignored
        XCTAssertNil(state.lastError)
        XCTAssertEqual(state.lastSeq, 17)

        // Streaming text merged and finished
        let rootItems = state.items(forNode: "root")
        let subItems = state.items(forNode: "sub-1")
        XCTAssertEqual(rootItems.count, 5)
        XCTAssertEqual(subItems.count, 1)

        if case .message(let streamed) = rootItems.first(where: { $0.id == "m-stream" }) {
            XCTAssertEqual(streamed.text, "Hello world!")
            XCTAssertFalse(streamed.streaming)
        } else {
            XCTFail("Expected merged m-stream message")
        }

        if case .message(let subThink) = subItems.first {
            XCTAssertEqual(subThink.kind, .thinking)
            XCTAssertTrue(subThink.streaming)
            XCTAssertEqual(subThink.text, "Analyzing crate")
        } else {
            XCTFail("Expected thinking item on sub-1")
        }

        // Tool output appended
        if case .toolCall(let tool) = rootItems.first(where: { $0.id == "t1" }) {
            XCTAssertEqual(tool.output, "ok\nmore output")
            XCTAssertEqual(tool.updatedAt, 1700000014)
        } else {
            XCTFail("Expected updated toolCall t1")
        }

        // Subagents upserted and hierarchical child lookup works
        XCTAssertEqual(state.childSubagents(of: "root").map(\.nodeId), ["sub-1"])
        XCTAssertEqual(state.childSubagents(of: "sub-1").map(\.nodeId), ["sub-2"])
        XCTAssertEqual(state.subagents.first(where: { $0.nodeId == "sub-1" })?.status, .completed)
        XCTAssertEqual(state.subagents.first(where: { $0.nodeId == "sub-1" })?.toolUses, 5)

        // Interaction resolved
        XCTAssertTrue(state.pendingInteractions.isEmpty)

        // Usage synced to info
        XCTAssertEqual(state.usage.contextUsed, 32000)
        XCTAssertEqual(state.info?.contextUsed, 32000)

        // Config, commands, quota, status updated
        XCTAssertEqual(state.configOptions.first?.id, "mode")
        XCTAssertEqual(state.commands.map(\.name), ["help"])
        XCTAssertEqual(state.quota?.creditsSummary, "Updated")
        XCTAssertEqual(state.info?.title, "New Title")
        XCTAssertEqual(state.info?.externalSessionId, "ext-99")
        XCTAssertEqual(state.info?.agent.status, "done")

        // 2. Epoch mismatch protection: events from epoch 2 or epoch 4 MUST be ignored!
        let wrongEpochJSON = """
        [
          {
            "seq": 99,
            "timestamp": 1700000099,
            "event": { "session_error": { "message": "Wrong epoch!" } }
          }
        ]
        """
        state.apply(epoch: 4, events: try decodeEvents(wrongEpochJSON))
        XCTAssertEqual(state.epoch, 3)
        XCTAssertEqual(state.lastSeq, 17)
        XCTAssertNil(state.lastError)
    }

    // MARK: - Controller Seeding & Subagent Ancestry

    @MainActor
    func testControllerSeedsInitialInfoAndComputesSubagentAncestry() throws {
        let capsJSON = """
        {"supports_thinking":true,"supports_subagents":true,"supports_steer":true,"supports_rewind":false,"supports_context_breakdown":false,"supports_quota":true,"supports_images":false,"supports_slash_commands":true,"supports_session_resume":true}
        """
        let initial = CoreAgentSessionInfo(
            sessionId: "sess-1",
            nodeId: "host-1",
            provider: "claude",
            providerDisplayName: "Claude Code",
            title: "Fix tests",
            cwd: "/Users/lyn/repo",
            externalSessionId: nil,
            agent: CoreAgentInfo(
                status: "working",
                agentName: "Claude Code",
                title: "Fix tests",
                summary: nil,
                updatedAt: 100,
                unread: false,
                blockedKind: nil,
                progress: nil
            ),
            capabilitiesJson: capsJSON,
            currentModel: "claude-opus-4",
            currentMode: "default",
            activeSubagents: 1,
            pendingInteractions: 0,
            contextUsed: 5000,
            contextWindow: 200000,
            labels: [:],
            createdAt: 100,
            lastActivityAt: 100,
            epoch: 2
        )

        let controller = AgentSessionController(nodeId: "host-1", sessionId: "sess-1", initialInfo: initial)
        XCTAssertEqual(controller.state.info?.provider, .claude)
        XCTAssertEqual(controller.state.info?.title, "Fix tests")
        XCTAssertEqual(controller.state.usage.contextUsed, 5000)
        XCTAssertEqual(controller.state.usage.contextWindow, 200000)
        XCTAssertTrue(controller.isWorking)
        XCTAssertTrue(controller.canSteer)
        XCTAssertEqual(controller.selectedNodeId, "root")
        // Epoch remains 0 until first snapshot arrives so initial attach fetches full snapshot
        XCTAssertEqual(controller.state.epoch, 0)

        controller.state.subagents = [
            SubagentInfoModel(nodeId: "sub-a", parentNodeId: "root", role: "Explorer", agentType: "research", status: .running),
            SubagentInfoModel(nodeId: "sub-b", parentNodeId: "sub-a", role: "Checker", agentType: "verify", status: .running),
        ]
        controller.selectedNodeId = "sub-b"
        XCTAssertEqual(controller.subagentAncestry.map(\.nodeId), ["sub-a", "sub-b"])
        XCTAssertEqual(controller.activeSubagentCount, 2)
    }

    // MARK: - Diff Synthesis & Markdown Parsing Helpers

    func testDiffSynthesisFromOldAndNewText() {
        let diff = ToolDiffModel(
            path: "Sources/App.swift",
            oldText: "line1\noldValue\nline3",
            newText: "line1\nnewValue\nextraLine\nline3",
            unifiedDiff: nil
        )
        let unified = AgentDiffBuilder.unifiedDiffText(for: diff)
        XCTAssertNotNil(unified)
        XCTAssertTrue(unified?.contains("-oldValue") == true)
        XCTAssertTrue(unified?.contains("+newValue") == true)
        XCTAssertTrue(unified?.contains("+extraLine") == true)
        let stats = AgentDiffBuilder.stats(for: unified ?? "")
        XCTAssertEqual(stats.added, 2)
        XCTAssertEqual(stats.removed, 1)

        let rows = AgentDiffBuilder.parsedRows(from: unified ?? "")
        XCTAssertTrue(rows.contains(where: { $0.kind == .hunk }))
        XCTAssertEqual(rows.filter { $0.kind == .added }.count, 2)
        XCTAssertEqual(rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(rows.first(where: { $0.kind == .removed })?.lineNumber, "2")
        XCTAssertEqual(rows.first(where: { $0.kind == .added })?.lineNumber, "2")
    }

    @MainActor
    func testTUIFormattersAndControllerPlanMetrics() throws {
        XCTAssertEqual(AgentFormatters.shortFileName("Sources/NyaAgentUI/AgentToolCardView.swift"), "AgentToolCardView.swift")
        XCTAssertEqual(AgentFormatters.displayRelativePath("/repo/Sources/App.swift", cwd: "/repo"), "Sources/App.swift")
        XCTAssertEqual(AgentFormatters.tokens(28_400), "28.4k")
        XCTAssertEqual(AgentFormatters.tokens(1_000_000), "1M")

        let tool = AgentTimelineItem.ToolCallPayload(
            callId: "c1",
            nodeId: "root",
            name: "edit_file",
            title: "Edit file",
            category: .fileEdit,
            status: .completed,
            inputJson: "{\"path\":\"Sources/App.swift\"}"
        )
        XCTAssertEqual(AgentFormatters.compactToolVerb(for: tool), "Update")
        XCTAssertEqual(AgentFormatters.extractFilePath(from: tool), "Sources/App.swift")

        let controller = AgentSessionController(nodeId: "host-1", sessionId: "sess-plan")
        let snapshot = try decodeSnapshot()
        controller.state.apply(snapshot: snapshot)
        XCTAssertEqual(controller.latestPlan?.entries.count, 1)
        XCTAssertEqual(controller.planCompletedCount, 0)
        XCTAssertEqual(controller.rootToolCount, 1)
    }

    @MainActor
    func testTimelineGrouperFoldsConsecutiveActivityAndDeduplicatesOptimisticPrompt() throws {
        let snapshot = try decodeSnapshot()
        let items = snapshot.items

        // Completed turn (not working) folds thinking + edit + plan into 1 collapsed group before notice
        let completedSegs = AgentTimelineGrouper.buildSegments(
            items: items,
            optimisticPrompt: nil,
            isWorking: false
        )
        XCTAssertEqual(completedSegs.count, 2) // 1 activityGroup + 1 notice (plan absorbed into bottom dock)
        if case .activityGroup(let group) = completedSegs[0] {
            XCTAssertFalse(group.isActiveTail)
            XCTAssertEqual(group.thinkingCount, 1)
            XCTAssertEqual(group.toolCalls.count, 1)
            XCTAssertEqual(group.totalAdded, 1)
            XCTAssertEqual(group.totalRemoved, 1)
            XCTAssertTrue(group.summaryLabel.contains("Thought"))
            XCTAssertTrue(group.summaryLabel.contains("Edited 1 file (+1 -1)"))
        } else {
            XCTFail("Expected folded activityGroup at index 0")
        }

        // Optimistic prompt appears even when identical to a previous user message ("continue" twice!)
        let repeatedItems = items + [
            .message(AgentTimelineItem.MessagePayload(
                itemId: "u-prev",
                nodeId: "root",
                role: .user,
                kind: .text,
                text: "continue",
                streaming: false,
                createdAt: 1700000090
            ))
        ]
        let withRepeatedOpt = AgentTimelineGrouper.buildSegments(
            items: repeatedItems,
            optimisticPrompt: (id: "opt-2", text: "continue"),
            isWorking: true
        )
        XCTAssertEqual(withRepeatedOpt.last?.id, "opt:opt-2")

        // Latest empty plan clears TASKS dock rather than falling back to stale plan
        let controller = AgentSessionController(nodeId: "host-1", sessionId: "sess-plan-clear")
        controller.state.apply(snapshot: snapshot)
        XCTAssertNotNil(controller.latestPlan)
        controller.state.items.append(.plan(AgentTimelineItem.PlanPayload(
            itemId: "p-clear",
            nodeId: "root",
            entries: [],
            updatedAt: 1700000100
        )))
        XCTAssertNil(controller.latestPlan)
    }

    @MainActor
    func testPromptQueueInterruptAndHistoryLifecycle() async throws {
        let store = FleetStore()
        let controller = AgentSessionController(nodeId: "host-1", sessionId: "sess-q")
        var snapshot = try decodeSnapshot()
        snapshot.info.agent.status = "working"
        snapshot.pendingInteractions = []
        controller.state.apply(snapshot: snapshot)

        XCTAssertTrue(controller.isWorking)
        XCTAssertTrue(controller.canInterruptCurrentNode)
        XCTAssertTrue(controller.liveTurnPhase.isActive)
        // Silent reasoning gap after tool calls (common in ACP/agy) shows Thinking…, not Waiting for response…
        XCTAssertEqual(controller.liveTurnPhase.shortLabel, "Thinking…")

        // After a user message with no subsequent items yet, still shows Thinking… while working
        controller.state.items.append(.message(.init(
            itemId: "u-gap",
            nodeId: "root",
            role: .user,
            kind: .text,
            text: "Check workspace",
            streaming: false,
            createdAt: 1700000200
        )))
        XCTAssertEqual(controller.liveTurnPhase, .thinking(preview: nil))

        // After a tool completes and model is reasoning about next step, still shows Thinking…
        controller.state.items.append(.toolCall(.init(
            callId: "tc-done-gap",
            nodeId: "root",
            name: "read_file",
            title: "Cargo.toml",
            category: .fileRead,
            status: .completed,
            startedAt: 1700000201,
            updatedAt: 1700000202
        )))
        XCTAssertEqual(controller.liveTurnPhase, .thinking(preview: nil))

        // Submitting while working enqueues cleanly without touching network or throwing
        controller.draftText = "第一条排队消息"
        await controller.submitOrEnqueue(store: store)
        XCTAssertEqual(controller.draftText, "")
        XCTAssertEqual(controller.queuedPrompts.count, 1)
        XCTAssertEqual(controller.queuedPrompts[0].text, "第一条排队消息")

        controller.draftText = "第二条排队消息"
        await controller.submitOrEnqueue(store: store)
        XCTAssertEqual(controller.queuedPrompts.count, 2)

        // Edit pops item back into composer draft and requests focus
        let prevFocus = controller.focusRequestNonce
        let firstId = controller.queuedPrompts[0].id
        controller.editQueuedPrompt(id: firstId)
        XCTAssertEqual(controller.draftText, "第一条排队消息")
        XCTAssertEqual(controller.queuedPrompts.count, 1)
        XCTAssertEqual(controller.focusRequestNonce, prevFocus + 1)

        // Waiting-for-approval state ALSO allows interruption
        controller.state.info?.agent.status = "waiting"
        XCTAssertTrue(controller.canInterruptCurrentNode)

        // Interrupt pauses remaining queue cleanly
        await controller.interruptTurn(store: store)
        XCTAssertTrue(controller.isQueuePaused)

        // Prompt history recall steps backward & forward and restores stashed draft
        controller.draftText = ""
        XCTAssertTrue(controller.stepPromptHistory(delta: -1))
        XCTAssertEqual(controller.draftText, "第二条排队消息")
        XCTAssertTrue(controller.stepPromptHistory(delta: -1))
        XCTAssertEqual(controller.draftText, "第一条排队消息")
        XCTAssertTrue(controller.stepPromptHistory(delta: 1))
        XCTAssertEqual(controller.draftText, "第二条排队消息")
        XCTAssertTrue(controller.stepPromptHistory(delta: 1))
        XCTAssertEqual(controller.draftText, "")

        controller.clearQueue()
        XCTAssertTrue(controller.queuedPrompts.isEmpty)
        XCTAssertFalse(controller.isQueuePaused)
    }

    #if canImport(AppKit)
    @MainActor
    func testMacComposerRespectsCJKIMEMarkedTextOnReturnAndEscape() {
        var submittedTexts: [String] = []
        var escapeCount = 0
        var bindingText = ""
        var height: CGFloat = AgentMacTextEditor.baseEditorHeight

        let editor = AgentMacTextEditor(
            text: Binding(get: { bindingText }, set: { bindingText = $0 }),
            inlineTokens: [:],
            inlineTokensRevision: 0,
            placeholder: "Message…",
            isDisabled: false,
            isDark: true,
            menuActive: false,
            canSteer: false,
            focusRequestNonce: 0,
            onFocusChange: { _ in },
            onComposingChange: { _ in },
            onUserEdit: {},
            onSubmit: { _ in submittedTexts.append(bindingText) },
            onEscape: { escapeCount += 1 },
            onCtrlC: {},
            onMenuMove: { _ in },
            onMenuTabComplete: {},
            onHistoryStep: { _ in false },
            dynamicHeight: Binding(get: { height }, set: { height = $0 })
        )
        let coord = editor.makeCoordinator()
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        let tv = TUIInputTextView(frame: NSRect(x: 0, y: 0, width: 400, height: AgentMacTextEditor.baseEditorHeight), textContainer: tc)
        tv.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.applyTheme(isDark: true)
        tv.coordinator = coord
        tv.delegate = coord
        coord.textView = tv

        // 0. Zero-jump height stability: empty, English, and Chinese CJK 1-line stay locked at 24pt!
        coord.recalculateHeightNow()
        XCTAssertEqual(height, AgentMacTextEditor.baseEditorHeight, accuracy: 0.5)
        tv.string = "hello world"
        tv.normalizeParagraphMetrics()
        coord.recalculateHeightNow()
        XCTAssertEqual(height, AgentMacTextEditor.baseEditorHeight, accuracy: 0.5)
        tv.string = "中文测试输入不撑高"
        tv.normalizeParagraphMetrics()
        coord.recalculateHeightNow()
        XCTAssertEqual(height, AgentMacTextEditor.baseEditorHeight, accuracy: 0.5)
        tv.string = "line1\nline2"
        tv.normalizeParagraphMetrics()
        coord.recalculateHeightNow()
        XCTAssertGreaterThanOrEqual(height, 42)
        tv.string = ""
        coord.recalculateHeightNow()
        XCTAssertEqual(height, AgentMacTextEditor.baseEditorHeight, accuracy: 0.5)

        // 1a. Active Chinese Pinyin IME composition (`hasMarkedText() == true`)
        tv.setMarkedText(
            "zhong'wen",
            selectedRange: NSRange(location: 9, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(tv.hasMarkedText())

        // Pressing Return while IME is composing MUST NOT submit uncommitted pre-edit text!
        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(submittedTexts.isEmpty, "IME Return must never submit uncommitted pre-edit text")

        // 1b. Active IME composition: Escape MUST be swallowed cleanly and NEVER fire onEscape!
        tv.setMarkedText(
            "ce'shi",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(tv.hasMarkedText())
        tv.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapeCount, 0, "IME Escape must never hijack IME dismissal")

        // 2. Commit Chinese text -> Return MUST now submit committed text!
        tv.insertText("中文输入测试", replacementRange: NSRange(location: 0, length: tv.string.utf16.count))
        tv.unmarkText()
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, "中文输入测试")
        XCTAssertEqual(bindingText, "中文输入测试")

        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(submittedTexts, ["中文输入测试"])

        tv.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(escapeCount, 1)
    }
    #endif

    func testMarkdownParserHandlesStreamingUnclosedCodeBlocksAndFileLinks() throws {
        let md = """
        # Summary

        Updated `Sources/Foo.swift:42` and `/abs/path/Bar.rs:10`.

        ```swift
        let x = 1
        """
        let blocks = AgentMarkdownParser.parse(md)
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0], .heading(level: 1, text: "Summary"))
        XCTAssertEqual(blocks[2], .codeBlock(language: "swift", code: "let x = 1"))

        let linkified = AgentFileLinkParser.linkifyInlineFilePaths(in: "See `Sources/Foo.swift:42`")
        XCTAssertTrue(linkified.contains("nyafile://open?"))
        let start = try XCTUnwrap(linkified.range(of: "nyafile://"))
        let end = try XCTUnwrap(linkified[start.lowerBound...].firstIndex(of: ")"))
        let url = try XCTUnwrap(URL(string: String(linkified[start.lowerBound..<end])))
        let target = AgentFileLinkParser.extractFileTarget(from: url, cwd: "/repo")
        XCTAssertEqual(target?.0, "/repo/Sources/Foo.swift")
        XCTAssertEqual(target?.1, 42)
    }

    func testStreamingMarkdownSanitizerAndGFMTablesAndTaskLists() {
        // 1. Streaming inline auto-closing without raw-token flicker
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Hello **wor"), "Hello **wor**")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Hello **wor*"), "Hello **wor**")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Hello **"), "Hello ")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Run `swift te"), "Run `swift te`")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Run `"), "Run ")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Use *native"), "Use *native*")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Compute 2 * 3"), "Compute 2 * 3")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Drop ~~legacy"), "Drop ~~legacy~~")
        XCTAssertEqual(AgentStreamingMarkdownSanitizer.sanitizeInline("Escaped \\*literal"), "Escaped \\*literal")
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("Open [App.swift](file:///Users/lyn/App"),
            "Open App.swift"
        )
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("**Bold** and `code` done"),
            "**Bold** and `code` done"
        )
        // P1-4 regression checks: code spans with link syntax, multi-backticks, nested bold+italic
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("Use `[foo](bar`"),
            "Use `[foo](bar`"
        )
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("Span ``a ` b`` ok"),
            "Span ``a ` b`` ok"
        )
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("**bold *italic"),
            "**bold *italic***"
        )
        XCTAssertEqual(
            AgentStreamingMarkdownSanitizer.sanitizeInline("*italic **bold"),
            "*italic **bold***"
        )

        // P2-5 regression check: double-backtick spans are preserved atomically
        XCTAssertEqual(
            AgentFileLinkParser.linkifyInlineFilePaths(in: "Literal ``Sources/Foo.swift`` kept"),
            "Literal ``Sources/Foo.swift`` kept"
        )

        // 2. Native inline builder produces styled bold/code runs even while streaming
        let streamedAttr = AgentInlineMarkdownBuilder.build("Check `AgentView.swift` and **live", isStreaming: true, baseFontSize: 13)
        XCTAssertEqual(String(streamedAttr.characters), "Check AgentView.swift and live")
        XCTAssertTrue(streamedAttr.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }))
        XCTAssertTrue(streamedAttr.runs.contains(where: { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }))

        // 3. GFM Pipe Tables with alignments, backtick pipes, backslashes, streaming tail + Task Lists
        let gfm = """
        ## Verification

        - [x] Inset Claude Code composer
        - [ ] Live streaming table

        | Module | Command | Path |
        | :--- | :---: | ---: |
        | `NyaAgentUI` | `cat a | grep b` | `C:\\Users\\lyn` |
        | \\*lit\\* | a \\| b | 1.2ms |
        """
        let blocks = AgentMarkdownParser.parse(gfm)
        XCTAssertEqual(blocks.count, 4)
        XCTAssertEqual(blocks[0], .heading(level: 2, text: "Verification"))
        XCTAssertEqual(blocks[1], .taskItem(checked: true, indent: 0, text: "Inset Claude Code composer"))
        XCTAssertEqual(blocks[2], .taskItem(checked: false, indent: 0, text: "Live streaming table"))
        if case .table(let headers, let alignments, let rows) = blocks[3] {
            XCTAssertEqual(headers, ["Module", "Command", "Path"])
            XCTAssertEqual(alignments, [.leading, .center, .trailing])
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows[0], ["`NyaAgentUI`", "`cat a | grep b`", "`C:\\Users\\lyn`"])
            XCTAssertEqual(rows[1], ["\\*lit\\*", "a | b", "1.2ms"])
        } else {
            XCTFail("Expected GFM table block at index 3, got \(blocks[3])")
        }

        // Streaming partial table row stays inside table instead of flashing below as raw paragraph
        let streamingTable = """
        | Key | Value |
        | --- | --- |
        | `foo` | 1 |
        | `bar
        """
        let streamBlocks = AgentMarkdownParser.parse(streamingTable)
        XCTAssertEqual(streamBlocks.count, 1)
        if case .table(_, _, let sRows) = streamBlocks[0] {
            XCTAssertEqual(sRows.count, 2)
            XCTAssertEqual(sRows[1], ["`bar"])
        } else {
            XCTFail("Expected single table block while streaming partial row")
        }

        // Table terminates cleanly before heading containing pipe
        let tableThenHeading = """
        | A | B |
        | --- | --- |
        | 1 | 2 |
        # Next | Section
        """
        let splitBlocks = AgentMarkdownParser.parse(tableThenHeading)
        XCTAssertEqual(splitBlocks.count, 2)
        XCTAssertEqual(splitBlocks[1], .heading(level: 1, text: "Next | Section"))
    }

    @MainActor
    func testComposerAttachmentsPastedTextAndFileMentions() async throws {
        // 1. Pasted text collapse threshold
        XCTAssertFalse(AgentComposerItem.shouldCollapsePastedText("short text\nline 2"))
        let longLines = (1...8).map { "line \($0): diagnostic stack frame" }.joined(separator: "\n")
        XCTAssertTrue(AgentComposerItem.shouldCollapsePastedText(longLines))
        XCTAssertTrue(AgentComposerItem.shouldCollapsePastedText(String(repeating: "a", count: 500)))

        // 2. @file mention parser ignores emails and extracts active trailing @query
        XCTAssertNil(AgentFileMentionParser.activeQuery(in: "send to test@example.com"))
        let m1 = try XCTUnwrap(AgentFileMentionParser.activeQuery(in: "inspect @Sources/App"))
        XCTAssertEqual(m1.query, "Sources/App")
        let split1 = AgentFileMentionParser.splitDirectoryAndFilter(query: m1.query, cwd: "/repo")
        XCTAssertEqual(split1.dirPath, "/repo/Sources")
        XCTAssertEqual(split1.filter, "App")
        XCTAssertEqual(split1.relativePrefix, "Sources/")

        // 3. Controller staging, prompt composition, inline unpack, queueing & restore
        let store = FleetStore()
        let controller = AgentSessionController(nodeId: "host-1", sessionId: "sess-att")
        var snapshot = try decodeSnapshot()
        snapshot.info.agent.status = "working"
        snapshot.pendingInteractions = []
        controller.state.apply(snapshot: snapshot)

        controller.attachHostPaths(["/repo/Sources/App.swift", "/tmp/shot.png"], store: store)
        let pasted = controller.addPastedText(longLines)
        XCTAssertEqual(controller.stagedItems.count, 3)
        XCTAssertTrue(controller.stagedItems[0].isFile)
        XCTAssertTrue(controller.stagedItems[1].isImage)
        XCTAssertTrue(pasted.chipTitle.contains("Pasted text #1 +8 lines"))

        let composed = AgentComposerItem.composeSubmission(draftText: "请分析这些内容", items: controller.stagedItems)
        XCTAssertTrue(composed.text.contains("请分析这些内容"))
        XCTAssertTrue(composed.text.contains("line 8: diagnostic stack frame"))
        XCTAssertEqual(composed.attachments.count, 2)
        XCTAssertEqual(composed.attachments[0], AgentAttachment(kind: .file, path: "/repo/Sources/App.swift", mimeType: nil))
        XCTAssertEqual(composed.attachments[1], AgentAttachment(kind: .image, path: "/tmp/shot.png", mimeType: "image/png"))

        // Enqueue while working preserves inline tokens inside draftText & restores them on editQueuedPrompt
        controller.draftText = "排队的带附件消息 " + controller.draftText
        await controller.submitOrEnqueue(store: store)
        XCTAssertEqual(controller.draftText, "")
        XCTAssertTrue(controller.stagedItems.isEmpty)
        XCTAssertEqual(controller.queuedPrompts.count, 1)
        XCTAssertEqual(controller.queuedPrompts[0].badgeSummary, "1 img · 1 file · 1 paste")

        controller.editQueuedPrompt(id: controller.queuedPrompts[0].id)
        XCTAssertTrue(controller.draftText.hasPrefix("排队的带附件消息 "))
        XCTAssertEqual(controller.stagedItems.count, 3)

        // Inline unpack converts pasted chip back into editable draftText
        controller.inlinePastedText(id: pasted.id)
        XCTAssertEqual(controller.stagedItems.count, 2)
        XCTAssertTrue(controller.draftText.contains("line 1: diagnostic stack frame"))

        // Backspace-on-empty helper pops last chip
        XCTAssertTrue(controller.removeLastStagedItem())
        XCTAssertEqual(controller.stagedItems.count, 1)

        // Bounded line extractor stops cleanly without scanning huge strings
        let huge = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let head = AgentComposerItem.firstLines(of: huge, maxLines: 5)
        XCTAssertEqual(head.lines.count, 5)
        XCTAssertTrue(head.hasMore)
        XCTAssertEqual(head.lines.last, "line 5")

        // Failed attachment blocks silent drop on submit
        let broken = AgentComposerItem(
            kind: .file(path: "", displayName: "broken.png", sizeBytes: 10, isDirectory: false),
            isUploading: false,
            uploadError: "Network timeout"
        )
        controller.insertInlineToken(broken)
        XCTAssertTrue(controller.hasFailedStagedItems)
        let draftBeforeBlocked = controller.draftText
        await controller.submitOrEnqueue(store: store)
        XCTAssertEqual(controller.draftText, draftBeforeBlocked)
        XCTAssertNotNil(controller.actionError)
    }

    #if canImport(AppKit)
    @MainActor
    func testInlineNSTextAttachmentInsertionSerializationAndZeroHeightJump() throws {
        var bindingText = ""
        var height: CGFloat = AgentComposerMetrics.baseEditorHeight
        let tokens: [UUID: AgentComposerItem] = [:]

        let editor = AgentMacTextEditor(
            text: Binding(get: { bindingText }, set: { bindingText = $0 }),
            inlineTokens: tokens,
            inlineTokensRevision: 0,
            placeholder: "Message…",
            isDisabled: false,
            isDark: true,
            menuActive: false,
            canSteer: false,
            focusRequestNonce: 0,
            onFocusChange: { _ in },
            onComposingChange: { _ in },
            onUserEdit: {},
            onSubmit: { _ in },
            onEscape: {},
            onCtrlC: {},
            onMenuMove: { _ in },
            onMenuTabComplete: {},
            onHistoryStep: { _ in false },
            dynamicHeight: Binding(get: { height }, set: { height = $0 })
        )
        let coord = editor.makeCoordinator()
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        let tv = TUIInputTextView(frame: NSRect(x: 0, y: 0, width: 600, height: AgentComposerMetrics.baseEditorHeight), textContainer: tc)
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.applyTheme(isDark: true)
        tv.coordinator = coord
        tv.delegate = coord
        coord.textView = tv

        let imgItem = AgentComposerItem(kind: .image(
            path: "/tmp/shot.png",
            displayName: "Image #1",
            mimeType: "image/png",
            localPreviewPath: nil,
            thumbnailData: nil,
            pixelWidth: 1200,
            pixelHeight: 800,
            sizeBytes: 42_000
        ))
        let fileItem = AgentComposerItem(kind: .file(
            path: "/repo/Sources/App.swift",
            displayName: "App.swift",
            sizeBytes: 1200,
            isDirectory: false
        ))

        tv.string = "对比"
        tv.normalizeParagraphMetrics()
        tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
        tv.insertInlineTokenAtCurrentSelection(imgItem)
        tv.insertText("和", replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.insertInlineTokenAtCurrentSelection(fileItem)

        // 1. Single-line height with inline pills stays locked at 24pt (ZERO jump!)
        coord.recalculateHeightNow()
        XCTAssertEqual(height, AgentComposerMetrics.baseEditorHeight, accuracy: 0.5)

        // 2. Serialization preserves exact inline order
        let serialized = tv.serializeDraftString()
        XCTAssertTrue(serialized.contains(AgentInlineDraftCodec.sentinel(for: imgItem.id)))
        XCTAssertTrue(serialized.contains(AgentInlineDraftCodec.sentinel(for: fileItem.id)))
        let composed = AgentInlineDraftCodec.composeForSubmission(
            draft: serialized,
            tokens: [imgItem.id: imgItem, fileItem.id: fileItem]
        )
        XCTAssertEqual(composed.promptText, "对比 [Image #1] 和 @App.swift")
        XCTAssertEqual(composed.attachments.count, 2)
        XCTAssertEqual(composed.attachments[0].kind, .image)
        XCTAssertEqual(composed.attachments[1].kind, .file)

        // 3. P0-4 regression: caret placed directly after an inline pill MUST preserve dark-mode font & color
        let pillLoc = (tv.textStorage?.string as NSString?)?.range(of: "\u{FFFC}").location ?? 0
        tv.setSelectedRange(NSRange(location: pillLoc + 1, length: 0))
        let typingFont = tv.typingAttributes[.font] as? NSFont
        let typingColor = (tv.typingAttributes[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        XCTAssertEqual(typingFont?.pointSize ?? 0, 13, accuracy: 0.5)
        XCTAssertGreaterThan(typingColor?.redComponent ?? 0, 0.8, "Dark mode typing color after inline pill must stay light!")

        // 4. P0-5 regression: copying a selection containing an inline pill writes clean readable text (zero `\u{FFFC}`)
        tv.setSelectedRange(NSRange(location: 0, length: tv.textStorage?.length ?? 0))
        tv.copy(nil)
        let copiedStr = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertFalse(copiedStr.contains("\u{FFFC}"), "Copy must never emit raw U+FFFC object replacement glyphs")
        XCTAssertTrue(copiedStr.contains("[Image #1]"))
        XCTAssertTrue(copiedStr.contains("@App.swift"))

        // 5. P0-7 regression: duplicate user prompts with different files resolve chronologically without overwriting turn 1
        let dupCtrl = AgentSessionController(nodeId: "host-1", sessionId: "dup-sent")
        let fileA = AgentComposerItem(kind: .file(path: "/repo/foo/README.md", displayName: "README.md", sizeBytes: 100, isDirectory: false))
        let fileB = AgentComposerItem(kind: .file(path: "/repo/bar/README.md", displayName: "README.md", sizeBytes: 200, isDirectory: false))
        dupCtrl.sentPromptRecords = [
            AgentSentPromptRecord(sentPromptText: "summarize @README.md", displayText: "summarize @README.md", items: [fileA]),
            AgentSentPromptRecord(sentPromptText: "summarize @README.md", displayText: "summarize @README.md", items: [fileB]),
        ]
        dupCtrl.state.items = [
            .message(.init(itemId: "u-1", nodeId: "root", role: .user, kind: .text, text: "summarize @README.md", streaming: false, createdAt: 1)),
            .message(.init(itemId: "u-2", nodeId: "root", role: .user, kind: .text, text: "summarize @README.md", streaming: false, createdAt: 2)),
        ]
        XCTAssertEqual(dupCtrl.sentRecord(forUserMessageItemId: "u-1", text: "summarize @README.md")?.items.first?.hostPath, "/repo/foo/README.md")
        XCTAssertEqual(dupCtrl.sentRecord(forUserMessageItemId: "u-2", text: "summarize @README.md")?.items.first?.hostPath, "/repo/bar/README.md")
    }

    @MainActor
    func testTimelineAppKitScrollNeverTurnsBlankOnShortOrLongConversationAfterSend() async throws {
        _ = NSApplication.shared
        let store = FleetStore()

        func findTimelineScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView, !(sv.documentView is TUIInputTextView) {
                return sv
            }
            for sub in view.subviews {
                if let hit = findTimelineScrollView(in: sub) { return hit }
            }
            return nil
        }

        // Case A: Short conversation (1 sent message) MUST stay at top (y = 0) and NEVER turn blank!
        let shortCtrl = AgentSessionController(nodeId: "host-1", sessionId: "scroll-short")
        var shortSnap = try decodeSnapshot()
        shortSnap.items = []
        shortSnap.subagents = []
        shortSnap.pendingInteractions = []
        shortSnap.info.agent.status = "idle"
        shortCtrl.state.apply(snapshot: shortSnap)

        let panelA = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panelA.appearance = NSAppearance(named: .darkAqua)
        defer { panelA.close() }
        let hostA = NSHostingView(
            rootView: NyaAgentSurface(controller: shortCtrl, store: store, compactOverride: false, autoAttach: false)
                .frame(width: 900, height: 700)
                .preferredColorScheme(.dark)
        )
        panelA.contentView = hostA
        panelA.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 120_000_000)

        // Simulate sending a message (optimistic -> server echo -> assistant reply)
        shortCtrl.optimisticPromptId = "opt-1"
        shortCtrl.optimisticPromptText = "[Image #1] 看看这张图"
        shortCtrl.state.info?.agent.status = "working"
        try? await Task.sleep(nanoseconds: 150_000_000)
        panelA.layoutIfNeeded()
        hostA.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 80_000_000)

        let svA = try XCTUnwrap(findTimelineScrollView(in: hostA))
        let docA = try XCTUnwrap(svA.documentView)
        XCTAssertLessThanOrEqual(docA.frame.height, svA.contentView.bounds.height + 1)
        XCTAssertEqual(svA.contentView.bounds.origin.y, 0, accuracy: 1.0, "Short chat must NEVER scroll down into blank void!")

        // Case B: Long overflowing conversation (22 turns) MUST pin to EXACT 0.0px bottom after send & finish!
        let longCtrl = AgentSessionController(nodeId: "host-1", sessionId: "scroll-long")
        var longSnap = try decodeSnapshot()
        longSnap.subagents = []
        longSnap.pendingInteractions = []
        longSnap.info.agent.status = "done"
        var longItems: [AgentTimelineItem] = []
        for idx in 1...18 {
            let uMsg = AgentTimelineItem.MessagePayload(
                itemId: "u-\(idx)",
                nodeId: "root",
                role: .user,
                kind: .text,
                text: "Turn \(idx): explain module \(idx)",
                streaming: false,
                createdAt: Int64(1_700_000_000 + idx * 2)
            )
            let aMsg = AgentTimelineItem.MessagePayload(
                itemId: "a-\(idx)",
                nodeId: "root",
                role: .assistant,
                kind: .text,
                text: "Answer \(idx):\n\n- Point A for turn \(idx)\n- Point B for turn \(idx)\n- Point C for turn \(idx)",
                streaming: false,
                createdAt: Int64(1_700_000_001 + idx * 2)
            )
            longItems.append(.message(uMsg))
            longItems.append(.message(aMsg))
        }
        longSnap.items = longItems
        longCtrl.state.apply(snapshot: longSnap)

        let panelB = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panelB.appearance = NSAppearance(named: .darkAqua)
        defer { panelB.close() }
        let hostB = NSHostingView(
            rootView: NyaAgentSurface(controller: longCtrl, store: store, compactOverride: false, autoAttach: false)
                .frame(width: 900, height: 600)
                .preferredColorScheme(.dark)
        )
        panelB.contentView = hostB
        panelB.orderFrontRegardless()
        try? await Task.sleep(nanoseconds: 160_000_000)

        // Append new sent message + finished assistant response
        longCtrl.state.items.append(.message(.init(itemId: "u-final", nodeId: "root", role: .user, kind: .text, text: "Final question [Image #1]", streaming: false, createdAt: 1700001000)))
        longCtrl.state.items.append(.message(.init(itemId: "a-final", nodeId: "root", role: .assistant, kind: .text, text: "Final answer line 1\n\nFinal answer line 2\n\nFinal answer line 3", streaming: false, createdAt: 1700001001)))
        try? await Task.sleep(nanoseconds: 180_000_000)
        panelB.layoutIfNeeded()
        hostB.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let svB = try XCTUnwrap(findTimelineScrollView(in: hostB))
        let docB = try XCTUnwrap(svB.documentView)
        XCTAssertGreaterThan(docB.frame.height, svB.contentView.bounds.height, "Long chat must overflow viewport")
        let visibleB = svB.documentVisibleRect
        let distFromBottom: CGFloat = docB.isFlipped
            ? (docB.bounds.maxY - visibleB.maxY)
            : (visibleB.minY - docB.bounds.minY)
        XCTAssertLessThanOrEqual(abs(distFromBottom), 1.5, "Long chat must pin mathematically flush to 0.0px bottom, got \(distFromBottom)")
    }
    #endif

    @MainActor
    func testLinearSyntaxHighlighterPreservesCJKAndEmojiText() {
        let code = "// 中文注释 🚀\nlet greeting = \"你好…世界\"\nreturn 42"
        let highlighted = AgentRenderCache.shared.highlightedCode(
            code: code,
            language: "swift",
            isDark: true,
            fontSize: 12,
            isStreaming: true
        )
        XCTAssertEqual(String(highlighted.characters), code)
        XCTAssertGreaterThan(highlighted.runs.count, 2)
    }

    // MARK: - Preferences Persistence

    @MainActor
    func testSessionLaunchModeAndProviderPreferencesPersistence() {
        let prefs1 = AppPreferences()
        prefs1.defaultSessionLaunchMode = .nativeAgent
        prefs1.defaultAgentProvider = .codex

        let prefs2 = AppPreferences()
        XCTAssertEqual(prefs2.defaultSessionLaunchMode, .nativeAgent)
        XCTAssertEqual(prefs2.defaultAgentProvider, .codex)

        prefs2.defaultSessionLaunchMode = .tui
        prefs2.defaultAgentProvider = .claude

        let prefs3 = AppPreferences()
        XCTAssertEqual(prefs3.defaultSessionLaunchMode, .tui)
        XCTAssertEqual(prefs3.defaultAgentProvider, .claude)
    }

    // MARK: - SwiftUI High-Contrast TUI Surface Rendering Verification

    #if canImport(AppKit)
    @MainActor
    func testNyaAgentSurfaceRendersMacAndCompactLayoutsCleanly() async throws {
        _ = NSApplication.shared
        let store = FleetStore()
        let outDir = ProcessInfo.processInfo.environment["NYA_CAPTURE_AGENT_UI_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        func makeRichController(withPendingApproval: Bool, selectedNode: String = "root") throws -> AgentSessionController {
            let approvalJSON = withPendingApproval ? """
            [
              {
                "request_id": "req-xcode-1",
                "node_id": "root",
                "kind": "permission",
                "title": "Run xcodebuild",
                "detail": null,
                "tool_name": "Bash",
                "tool_input_json": "{\\"command\\":\\"xcodebuild -project NyaTerminal.xcodeproj -scheme NyaTerminalIOS build\\"}",
                "diff": null,
                "options": [
                  { "id": "once", "label": "Yes (allow once)", "description": "once", "style": "allow" },
                  { "id": "always", "label": "Always allow xcodebuild", "description": "session", "style": "default" },
                  { "id": "deny", "label": "No (deny)", "description": "deny", "style": "deny" }
                ],
                "questions": [],
                "created_at": 1700000050
              }
            ]
            """ : "[]"

            let richJSON = """
            {
              "info": {
                "session_id": "35f0f60d000000000000000001",
                "node_id": "mac-studio-m4",
                "provider": "agy",
                "title": "nyaterminal",
                "cwd": "/Users/lyn/Code/nyaterminal",
                "external_session_id": "35f0f60d-84a2-49b1",
                "agent": {
                  "status": "\(withPendingApproval ? "waiting" : "working")",
                  "agent_name": "Antigravity",
                  "summary": "Refactoring NyaAgentUI",
                  "updated_at": 1700000050,
                  "unread": false,
                  "blocked_kind": null,
                  "progress": 50
                },
                "capabilities": {
                  "supports_thinking": true,
                  "supports_subagents": true,
                  "supports_steer": true,
                  "supports_rewind": false,
                  "supports_context_breakdown": true,
                  "supports_quota": true,
                  "supports_images": true,
                  "supports_slash_commands": true,
                  "supports_session_resume": true
                },
                "current_model": "gemini-neon",
                "current_mode": "default",
                "active_subagents": 1,
                "pending_interactions": \(withPendingApproval ? 1 : 0),
                "context_used": 28400,
                "context_window": 1000000,
                "labels": {},
                "created_at": 1700000000,
                "last_activity_at": 1700000050,
                "epoch": 1
              },
              "seq": 20,
              "items": [
                {
                  "message": {
                    "item_id": "u1",
                    "node_id": "root",
                    "role": "user",
                    "kind": "text",
                    "text": "按方案 2 高对比 TUI 风格重构 NyaAgentUI，并针对 iOS 窄屏优化底部 Tasks/Agents 空间分配。",
                    "streaming": false,
                    "created_at": 1700000001
                  }
                },
                {
                  "message": {
                    "item_id": "th1",
                    "node_id": "root",
                    "role": "assistant",
                    "kind": "thinking",
                    "text": "1. 提升 Dark/Light 对比度与 1px 轨线清晰度。\\n2. 将 Tasks 与 Agents 固定在底部展开显示，iOS 窄屏提供 All/Tasks/Agents/收起 切换栏并在键盘或审批弹起时自动收起。",
                    "streaming": false,
                    "created_at": 1700000002
                  }
                },
                {
                  "tool_call": {
                    "call_id": "tc1",
                    "node_id": "root",
                    "name": "read_file",
                    "title": "Read Sources/NyaAgentUI/NyaAgentSurface.swift",
                    "category": "file_read",
                    "status": "completed",
                    "input_json": "{\\"path\\":\\"Sources/NyaAgentUI/NyaAgentSurface.swift\\"}",
                    "output": "line 1\\nline 2\\nline 3",
                    "diff": null,
                    "child_node_id": null,
                    "started_at": 1700000003,
                    "updated_at": 1700000004
                  }
                },
                {
                  "tool_call": {
                    "call_id": "tc2",
                    "node_id": "root",
                    "name": "edit_file",
                    "title": "Edit Sources/NyaAgentUI/AgentToolCardView.swift",
                    "category": "file_edit",
                    "status": "completed",
                    "input_json": "{\\"path\\":\\"Sources/NyaAgentUI/AgentToolCardView.swift\\"}",
                    "output": null,
                    "diff": {
                      "path": "Sources/NyaAgentUI/AgentToolCardView.swift",
                      "old_text": null,
                      "new_text": null,
                      "unified_diff": "@@ -22,5 +22,5 @@ AgentToolCardView\\n-VStack(spacing: 10) {\\n-  RoundedRectangle(12).fill(.material)\\n+VStack(spacing: 2) {\\n+  HStack(spacing: 6) { headerRow }\\n }"
                    },
                    "child_node_id": null,
                    "started_at": 1700000005,
                    "updated_at": 1700000007
                  }
                },
                {
                  "tool_call": {
                    "call_id": "tc3",
                    "node_id": "root",
                    "name": "invoke_subagent",
                    "title": "Codebase Researcher",
                    "category": "subagent",
                    "status": "completed",
                    "input_json": null,
                    "output": null,
                    "diff": null,
                    "child_node_id": "sub-1",
                    "started_at": 1700000008,
                    "updated_at": 1700000010
                  }
                },
                {
                  "tool_call": {
                    "call_id": "tc4",
                    "node_id": "root",
                    "name": "invoke_subagent",
                    "title": "Test Verifier",
                    "category": "subagent",
                    "status": "running",
                    "input_json": null,
                    "output": null,
                    "diff": null,
                    "child_node_id": "sub-2",
                    "started_at": 1700000011,
                    "updated_at": 1700000012
                  }
                },
                {
                  "message": {
                    "item_id": "a1",
                    "node_id": "root",
                    "role": "assistant",
                    "kind": "text",
                    "text": "## 重构进度\\n\\n已完成 `Sources/NyaAgentUI/AgentToolCardView.swift` 与 `Sources/NyaAgentUI/NyaAgentSurface.swift` 重构：\\n\\n- [x] 统一点击/键入聚焦到底部输入框（复刻 Claude Code 手感）\\n- [x] 流式原生 Markdown 渲染（GFM 表格 + 实时代码高亮）\\n\\n| 模块 | 渲染方式 | 帧耗时 |\\n| :--- | :---: | ---: |\\n| `AgentMarkdownView` | **流式原生 GFM** | 0.4ms |\\n| `AgentMacTextEditor` | TextKit 1 IME | 0.2ms |\\n\\n```swift\\nif isCompactViewport {\\n    AgentBottomDockView(compactMode: $compactDockMode)\\n}\\n```",
                    "streaming": false,
                    "created_at": 1700000015
                  }
                },
                {
                  "plan": {
                    "item_id": "p1",
                    "node_id": "root",
                    "entries": [
                      { "content": "提升高对比 TUI 配色与 1px 轨线清晰度", "status": "completed", "priority": null },
                      { "content": "压缩工具行为 1 行紧凑结构 + 内联红绿 Diff", "status": "completed", "priority": null },
                      { "content": "优化 iOS 窄屏底部 Tasks/Agents 空间分配与触控体验", "status": "in_progress", "priority": "high" },
                      { "content": "验证 macOS & iOS 双端构建与视觉截图", "status": "pending", "priority": null }
                    ],
                    "updated_at": 1700000016
                  }
                },
                {
                  "message": {
                    "item_id": "s2-u",
                    "node_id": "sub-2",
                    "role": "user",
                    "kind": "text",
                    "text": "运行 AgentSessionTests 验证双端回归。",
                    "streaming": false,
                    "created_at": 1700000012
                  }
                },
                {
                  "tool_call": {
                    "call_id": "s2-t1",
                    "node_id": "sub-2",
                    "name": "run_command",
                    "title": "swift test --filter AgentSessionTests",
                    "category": "shell",
                    "status": "running",
                    "input_json": "{\\"command\\":\\"swift test --filter AgentSessionTests\\"}",
                    "output": "✓ testDecodeRustShapedSnapshotJSON\\n✓ testViewStateIncrementalFolding\\n◌ testNyaAgentSurfaceRendersCleanly…",
                    "diff": null,
                    "child_node_id": null,
                    "started_at": 1700000013,
                    "updated_at": 1700000014
                  }
                }
              ],
              "subagents": [
                {
                  "node_id": "sub-1",
                  "parent_node_id": "root",
                  "role": "Codebase Researcher",
                  "agent_type": "research",
                  "title": "Audit views",
                  "status": "completed",
                  "summary": "Audited 12 views in NyaAgentUI",
                  "tool_uses": 3,
                  "usage": { "input_tokens": 3500, "output_tokens": 700, "cached_read_tokens": 1200, "cached_write_tokens": 0, "reasoning_tokens": 0, "total_tokens": 4200 },
                  "started_at": 1700000008,
                  "updated_at": 1700000010
                },
                {
                  "node_id": "sub-2",
                  "parent_node_id": "root",
                  "role": "Test Verifier",
                  "agent_type": "self",
                  "title": "Run swift test",
                  "status": "running",
                  "summary": "running swift test…",
                  "tool_uses": 2,
                  "usage": { "input_tokens": 5000, "output_tokens": 1100, "cached_read_tokens": 2000, "cached_write_tokens": 0, "reasoning_tokens": 0, "total_tokens": 6100 },
                  "started_at": 1700000011,
                  "updated_at": 1700000014
                }
              ],
              "pending_interactions": \(approvalJSON),
              "config_options": [
                {
                  "id": "model",
                  "name": "Model",
                  "category": "model",
                  "current_value": "gemini-neon",
                  "options": [
                    { "value": "gemini-neon", "name": "neon", "description": "Fast flagship" },
                    { "value": "gemini-helium", "name": "helium", "description": "Balanced" }
                  ]
                },
                {
                  "id": "effort",
                  "name": "Effort",
                  "category": "effort",
                  "current_value": "high",
                  "options": [
                    { "value": "low", "name": "low", "description": null },
                    { "value": "high", "name": "high", "description": null }
                  ]
                },
                {
                  "id": "mode",
                  "name": "Mode",
                  "category": "mode",
                  "current_value": "default",
                  "options": [
                    { "value": "default", "name": "default", "description": null },
                    { "value": "auto", "name": "auto", "description": null }
                  ]
                }
              ],
              "commands": [
                { "name": "compact", "description": "Compact context window", "argument_hint": null },
                { "name": "review", "description": "Review current git diff", "argument_hint": null }
              ],
              "usage": {
                "context_used": 28400,
                "context_window": 1000000,
                "last_turn": { "input_tokens": 12000, "output_tokens": 1200, "cached_read_tokens": 8000, "cached_write_tokens": 0, "reasoning_tokens": 400, "total_tokens": 13200 },
                "cumulative": { "input_tokens": 48000, "output_tokens": 3800, "cached_read_tokens": 31000, "cached_write_tokens": 0, "reasoning_tokens": 900, "total_tokens": 51800 },
                "cost_usd": 0.042,
                "breakdown": [
                  { "category": "system", "tokens": 4200 },
                  { "category": "tools", "tokens": 9800 },
                  { "category": "conversation", "tokens": 14400 }
                ],
                "updated_at": 1700000050
              },
              "quota": {
                "buckets": [
                  { "id": "5h", "group": "Antigravity", "name": "Window", "window": "5h", "used_fraction": 0.38, "reset_time": "2026-12-29T16:40:00Z", "detail": null },
                  { "id": "7d", "group": "Antigravity", "name": "Weekly", "window": "7d", "used_fraction": 0.22, "reset_time": null, "detail": null }
                ],
                "credits_summary": "Pro · Active",
                "updated_at": 1700000050
              },
              "prompt_suggestions": []
            }
            """
            let snapshot = try decodeSnapshot(richJSON)
            let controller = AgentSessionController(nodeId: "mac-studio-m4", sessionId: "35f0f60d")
            controller.state.apply(snapshot: snapshot)
            controller.selectedNodeId = selectedNode
            return controller
        }

        func capture(
            name: String,
            width: CGFloat,
            height: CGFloat,
            isDark: Bool,
            surface: NyaAgentSurface
        ) async throws {
            let panel = NSPanel(
                contentRect: NSRect(x: 60, y: 60, width: width, height: height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            defer { panel.close() }

            let hosting = NSHostingView(
                rootView: surface
                    .frame(width: width, height: height)
                    .preferredColorScheme(isDark ? .dark : .light)
            )
            hosting.appearance = panel.appearance
            panel.contentView = hosting
            panel.orderFrontRegardless()

            try? await Task.sleep(nanoseconds: 140_000_000)
            panel.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 60_000_000)

            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)

            var distinct = Set<UInt32>()
            for y in stride(from: 0, to: rep.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 6) {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        let key = (UInt32(c.redComponent * 255) << 16)
                            | (UInt32(c.greenComponent * 255) << 8)
                            | UInt32(c.blueComponent * 255)
                        distinct.insert(key)
                    }
                }
            }
            XCTAssertGreaterThan(distinct.count, 16, "Expected rich rendered TUI pixels in \(name), got \(distinct.count)")

            if let outDir, let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: outDir.appendingPathComponent("\(name).png"))
            }
        }

        // 1. macOS Desktop Dark (main + Tasks + Agents expanded)
        try await capture(
            name: "macos-dark-main",
            width: 940,
            height: 740,
            isDark: true,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: false),
                store: store,
                compactOverride: false,
                autoAttach: false
            )
        )

        // 2. macOS Desktop Light
        try await capture(
            name: "macos-light-main",
            width: 940,
            height: 740,
            isDark: false,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: false),
                store: store,
                compactOverride: false,
                autoAttach: false
            )
        )

        // 3. macOS Desktop Dark with inline /usage + Permission Approval
        try await capture(
            name: "macos-dark-usage-approval",
            width: 940,
            height: 780,
            isDark: true,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: true),
                store: store,
                initialShowUsageDrawer: true,
                compactOverride: false,
                autoAttach: false
            )
        )

        // 4. iOS Compact 390px Dark (All Tasks/Agents dock)
        try await capture(
            name: "ios-compact-dark",
            width: 390,
            height: 780,
            isDark: true,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: false),
                store: store,
                initialCompactDockMode: .both,
                compactOverride: true,
                autoAttach: false
            )
        )

        // 5. iOS Compact 390px Dark with Approval (auto-collapsed bottom dock!)
        try await capture(
            name: "ios-compact-approval",
            width: 390,
            height: 780,
            isDark: true,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: true),
                store: store,
                initialCompactDockMode: .both,
                compactOverride: true,
                autoAttach: false
            )
        )

        // 6. Subagent Focused View (return breadcrumb)
        try await capture(
            name: "macos-dark-subagent",
            width: 940,
            height: 640,
            isDark: true,
            surface: NyaAgentSurface(
                controller: try makeRichController(withPendingApproval: false, selectedNode: "sub-2"),
                store: store,
                compactOverride: false,
                autoAttach: false
            )
        )

        // 7. macOS Desktop Dark with True Inline Pills Inside Input Box + Sent Image/File Pills in Dialogue!
        let attController = try makeRichController(withPendingApproval: false)
        // Synthesize a crisp 64×40 sample PNG thumbnail in memory for visual verification
        let sampleThumb: Data? = {
            let img = NSImage(size: NSSize(width: 64, height: 40))
            img.lockFocus()
            NSColor(srgbRed: 0x1E / 255.0, green: 0x29 / 255.0, blue: 0x3B / 255.0, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 64, height: 40).fill()
            NSColor(srgbRed: 0x38 / 255.0, green: 0xBD / 255.0, blue: 0xF8 / 255.0, alpha: 1).setFill()
            NSRect(x: 8, y: 10, width: 48, height: 8).fill()
            NSColor(srgbRed: 0xE0 / 255.0, green: 0x7A / 255.0, blue: 0x5F / 255.0, alpha: 1).setFill()
            NSRect(x: 8, y: 22, width: 32, height: 8).fill()
            img.unlockFocus()
            guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
            return rep.representation(using: .png, properties: [:])
        }()
        let fileTok = AgentComposerItem(kind: .file(
            path: "/Users/lyn/Code/nyaterminal/apple/Packages/NyaTerminalKit/Sources/NyaAgentUI/AgentComposerView.swift",
            displayName: "AgentComposerView.swift",
            sizeBytes: 28_400,
            isDirectory: false
        ))
        let imgTok = AgentComposerItem(kind: .image(
            path: "/tmp/nyaterminal-drops/screenshot.png",
            displayName: "Image #1",
            mimeType: "image/png",
            localPreviewPath: nil,
            thumbnailData: sampleThumb,
            pixelWidth: 1440,
            pixelHeight: 900,
            sizeBytes: 184_320
        ))
        let pasteTok = AgentComposerItem(kind: .pastedText(
            index: 1,
            content: (1...14).map { "frame #\($0): NyaAgentUI.AgentComposerView.body" }.joined(separator: "\n")
        ))
        // Record a sent user message containing image + file so we visually verify sent pills in dialogue!
        let sentImg = AgentComposerItem(kind: .image(
            path: "/tmp/nyaterminal-drops/screenshot.png",
            displayName: "Image #1",
            mimeType: "image/png",
            localPreviewPath: nil,
            thumbnailData: sampleThumb,
            pixelWidth: 1440,
            pixelHeight: 900,
            sizeBytes: 184_320
        ))
        let sentFile = AgentComposerItem(kind: .file(
            path: "/Users/lyn/Code/nyaterminal/apple/Packages/NyaTerminalKit/Sources/NyaAgentUI/AgentTimelineView.swift",
            displayName: "AgentTimelineView.swift",
            sizeBytes: 31_200,
            isDirectory: false
        ))
        let sentText = "对比 [Image #1] 和 @AgentTimelineView.swift 的布局差异"
        attController.sentPromptRecords.append(AgentSentPromptRecord(
            sentPromptText: sentText,
            displayText: sentText,
            items: [sentImg, sentFile]
        ))
        attController.state.items.append(.message(.init(
            itemId: "u-sent-att",
            nodeId: "root",
            role: .user,
            kind: .text,
            text: sentText,
            streaming: false,
            createdAt: 1700000090
        )))

        // Stage inline tokens directly inside the composer text flow!
        attController.inlineTokens[imgTok.id] = imgTok
        attController.inlineTokens[fileTok.id] = fileTok
        attController.inlineTokens[pasteTok.id] = pasteTok
        attController.draftText = "帮我看看 \(AgentInlineDraftCodec.sentinel(for: imgTok.id)) 和 \(AgentInlineDraftCodec.sentinel(for: fileTok.id)) 里的 \(AgentInlineDraftCodec.sentinel(for: pasteTok.id))"
        attController.inlineTokensRevision &+= 1
        try await capture(
            name: "macos-dark-attachments",
            width: 940,
            height: 740,
            isDark: true,
            surface: NyaAgentSurface(
                controller: attController,
                store: store,
                compactOverride: false,
                autoAttach: false
            )
        )
    }
    #endif
}
