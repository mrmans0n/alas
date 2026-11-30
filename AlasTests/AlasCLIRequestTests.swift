import Foundation
import Testing
@testable import Alas

struct AlasCLIRequestTests {
    @Test func decodeOpenRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt","/tmp/b.txt"]}"#

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: ["/tmp/a.txt", "/tmp/b.txt"])))
    }

    @Test(arguments: [
        ("/.alas-remote/mini/home/me/repo", "/home/me/repo/a.txt", "/.alas-remote/mini/home/me/repo/a.txt"),
        ("/Users/me/repo", "/Users/me/repo/a.txt", "/Users/me/repo/a.txt"),
    ])
    func virtualizesOpenPathsOnlyForRemoteCaller(anchor: String, path: String, expected: String) {
        let open = AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .open(paths: [path]))
        let openAt = AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .openAt(path: path, line: 3, endLine: nil))

        #expect(open.virtualizingPaths(like: anchor).command == .open(paths: [expected]))
        #expect(openAt.virtualizingPaths(like: anchor).command == .openAt(path: expected, line: 3, endLine: nil))
    }

    @Test func decodesOpenLineRangeRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"],"params":{"line":12,"end_line":15}}"#

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .openAt(path: "/tmp/a.txt", line: 12, endLine: 15))
    }

    @Test func decodesOpenSingleLineRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"],"params":{"line":12}}"#

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .openAt(path: "/tmp/a.txt", line: 12, endLine: nil))
    }

    @Test func rejectsInvalidOpenLineRanges() throws {
        let missingStart = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"],"params":{"end_line":15}}"#
        let reversed = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt"],"params":{"line":15,"end_line":12}}"#
        let multiple = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["/tmp/a.txt","/tmp/b.txt"],"params":{"line":12}}"#

        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(missingStart.utf8))
        }
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(reversed.utf8))
        }
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(multiple.utf8))
        }
    }

    @Test func decodesWorktreeListRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"list","session_id":"s1"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.list)))
    }

    @Test(arguments: [
        (#","mcp_transport":"stdio""#, MCPTransportKind?.some(.stdio)),
        (#","mcp_transport":"http""#, .http),
        (#","mcp_transport":"sse""#, nil),
        (#","mcp_transport":"bogus""#, nil),
        ("", nil),
    ])
    func decodesBuiltInMCPServerTransportTag(field: String, expected: MCPTransportKind?) throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"list","session_id":"s1"\#(field)}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.mcpServerTransport == expected)
    }

    @Test func decodesWorktreeSwitchRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"switch","session_id":"s1","target":"feature/review"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.switch(target: "feature/review"))))
    }

    @Test func decodesWorktreeNewRequestWithBase() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"new","session_id":"s1","branch":"feature/review","base":"main"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.new(branch: "feature/review", base: "main"))))
    }

    @Test func decodesWorktreeDeleteRequestWithFlags() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"delete","session_id":"s1","target":"feature/review","force":true,"keep_branch":true}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .worktree(.delete(target: "feature/review", force: true, keepBranch: true))))
    }

    @Test func decodesLocalReviewRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"review","session_id":"s1"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .review(.localChanges(worktree: nil))))
    }

    @Test func decodesProviderReviewRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"review","session_id":"s1","target":"123"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request == AlasCLIRequest(version: 1, sessionId: "s1", cwd: nil, command: .review(.target("123", worktree: nil))))
    }

    @Test func reviewDecodesWorktreeParam() throws {
        let json = #"{"v":1,"kind":"cli","command":"review","session_id":"s1","target":"main..HEAD","params":{"worktree":"feature-x"}}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .review(.target("main..HEAD", worktree: "feature-x")))
    }

    @Test func reviewLocalChangesDecodesWorktreeParam() throws {
        let json = #"{"v":1,"kind":"cli","command":"review","session_id":"s1","params":{"worktree":"feature-x"}}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .review(.localChanges(worktree: "feature-x")))
    }

    @Test func rejectsMissingWorktreeTarget() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"switch","session_id":"s1"}"#
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func rejectsNonCLIKind() throws {
        let json = #"{"v":1,"event":"busy","agent":"claude","session_id":"s1"}"#

        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func rejectsEmptyPathsForOpen() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":[]}"#

        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func rejectsRelativePathsForOpen() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","session_id":"s1","paths":["relative.txt"]}"#

        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func decodesOpenRequestByCwdWithoutSession() throws {
        let json = #"{"v":1,"kind":"cli","command":"open","cwd":"/repo","paths":["/repo/a.txt"]}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.sessionId == nil)
        #expect(request.cwd == "/repo")
        #expect(request.command == .open(paths: ["/repo/a.txt"]))
    }

    @Test func decodesNotifyRequestWithDefaults() throws {
        let json = #"{"v":1,"kind":"cli","command":"notify","session_id":"s1","params":{"body":"Done, take a look"}}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .notify(body: "Done, take a look", title: nil, level: .attention))
    }

    @Test func decodesNotifyRequestWithTitleAndInfoLevel() throws {
        let json = #"{"v":1,"kind":"cli","command":"notify","session_id":"s1","params":{"body":"Background task finished","title":"Done","level":"info"}}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .notify(body: "Background task finished", title: "Done", level: .info))
    }

    @Test func decodesSessionOrchestrationRequests() throws {
        let list = #"{"v":1,"kind":"cli","command":"session_list","session_id":"s1","future_transport_field":true,"params":{"future_param":true}}"#
        #expect(try AlasCLIRequest.decode(from: Data(list.utf8)).command == .sessionList)

        let agents = #"{"v":1,"kind":"cli","command":"agent_list","session_id":"s1","params":{}}"#
        #expect(try AlasCLIRequest.decode(from: Data(agents.utf8)).command == .agentList(worktree: nil))
        let scopedAgents = #"{"v":1,"kind":"cli","command":"agent_list","session_id":"s1","params":{"worktree":"feature"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(scopedAgents.utf8)).command == .agentList(worktree: "feature"))

        let current = #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(current.utf8)).command == .sessionNew(
            prompt: "Task", agentID: nil, worktree: .current
        ))

        let existing = #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","agent":"codex","model":"gpt-5.2","reasoning":"high","role":"reviewer","worktree":"feature"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(existing.utf8)).command == .sessionNew(
            prompt: "Task", agentID: "codex", worktree: .existing(worktreeID: "feature"),
            model: "gpt-5.2", reasoning: "high", role: "reviewer"
        ))

        let fresh = #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","new_worktree":{"branch":"child","base":"origin/main"}}}"#
        #expect(try AlasCLIRequest.decode(from: Data(fresh.utf8)).command == .sessionNew(
            prompt: "Task", agentID: nil, worktree: .new(branch: "child", base: "origin/main")
        ))

        let peerAgents = #"{"v":1,"kind":"cli","command":"agent_list","session_id":"s1","params":{"peer":"mini"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(peerAgents.utf8)).command == .agentList(worktree: nil, peer: "mini"))
        let remote = #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","peer":"mini","project":"alas","new_worktree":{"branch":"child"}}}"#
        #expect(try AlasCLIRequest.decode(from: Data(remote.utf8)).command == .sessionNew(
            prompt: "Task", agentID: nil, worktree: .new(branch: "child", base: nil), peer: "mini", project: "alas"
        ))

        let send = #"{"v":1,"kind":"cli","command":"session_send","session_id":"s1","params":{"session_id":"child","prompt":"Follow up"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(send.utf8)).command == .sessionSend(
            sessionID: "child", prompt: "Follow up"
        ))
    }

    @Test(arguments: [
        (#"{"session_id":"child"}"#, "session_read",
         ACPDelegatedSessionAction.read(.init(targetSessionId: "child"))),
        (#"{"session_id":"child","offset":0,"limit":5,"max_chars":300}"#, "session_read",
         .read(.init(targetSessionId: "child", offset: 0, limit: 5, maxChars: 300))),
        (#"{"query":" parser "}"#, "session_search", .search(.init(query: "parser"))),
        (#"{"session_ids":["a","b"],"timeout_ms":500}"#, "session_wait",
         .wait(.init(targetSessionIds: ["a", "b"], timeoutMillis: 500))),
        (#"{"session_ids":["a"]}"#, "session_wait", .wait(.init(targetSessionIds: ["a"]))),
        (#"{"session_id":"child"}"#, "session_interrupt", .interrupt(targetSessionId: "child")),
        (#"{"result":"Fixed."}"#, "session_report", .report(.init(result: "Fixed.", outcome: .done))),
        (#"{"result":"Blocked.","outcome":"failed"}"#, "session_report", .report(.init(result: "Blocked.", outcome: .failed))),
    ])
    func decodesSessionActionRequests(params: String, command: String, expected: ACPDelegatedSessionAction) throws {
        let json = #"{"v":1,"kind":"cli","command":"\#(command)","session_id":"s1","params":\#(params)}"#
        #expect(try AlasCLIRequest.decode(from: Data(json.utf8)).command == .sessionAction(expected))
    }

    @Test func decodesWorkspaceAutomationRequests() throws {
        let checkoutID = UUID()
        let memberID = UUID()

        let list = #"{"v":1,"kind":"cli","command":"workspace","subcommand":"list","cwd":"/repo"}"#
        #expect(try AlasCLIRequest.decode(from: Data(list.utf8)).command == .workspace(.list))

        let show = #"{"v":1,"kind":"cli","command":"workspace","subcommand":"show","cwd":"/repo","params":{"checkout_id":"\#(checkoutID.uuidString)"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(show.utf8)).command == .workspace(.show(checkoutID: checkoutID)))

        let switchRequest = #"{"v":1,"kind":"cli","command":"workspace","subcommand":"switch","cwd":"/repo","params":{"checkout_id":"\#(checkoutID.uuidString)"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(switchRequest.utf8)).command == .workspace(.switch(checkoutID: checkoutID)))

        let focus = #"{"v":1,"kind":"cli","command":"workspace","subcommand":"focus","cwd":"/repo","params":{"checkout_id":"\#(checkoutID.uuidString)","member_id":"\#(memberID.uuidString)"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(focus.utf8)).command == .workspace(.focus(checkoutID: checkoutID, memberID: memberID)))
    }

    @Test func rejectsInvalidSessionOrchestrationRequests() throws {
        for invalid in [
            #"{"v":1,"kind":"cli","command":"session_list","session_id":"s1"}"#,
            #"{"v":1,"kind":"cli","command":"agent_list","session_id":"s1"}"#,
            #"{"v":1,"kind":"cli","command":"agent_list","session_id":"s1","params":{"worktree":"  "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"   "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","agent":"  "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","model":" "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","reasoning":""}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","role":" "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","role":4}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","worktree":"  "}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","worktree":"feature","new_worktree":{"branch":"child"}}}"#,
            #"{"v":1,"kind":"cli","command":"session_new","session_id":"s1","params":{"prompt":"Task","new_worktree":{"branch":"  "}}}"#,
            #"{"v":1,"kind":"cli","command":"session_send","session_id":"s1","params":{"session_id":"child","prompt":3}}"#,
            #"{"v":1,"kind":"cli","command":"session_read","session_id":"s1","params":{"session_id":"child","offset":-1}}"#,
            #"{"v":1,"kind":"cli","command":"session_read","session_id":"s1","params":{"session_id":"child","limit":101}}"#,
            #"{"v":1,"kind":"cli","command":"session_read","session_id":"s1","params":{"session_id":"child","max_chars":0}}"#,
            #"{"v":1,"kind":"cli","command":"session_search","session_id":"s1","params":{"query":"  "}}"#,
            #"{"v":1,"kind":"cli","command":"session_wait","session_id":"s1","params":{"session_ids":[]}}"#,
            #"{"v":1,"kind":"cli","command":"session_wait","session_id":"s1","params":{"session_ids":[" "]}}"#,
            #"{"v":1,"kind":"cli","command":"session_wait","session_id":"s1","params":{"session_ids":["a"],"timeout_ms":20001}}"#,
            #"{"v":1,"kind":"cli","command":"session_interrupt","session_id":"s1","params":{}}"#,
            #"{"v":1,"kind":"cli","command":"session_report","session_id":"s1","params":{"result":" "}}"#,
            #"{"v":1,"kind":"cli","command":"session_report","session_id":"s1","params":{"result":"x","outcome":"maybe"}}"#,
        ] {
            #expect(throws: AlasCLIRequestError.malformed, "should reject: \(invalid)") {
                try AlasCLIRequest.decode(from: Data(invalid.utf8))
            }
        }
    }

    @Test func rejectsInvalidNotifyRequests() throws {
        for bad in [
            #"{"v":1,"kind":"cli","command":"notify","session_id":"s1"}"#,
            #"{"v":1,"kind":"cli","command":"notify","session_id":"s1","params":{"body":"   "}}"#,
            #"{"v":1,"kind":"cli","command":"notify","session_id":"s1","params":{"body":"Done","level":"urgent"}}"#,
        ] {
            #expect(throws: AlasCLIRequestError.self, "should reject: \(bad)") {
                try AlasCLIRequest.decode(from: Data(bad.utf8))
            }
        }
    }

    @Test func decodesResolveRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"resolve","cwd":"/repo"}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .resolve)
        #expect(request.cwd == "/repo")
    }

    @Test func rejectsRequestWithNeitherSessionNorCwd() throws {
        let json = #"{"v":1,"kind":"cli","command":"wt","subcommand":"list"}"#
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func rejectsRelativeCwd() throws {
        let json = #"{"v":1,"kind":"cli","command":"resolve","cwd":"repo"}"#
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    /// A directory name that legitimately ends in a space must round-trip
    /// unchanged rather than being silently trimmed to a different path. The
    /// Rust CLI already sends absolutized, non-trimmed paths, so trimming
    /// here would resolve the wrong directory without any error.
    @Test func preservesCwdWithTrailingSpaceRatherThanSilentlyTrimming() throws {
        let json = #"{"v":1,"kind":"cli","command":"resolve","cwd":"/repo dir "}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.cwd == "/repo dir ")
    }

    @Test func responseEncodesOKAndError() throws {
        let ok = String(data: try AlasCLIResponse.ok.encode(), encoding: .utf8) ?? ""
        let error = String(data: try AlasCLIResponse.error("No file.").encode(), encoding: .utf8) ?? ""
        let workspaceError = String(data: try AlasCLIResponse.errorWithExitCode("workspace_recovery_required: recover", 3).encode(), encoding: .utf8) ?? ""

        #expect(ok.contains(#""ok":true"#) || ok.contains(#""ok": true"#))
        #expect(error.contains(#""ok":false"#) || error.contains(#""ok": false"#))
        #expect(error.contains("No file."))
        #expect(error.contains("exit_code") == false)
        #expect(workspaceError.contains(#""exit_code":3"#) || workspaceError.contains(#""exit_code": 3"#))
    }

    @Test func encodesTextResponse() throws {
        let encoded = String(data: try AlasCLIResponse.text(["a", "b"]).encode(), encoding: .utf8) ?? ""
        #expect(encoded.contains(#""ok":true"#))
        #expect(encoded.contains(#""lines":["a","b"]"#))
    }

    @Test func decodesReviewCommentsWithAndWithoutParams() throws {
        let bare = #"{"v":1,"kind":"cli","command":"review_comments","session_id":"s1"}"#
        let bareRequest = try AlasCLIRequest.decode(from: Data(bare.utf8))
        #expect(bareRequest.command == .review(.comments(sessionID: nil, state: .active)))

        let full = #"{"v":1,"kind":"cli","command":"review_comments","session_id":"s1","params":{"session_id":"rsid","state":"all"}}"#
        let fullRequest = try AlasCLIRequest.decode(from: Data(full.utf8))
        #expect(fullRequest.command == .review(.comments(sessionID: "rsid", state: .all)))
    }

    @Test func rejectsUnknownReviewCommentsState() throws {
        let json = #"{"v":1,"kind":"cli","command":"review_comments","session_id":"s1","params":{"state":"bogus"}}"#
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func decodesReviewReplyAndResolve() throws {
        let reply = #"{"v":1,"kind":"cli","command":"review_reply","session_id":"s1","params":{"comment_id":"c1","body":"done"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(reply.utf8)).command == .review(.reply(commentID: "c1", body: "done")))

        let resolve = #"{"v":1,"kind":"cli","command":"review_resolve","session_id":"s1","params":{"comment_id":"c1"}}"#
        #expect(try AlasCLIRequest.decode(from: Data(resolve.utf8)).command == .review(.resolve(commentID: "c1", reply: nil, reopen: false)))

        let reopen = #"{"v":1,"kind":"cli","command":"review_resolve","session_id":"s1","params":{"comment_id":"c1","reply":"oops","reopen":true}}"#
        #expect(try AlasCLIRequest.decode(from: Data(reopen.utf8)).command == .review(.resolve(commentID: "c1", reply: "oops", reopen: true)))
    }

    @Test func reviewReplyRequiresParams() throws {
        let json = #"{"v":1,"kind":"cli","command":"review_reply","session_id":"s1"}"#
        #expect(throws: AlasCLIRequestError.self) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func decodesReviewCommentAdd() throws {
        let json = #"{"v":1,"kind":"cli","command":"review_comment_add","session_id":"s1","params":{"path":"a.swift","start_line":3,"end_line":5,"side":"new","body":"tighten"}}"#
        let request = try AlasCLIRequest.decode(from: Data(json.utf8))
        #expect(request.command == .review(.commentAdd(
            path: "a.swift", startLine: 3, endLine: 5, side: "new", body: "tighten", sessionID: nil
        )))
    }

    @Test func rejectsInvalidReviewCommentAdd() throws {
        for bad in [
            #"{"v":1,"kind":"cli","command":"review_comment_add","session_id":"s1","params":{"path":"a.swift","start_line":0,"body":"x"}}"#,
            #"{"v":1,"kind":"cli","command":"review_comment_add","session_id":"s1","params":{"path":"a.swift","start_line":5,"end_line":3,"body":"x"}}"#,
            #"{"v":1,"kind":"cli","command":"review_comment_add","session_id":"s1","params":{"path":"a.swift","start_line":3,"side":"sideways","body":"x"}}"#,
            #"{"v":1,"kind":"cli","command":"review_comment_add","session_id":"s1"}"#,
        ] {
            #expect(throws: AlasCLIRequestError.self, "should reject: \(bad)") {
                try AlasCLIRequest.decode(from: Data(bad.utf8))
            }
        }
    }

    @Test func decodesReviewFinishWithDefaultsAndVerdict() throws {
        let bare = #"{"v":1,"kind":"cli","command":"review_finish","session_id":"s1"}"#
        #expect(try AlasCLIRequest.decode(from: Data(bare.utf8)).command == .review(.finish(
            sessionID: nil, verdict: .comment, summary: ""
        )))

        let full = #"{"v":1,"kind":"cli","command":"review_finish","session_id":"s1","params":{"session_id":"rs1","verdict":"request_changes","summary":"Fix the race."}}"#
        #expect(try AlasCLIRequest.decode(from: Data(full.utf8)).command == .review(.finish(
            sessionID: "rs1", verdict: .requestChanges, summary: "Fix the race."
        )))
    }

    @Test func rejectsUnknownReviewFinishVerdict() throws {
        let json = #"{"v":1,"kind":"cli","command":"review_finish","session_id":"s1","params":{"verdict":"reject"}}"#
        #expect(throws: AlasCLIRequestError.malformed) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func decodeVisualShowRequest() throws {
        let json = #"{"v":1,"kind":"cli","command":"visual_show","session_id":"acp-1","cwd":"/wt","params":{"title":"Layouts","html":"<h2>Pick</h2>","question":{"prompt":"Which?","options":[{"id":"a","label":"One"},{"id":"b","label":"Two"}],"allow_multiple":true}}}"#

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .visualShow(
            title: "Layouts", html: "<h2>Pick</h2>",
            question: .init(prompt: "Which?", options: [.init(id: "a", label: "One"), .init(id: "b", label: "Two")], allowMultiple: true),
            presentation: nil
        ))
    }

    @Test(arguments: [
        (#""#, ACPVisualAid.Presentation?.none),
        (#","presentation":"embedded""#, .embedded),
        (#","presentation":"card""#, .card),
    ])
    func visualShowCarriesTheRequestedPresentation(extra: String, expected: ACPVisualAid.Presentation?) throws {
        let json = ##"{"v":1,"kind":"cli","command":"visual_show","session_id":"acp-1","params":{"title":"T","html":"<p>x</p>"\##(extra)}}"##

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .visualShow(title: "T", html: "<p>x</p>", question: nil, presentation: expected))
    }

    @Test("visual_show keeps the tool call id it names, unless it is empty", arguments: [
        (#","tool_call_id":"toolu_1""#, "toolu_1"),
        (#","tool_call_id":"""#, nil),
        ("", nil),
    ] as [(String, String?)])
    func visualShowCarriesItsToolCallId(extra: String, expected: String?) throws {
        let json = ##"{"v":1,"kind":"cli","command":"visual_show","session_id":"acp-1","params":{"title":"T","html":"<p>x</p>"\##(extra)}}"##

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .visualShow(
            title: "T", html: "<p>x</p>", question: nil, presentation: nil, toolCallId: expected))
    }

    @Test func visualShowTrimsTextFieldsButKeepsHTMLVerbatim() throws {
        let json = #"{"v":1,"kind":"cli","command":"visual_show","session_id":"acp-1","params":{"title":"  T \n","html":"\n <p>x</p> \n","question":{"prompt":" Q ","options":[{"id":"a","label":" One "},{"id":"b","label":"Two\n"}]}}}"#

        let request = try AlasCLIRequest.decode(from: Data(json.utf8))

        #expect(request.command == .visualShow(
            title: "T", html: "\n <p>x</p> \n",
            question: .init(prompt: "Q", options: [.init(id: "a", label: "One"), .init(id: "b", label: "Two")], allowMultiple: false),
            presentation: nil
        ))
    }

    @Test(arguments: [
        #""question":{"prompt":"Q","options":[{"id":"a","label":"One"}]}"#,
        #""presentation":"banner""#,
    ])
    func visualShowOutsideTheContractIsMalformed(extra: String) {
        let json = ##"{"v":1,"kind":"cli","command":"visual_show","session_id":"acp-1","params":{"title":"T","html":"<p>",\##(extra)}}"##
        #expect(throws: AlasCLIRequestError.malformed) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test(arguments: [
        (#"{"title":"fix: retry","body":"Why.","draft":true,"base":"release"}"#,
         PRCreateParams?.some(PRCreateParams(title: "fix: retry", body: "Why.", draft: true, base: "release"))),
        (#"{"title":" fix: retry ","body":"Why."}"#,
         PRCreateParams(title: "fix: retry", body: "Why.", draft: false, base: nil)),
        (#"{"title":"fix: retry","body":"Why.","base":"  "}"#,
         PRCreateParams(title: "fix: retry", body: "Why.", draft: false, base: nil)),
        (#"{"body":"Why."}"#, nil),
        (#"{"title":"   ","body":"Why."}"#, nil),
        (#"{"title":"fix: retry"}"#, nil),
        (#"{"title":"fix: retry","body":"Why.","draft":"yes"}"#, nil),
    ])
    func decodesPRCreate(params: String, expected: PRCreateParams?) throws {
        let json = #"{"v":1,"kind":"cli","command":"pr_create","session_id":"acp-1","cwd":"/wt","params":\#(params)}"#
        if let expected {
            #expect(try AlasCLIRequest.decode(from: Data(json.utf8)).command == .prCreate(expected))
        } else {
            #expect(throws: AlasCLIRequestError.malformed) {
                try AlasCLIRequest.decode(from: Data(json.utf8))
            }
        }
    }

    @Test(arguments: [
        ("pr_status", AlasCLIRequest.Command.prStatus),
        ("stack_ship", AlasCLIRequest.Command.stackShip),
    ])
    func decodesParameterlessShepherdCommands(command: String, expected: AlasCLIRequest.Command) throws {
        let json = #"{"v":1,"kind":"cli","command":"\#(command)","session_id":"acp-1","cwd":"/wt","params":{}}"#
        #expect(try AlasCLIRequest.decode(from: Data(json.utf8)).command == expected)
    }

    /// Pins the agent-facing `pr_status` keys from the spec, including the
    /// explicit nulls agents rely on.
    @Test(arguments: [
        (PRStatusWire(pullRequest: nil, shepherd: nil, review: nil), #"{"pull_request":null,"review":null,"shepherd":null}"#),
        (
            PRStatusWire(
                pullRequest: .init(
                    number: 2041,
                    url: "https://example.com/pr/2041",
                    state: "open",
                    draft: false,
                    headSha: "a3f9c1e",
                    mergeState: "blocked",
                    checks: .init(
                        passed: 10, failed: 1, pending: 1, skipped: 0,
                        failing: [.init(name: "unit-tests", workflow: "CI", url: nil)]
                    ),
                    threads: [.init(
                        id: "PRRT_1", path: "Auth/TokenRefresher.swift", line: 88, author: "maintainer",
                        trust: "trusted", body: "Back off.", url: nil
                    )],
                    missingRequiredReviewers: ["chatgpt-codex-connector"]
                ),
                shepherd: .init(
                    phase: "fixing", autoFix: true, autoMerge: false, fixAttempts: 1, maxFixAttempts: 3,
                    rulesSource: "repo_file", reviewBeforePush: true
                ),
                review: .init(
                    state: "awaiting_fix", round: 1, maxRounds: 3, reviewer: "codex/gpt-5.2", headSha: "a3f9c1e",
                    openFindings: 2, message: nil
                )
            ),
            #"{"pull_request":{"checks":{"failed":1,"failing":[{"name":"unit-tests","url":null,"workflow":"CI"}],"passed":10,"pending":1,"skipped":0},"draft":false,"head_sha":"a3f9c1e","merge_state":"blocked","missing_required_reviewers":["chatgpt-codex-connector"],"number":2041,"state":"open","threads":[{"author":"maintainer","body":"Back off.","id":"PRRT_1","line":88,"path":"Auth\/TokenRefresher.swift","trust":"trusted","url":null}],"url":"https:\/\/example.com\/pr\/2041"},"review":{"head_sha":"a3f9c1e","max_rounds":3,"message":null,"open_findings":2,"reviewer":"codex\/gpt-5.2","round":1,"state":"awaiting_fix"},"shepherd":{"auto_fix":true,"auto_merge":false,"fix_attempts":1,"max_fix_attempts":3,"phase":"fixing","review_before_push":true,"rules_source":"repo_file"}}"#
        ),
    ])
    func prStatusWireMatchesTheSpecKeys(status: PRStatusWire, expected: String) {
        #expect(ReviewCommentWireDTO.jsonLine(status) == expected)
    }

    /// `pr_create` pushes to the upstream's name, so only an upstream named like
    /// the branch survives; any other one would publish to someone else's branch.
    @MainActor
    @Test(arguments: [
        ("feature", "main", nil),
        ("feature", "smoke/base", nil),
        ("feature", "feature", "feature"),
        ("feature", nil, nil),
    ] as [(String, String?, String?)])
    func prCreateKeepsOnlyASameNamedUpstream(branch: String, upstream: String?, kept: String?) {
        #expect(AlasCoreContext.prCreateUpstreamToKeep(branch: branch, upstream: upstream) == kept)
    }

    /// An open request on a differently named upstream is adopted, not
    /// duplicated; an upstream that is the base is never searched.
    @MainActor
    @Test(arguments: [
        ("review-feature", ["feature", "review-feature"]),
        ("feature", ["feature"]),
        ("main", ["feature"]),
        (nil, ["feature"]),
    ] as [(String?, [String])])
    func prCreateLooksUpADifferentlyNamedUpstream(upstream: String?, expected: [String]) {
        let local = ReviewLoopLocalState(
            branchName: "feature", headSHA: "a3f9c1e", baseBranch: "main",
            hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1,
            hasUpstream: upstream != nil, upstreamRemoteName: upstream.map { _ in "origin" },
            upstreamBranchName: upstream, needsPush: true
        )
        #expect(AlasCoreContext.prCreateLookupBranches(local) == expected)
    }

    /// A remote branch with commits the worktree lacks blocks `pr_create`,
    /// unless that upstream is the base, which is never pushed or adopted.
    @MainActor
    @Test(arguments: [
        ("feature", 2, false, true),
        ("feature", 2, true, true),
        ("feature", 0, true, false),
        ("review-feature", 1, false, true),
        ("main", 3, false, false),
    ] as [(String, Int, Bool, Bool)])
    func prCreateRejectsAStaleUpstream(upstream: String, upstreamAhead: Int, needsPush: Bool, blocked: Bool) {
        let local = ReviewLoopLocalState(
            branchName: "feature", headSHA: "a3f9c1e", baseBranch: "main",
            hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1,
            hasUpstream: true, upstreamRemoteName: "origin", upstreamBranchName: upstream,
            upstreamAheadCommitCount: upstreamAhead, needsPush: needsPush
        )
        let blocker = AlasCoreContext.prCreateBranchBlocker(local, baseBranch: "main")
        #expect((blocker?.contains("has commits this worktree doesn't") ?? false) == blocked)
    }

    /// An open request on this branch gets the pending HEAD pushed first; one
    /// on a differently named upstream is never pushed to, so unpushed
    /// commits block instead of being silently left out.
    @MainActor
    @Test(arguments: [
        ("feature", CodeHostKind.github, true, AlasCoreContext.PRCreateAdoption.publishThenBind),
        ("feature", .github, false, .publishThenBind),
        ("review-feature", .github, false, .bind),
        ("review-feature", .github, true, .blocked(
            "feature tracks review-feature, which has open PR #42. Push your commits to review-feature "
                + "or stop tracking it (`git branch --unset-upstream`), then call pr_create again."
        )),
        ("review-feature", .gitlab, true, .blocked(
            "feature tracks review-feature, which has open MR !42. Push your commits to review-feature "
                + "or stop tracking it (`git branch --unset-upstream`), then call pr_create again."
        )),
    ] as [(String, CodeHostKind, Bool, AlasCoreContext.PRCreateAdoption)])
    func prCreatePublishesBeforeAdoptingAnOpenRequest(
        headRefName: String, kind: CodeHostKind, needsPush: Bool, expected: AlasCoreContext.PRCreateAdoption
    ) {
        let local = ReviewLoopLocalState(
            branchName: "feature", headSHA: "a3f9c1e", baseBranch: "main",
            hasWorkingTreeChanges: false, hasStagedChanges: false, aheadCommitCount: 1,
            hasUpstream: true, upstreamRemoteName: "origin",
            upstreamBranchName: "review-feature", needsPush: needsPush
        )
        #expect(AlasCoreContext.prCreateAdoption(headRefName: headRefName, number: 42, kind: kind, local: local) == expected)
    }

    private struct ProbeParams: Decodable, Equatable {
        var name: String
        var count: Int?
    }

    @Test func decodesTypedParamsEnvelope() throws {
        let json = #"{"v":1,"kind":"cli","command":"x","session_id":"s1","params":{"name":"a","count":2}}"#
        let params = try AlasCLIRequest.decodeParams(ProbeParams.self, from: Data(json.utf8))
        #expect(params == ProbeParams(name: "a", count: 2))
    }

    @Test func missingParamsIsNilForOptionalDecodeAndThrowsForRequired() throws {
        let json = #"{"v":1,"kind":"cli","command":"x","session_id":"s1"}"#
        #expect(try AlasCLIRequest.decodeParamsIfPresent(ProbeParams.self, from: Data(json.utf8)) == nil)
        #expect(throws: AlasCLIRequestError.malformed) {
            try AlasCLIRequest.decodeParams(ProbeParams.self, from: Data(json.utf8))
        }
    }

    @Test func mistypedParamsThrowsMalformed() throws {
        let json = #"{"v":1,"kind":"cli","command":"x","session_id":"s1","params":{"name":5}}"#
        #expect(throws: AlasCLIRequestError.malformed) {
            try AlasCLIRequest.decodeParamsIfPresent(ProbeParams.self, from: Data(json.utf8))
        }
    }

    @Test func decodeArtifactPublishRequest() throws {
        let full = #"{"v":1,"kind":"cli","command":"artifact_publish","session_id":"acp-1","params":{"path":" status.html ","title":" Migration ","note":"skips","tool_call_id":"t1"}}"#
        let bare = #"{"v":1,"kind":"cli","command":"artifact_publish","session_id":"acp-1","params":{"path":"status.html"}}"#

        #expect(try AlasCLIRequest.decode(from: Data(full.utf8)).command
            == .artifactPublish(path: "status.html", title: "Migration", note: "skips", toolCallId: "t1"))
        #expect(try AlasCLIRequest.decode(from: Data(bare.utf8)).command
            == .artifactPublish(path: "status.html", title: nil, note: nil, toolCallId: nil))
    }

    @Test("artifact_publish outside its contract is malformed", arguments: [
        #"{}"#,
        #"{"path":"  "}"#,
        #"{"path":"a.html","title":"\#(String(repeating: "é", count: 121))"}"#,
        #"{"path":"a.html","note":"\#(String(repeating: "é", count: 501))"}"#,
    ])
    func artifactPublishOutsideTheContractIsMalformed(params: String) throws {
        let json = #"{"v":1,"kind":"cli","command":"artifact_publish","session_id":"acp-1","params":\#(params)}"#

        #expect(throws: AlasCLIRequestError.malformed) {
            try AlasCLIRequest.decode(from: Data(json.utf8))
        }
    }

    @Test func artifactPublishDropsAnOverlongToolCallId() throws {
        let id = String(repeating: "x", count: 257)
        let json = #"{"v":1,"kind":"cli","command":"artifact_publish","session_id":"acp-1","params":{"path":"a.html","tool_call_id":"\#(id)"}}"#

        #expect(try AlasCLIRequest.decode(from: Data(json.utf8)).command
            == .artifactPublish(path: "a.html", title: nil, note: nil, toolCallId: nil))
    }
}
