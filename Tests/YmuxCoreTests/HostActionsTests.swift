import XCTest
@testable import YmuxCore
import YmuxProtocol

/// The host API's goal actions added for the phone (#261): `goal.setStatus` (Mark as
/// Done and Reopen) and images attached to replies, over the wire and through
/// `HostClient`, including retries after a lost response.
@MainActor final class HostActionsTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    /// Pipes stay alive for the whole test: a connection's ends hold their pipe weakly.
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let lead: Session; let goal: Goal }
    private func fixture() throws -> Setup {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-actions-" + UUID().uuidString)
        roots.append(root)
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Launch", "project_ids": [project.path], "human_actions": ["Book Friday"]])
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), lead: lead, goal: goal)
    }
    private func connected(_ s: Setup, pipe: MemoryPipe = MemoryPipe(), timeout: TimeInterval = 5, restoring: HostClient.Snapshot? = nil) async throws -> HostClient {
        pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = restoring.map { HostClient(restoring: $0, timeout: timeout) } ?? HostClient(timeout: timeout)
        try await client.connect(pipe.client)
        return client
    }
    private func id() -> String { UUID().uuidString }
    private func status(_ s: Setup, _ goalID: String? = nil) -> String? { s.c.state.goals?.first { $0.id == (goalID ?? s.goal.id) }?.status }

    /// A 2×3 PNG, built here so the test needs no image library (it runs on Linux too).
    private static func png(width: UInt32 = 2, height: UInt32 = 3) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13]) + Data("IHDR".utf8)
        for value in [width, height] { data += withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        return data + Data([8, 6, 0, 0, 0, 0, 0, 0, 0]) + Data("rest of a picture".utf8)
    }
    /// The attachment files a discussion entry links, read back from the goal's folder.
    private func files(_ s: Setup, in body: String) throws -> [Data] {
        let directory = try s.c.goalLedgerAttachmentDirectory(s.goal.id)
        return try LedgerMarkdown.attachmentTargets(in: body).map { try Data(contentsOf: directory.appendingPathComponent($0)) }
    }
    private func storedPNGs(_ s: Setup) throws -> Int {
        let folder = try s.c.goalLedgerAttachmentDirectory(s.goal.id).appendingPathComponent("assets/" + s.goal.id)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png") }.count
    }

    // MARK: Features

    func testHelloListsWhatTheHostSupportsAndAnOlderHelloDecodes() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let greeting = await client.hello
        let hello = try XCTUnwrap(greeting)
        // No `terminals`: this host's agents aren't on its own pseudo-terminals (the Mac's case).
        XCTAssertEqual(Set(hello.features ?? []), ["apps", "goal.actionChoices", "triggers", "trigger.env", "goal.groups", "goal.setStatus", "attachments", "attachments.files", "goal.attachment", "artifactFiles", "linkedFiles", "review", "scheduledGoals", "goal.stopAgents", "goal.runningAgents", "modelSettings", "goal.create.workState", "goal.sideGoals", "goal.background", "goal.background.activity", "goal.background.dismiss", "managerDiscussion", "quickChat.conversations", "manager.conversations", "review.edit", "review.source.workingTree", "review.pullRequest", "projects.archived", "review.sidebar", "artifacts.finished", "artifacts.edit", "artifacts.apps", "goal.freshLead", "goal.freshLeadThreshold", "review.names", "review.hide", "review.reorder", "manager.attachments", "harness.pi", "harness.agy", "harness.agy.acp", "attention.nativeApprovals", "usage.limits", "models.refresh", "session.prompt", "session.timeline", "session.panel", "session.feed.reload", "session.inspect", "review.post", "review.presence", "review.availability"])
        let canSetStatus = await client.supports(.goalSetStatus), canAttach = await client.supports(.attachments)
        XCTAssertTrue(canSetStatus && canAttach)
        // A host from before features sends no such field: the client offers neither.
        let old = #"{"protocol":1,"hostName":"studio","ymuxVersion":"0.184.0","hostID":"h","instanceID":"i","revision":0}"#
        let decoded = try HostJSON.decoder().decode(HostAPI.HelloResult.self, from: Data(old.utf8))
        XCTAssertNil(decoded.features); XCTAssertFalse(decoded.supports(.goalSetStatus)); XCTAssertFalse(decoded.supports(.attachments))
        XCTAssertFalse(decoded.supports(.goalAttachment), "an older host: the phone shows images as text, as before")
        // And a reply without attachments looks exactly as it did, so an older host reads it.
        let line = String(decoding: try HostJSON.encoder().encode(HostAPI.Reply(goalID: "g", text: "t", requestID: "r")), as: UTF8.self)
        XCTAssertEqual(line, #"{"goalID":"g","requestID":"r","text":"t"}"#)
    }

    /// Protocol 2 (the Mac's remote host) added its own `goal.setStatus`; the phone's is the
    /// same method, so it's on version 1 too. The rest of version 2 stays version 2's, and a
    /// v2 hello lists the features as well.
    func testSetStatusAndAttachmentsAreVersion1AndV2HelloListsFeatures() async throws {
        XCTAssertEqual(HostAPI.Method.goalSetStatus.version, 1); XCTAssertEqual(HostAPI.Method.goalAttachment.version, 1)
        XCTAssertEqual(HostAPI.Method.reviewAvailability.version, 1); XCTAssertEqual(HostAPI.Method.attentionAnswer.version, 1)
        XCTAssertEqual(HostAPI.Method.allCases.filter { $0.version == 2 }, [.quickChatHistory, .sessionInspect, .sessionFeed, .sessionInterrupt, .sessionSetPanel, .goalEditAppArtifact, .goalPinArtifact, .goalRemoveArtifact, .goalUndoArtifactRemoval, .workspaceGet, .goalSetStarred, .terminalAttach, .terminalInput, .terminalResize, .terminalDetach, .reviewPullRequest, .reviewSource, .reviewMedia, .reviewComment, .reviewReply, .reviewSendKept, .reviewRequestUpdate, .reviewSet, .reviewEdit, .reviewReorder, .reviewPostPlan, .reviewPost, .reviewProofread, .reviewPresence, .settingsSetUsageLimits, .settingsSetModels, .settingsSetFreshLeadThreshold, .terminalSetAppearance,
                                                                                    .movePreflight, .moveProbe, .moveBegin, .moveStatus, .moveDecide, .moveRead, .moveCommit, .moveOffer, .moveWrite, .moveImport, .moveActivate, .moveCancel,
                                                                                    .localTaskList, .localTaskClaim, .localTaskComplete, .localTaskDecline, .localTaskCancel, .goalAllowDeniedCall])
        let s = try fixture()
        let v2 = MemoryPipe(); pipes.append(v2)
        s.service.serve(v2.host, caller: .human(via: "test"))
        let mac = HostClient(timeout: 5)
        try await mac.connect(v2.client, client: "ymux Mac", protocols: [2, 1])
        let macHello = await mac.hello
        XCTAssertEqual(macHello?.protocol, 2)
        // Not terminals (a Mac's are Ghostty surfaces) nor host.restart (only the Mac app sets a restarter, #289),
        // nor goal.move (only ymuxd takes part in moves, #307), nor goal.localTasks (only ymuxd's leads ask a Mac, #313),
        // nor goal.deniedCalls (a Mac's own window allows its goals' denied calls, #477).
        XCTAssertEqual(Set(macHello?.features ?? []), Set(HostAPI.features).subtracting(["terminals", "terminal.appearance", "host.restart", "goal.move", "goal.localTasks", "goal.deniedCalls"]))
        // On version 1: setStatus works, setStarred doesn't.
        let raw = MemoryPipe(); pipes.append(raw); s.service.serve(raw.host, caller: .human(via: "test"))
        func call(_ id: String, _ line: String) async throws -> [String: Any] {
            raw.client.send(line)
            while let reply = await raw.client.receive() {
                let message = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
                if message["id"] as? String == id { return message }
            }
            XCTFail("closed"); return [:]
        }
        _ = try await call("1", #"{"id":"1","method":"hello","params":{"protocols":[1]}}"#)
        let done = try await call("2", #"{"id":"2","method":"goal.setStatus","params":{"goalID":"\#(s.goal.id)","status":"done","requestID":"\#(id())"}}"#)
        XCTAssertEqual((done["result"] as? [String: Any])?["outcome"] as? String, "updated", "\(done)")
        XCTAssertEqual(status(s), "done")
        let star = try await call("3", #"{"id":"3","method":"goal.setStarred","params":{"goalID":"\#(s.goal.id)","starred":true,"requestID":"\#(id())"}}"#)
        XCTAssertEqual((star["error"] as? [String: Any])?["code"] as? String, "unknown_method")
    }

    // MARK: Mark as Done

    func testMarkDoneAndReopenTakeTheMacsPathOverTheWire() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let done = id()
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "done", requestID: done)))
        guard case .done(let result)? = await client.outcomes[done] else { return XCTFail("no outcome") }
        XCTAssertEqual(result.outcome, "updated"); XCTAssertFalse(result.duplicate)
        XCTAssertEqual(status(s), "done")
        XCTAssertNotNil(s.c.state.goals?.first { $0.id == s.goal.id }?.completedAt)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Marked the goal complete." }.count, 1, "the discussion says so, as when the Mac marks it")
        // The phone's cache follows from events, as for any other change.
        let deadline = Date().addingTimeInterval(5)
        while await client.goals[s.goal.id]?.status != "done", Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let summary = await client.goals[s.goal.id]
        XCTAssertEqual(summary?.status, "done")

        let reopen = id()
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "active", requestID: reopen)))
        XCTAssertEqual(status(s), "active")
        XCTAssertNil(s.c.state.goals?.first { $0.id == s.goal.id }?.completedAt)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Reopened or resumed the goal." }.count, 1)
    }

    func testMarkDoneIsRefusedWithTheMacsReasonAndChangesNothing() async throws {
        let s = try fixture()
        let child = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Unfinished part", "parent_goal_id": s.goal.id])
        let client = try await connected(s)
        let request = id()
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "done", requestID: request)))
        guard case .failed(let failure)? = await client.outcomes[request] else { return XCTFail("not refused") }
        XCTAssertEqual(failure.code, "rejected")
        XCTAssertTrue(failure.message.contains("unfinished subgoals") && failure.message.contains(child.title), failure.message)
        XCTAssertEqual(status(s), "active")

        for (status, code) in [("finished", "rejected"), ("snoozed", "rejected")] {
            let bad = id()
            await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: status, requestID: bad)))
            guard case .failed(let f)? = await client.outcomes[bad] else { return XCTFail("\(status) accepted") }
            XCTAssertEqual(f.code, code, status)
        }
        let missing = id()
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: "nope", status: "done", requestID: missing)))
        guard case .failed(let gone)? = await client.outcomes[missing] else { return XCTFail() }
        XCTAssertEqual(gone.code, "not_found")
        XCTAssertThrowsError(try s.service.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "done", requestID: "x"))) {
            XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "bad_request", "a request ID is a UUID")
        }
    }

    func testMarkDoneRetriedAfterALostResponseMarksItOnce() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(toClient: { line, _ in line.contains("\"outcome\":\"updated\"") && line.contains("\"duplicate\":false") ? .drop : .deliver })
        let client = try await connected(s, pipe: pipe, timeout: 0.5)
        let request = id()
        await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "done", requestID: request)))
        guard case .done(let result)? = await client.outcomes[request] else { return XCTFail("no outcome") }
        XCTAssertTrue(result.duplicate, "the resend found the goal already done")
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Marked the goal complete." }.count, 1)
    }

    func testSnoozeCarriesItsTime() throws {
        let s = try fixture()
        let until = Date().addingTimeInterval(86400)
        _ = try s.service.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "snoozed", until: until, requestID: id()))
        XCTAssertEqual(status(s), "snoozed")
        XCTAssertTrue(try s.service.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "snoozed", until: until, requestID: id())).duplicate)
        XCTAssertFalse(try s.service.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: "snoozed", until: until.addingTimeInterval(60), requestID: id())).duplicate)
    }

    /// A cache full of old outcomes drops those: whoever sent a command still waits to read its own.
    func testAFullCacheKeepsTheNewestOutcomes() async throws {
        let s = try fixture(), limit = 200, old = HostClient.Outcome.done(HostAPI.CommandResult(outcome: "updated", duplicate: false, goalID: s.goal.id))
        let saved = HostClient.Snapshot(hello: nil, goals: [:], details: [:], discussions: [:], watched: [], queue: [],
                                        outcomes: Dictionary(uniqueKeysWithValues: (0..<limit).map { _ in (id(), old) }), updatedAt: nil, projects: [], models: [])
        let client = try await connected(s, restoring: saved), sent = (0..<20).map { _ in id() }
        for (i, request) in sent.enumerated() { await client.send(.setStatus(HostAPI.GoalStatusChange(goalID: s.goal.id, status: i % 2 == 0 ? "done" : "active", requestID: request))) }
        let kept = await client.outcomes
        XCTAssertEqual(kept.count, limit); XCTAssertEqual(sent.filter { kept[$0] == nil }, [])
    }

    // MARK: Attachments

    func testARepliesImagesAreStoredLikeAPastedOneAndLinked() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let request = id(), first = Self.png(), second = Self.png(width: 40, height: 20)
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "  Screenshots of the bug  ", requestID: request,
                                                attachments: [.init(data: first), .init(data: second)])))
        let sent = await client.outcomes[request]
        guard case .done(let result)? = sent else { return XCTFail(String(describing: sent)) }
        XCTAssertEqual(result.outcome, "sent")
        let entry = try XCTUnwrap(s.c.goalLedger(s.goal.id).first { $0.id == request })
        let pattern = #"^Screenshots of the bug\n\n!\[Image\]\(assets/[0-9A-F-]+/[0-9A-F-]+\.png\)\n\n!\[Image\]\(assets/[0-9A-F-]+/[0-9A-F-]+\.png\)$"#
        XCTAssertNotNil(entry.body.range(of: pattern, options: .regularExpression), entry.body)
        XCTAssertTrue(entry.body.contains("assets/" + s.goal.id + "/"), "under the goal's own namespace, as the Mac's paste")
        XCTAssertEqual(try files(s, in: entry.body), [first, second], "the files hold exactly what the phone sent")
        // The lead's message is the same text, so it gets the links as for a Mac paste.
        XCTAssertEqual(s.c.state.supervisorUpdates?.last?.detail, entry.body)
        XCTAssertTrue(s.c.state.supervisorUpdates?.last?.isUserOrigin == true)
        // An image alone is a whole reply.
        let alone = id()
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "", requestID: alone, attachments: [.init(data: first)])))
        guard case .done? = await client.outcomes[alone] else { return XCTFail("image-only reply refused") }
        XCTAssertTrue(s.c.goalLedger(s.goal.id).first { $0.id == alone }?.body.hasPrefix("![Image](assets/") == true)
    }

    func testAnActionReplyCarriesImagesToo() throws {
        let s = try fixture()
        let request = id(), image = Self.png()
        let result = try s.service.replyToAction(HostAPI.ActionReply(goalID: s.goal.id, action: "Book Friday", text: "This one?", requestID: request, attachments: [.init(data: image)]))
        XCTAssertEqual(result.outcome, "replied")
        let entry = try XCTUnwrap(s.c.goalLedger(s.goal.id).first { $0.id == request })
        XCTAssertEqual(entry.quotedAction, "Book Friday")
        XCTAssertTrue(entry.body.hasPrefix("This one?\n\n![Image](assets/"), entry.body)
        XCTAssertEqual(try files(s, in: entry.body), [image])
        // The action has closed; a late reply with an image still arrives, quoting it.
        let late = id()
        XCTAssertEqual(try s.service.replyToAction(HostAPI.ActionReply(goalID: s.goal.id, action: "Book Friday", text: "", requestID: late, attachments: [.init(data: image)])).outcome, "sent_as_message")
        let body = try XCTUnwrap(s.c.goalLedger(s.goal.id).first { $0.id == late }?.body)
        XCTAssertTrue(body.contains("> Book Friday\n\n![Image](assets/"), body)
    }

    func testARetriedReplyStoresItsImagesOnce() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(toClient: { line, _ in line.contains("\"outcome\":\"sent\"") && line.contains("\"duplicate\":false") ? .drop : .deliver })
        let client = try await connected(s, pipe: pipe, timeout: 0.5)
        let request = id()
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "Once", requestID: request, attachments: [.init(data: Self.png())])))
        guard case .done(let result)? = await client.outcomes[request] else { return XCTFail("no outcome") }
        XCTAssertTrue(result.duplicate)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.id == request }.count, 1)
        XCTAssertEqual(try storedPNGs(s), 1, "the resend didn't store the image again")
    }

    func testNamedFilesTravelOverTheWireAndRetryOnlyStoresOnce() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(toClient: { line, _ in line.contains("\"outcome\":\"sent\"") && line.contains("\"duplicate\":false") ? .drop : .deliver })
        let client = try await connected(s, pipe: pipe, timeout: 0.5)
        let request = id(), payload = Data("named file content".utf8)
        let attachment = HostAPI.Attachment(type: "application/pdf", data: payload, filename: "../report (final).pdf")
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "", requestID: request, attachments: [attachment])))
        guard case .done(let result)? = await client.outcomes[request] else { return XCTFail("file reply refused") }
        XCTAssertTrue(result.duplicate)
        let entries = s.c.goalLedger(s.goal.id).filter { $0.id == request }
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertTrue(entry.body.hasPrefix("["), entry.body)
        XCTAssertFalse(entry.body.contains("(assets/../"))
        XCTAssertEqual(try files(s, in: entry.body), [payload])
        let directory = try s.c.goalLedgerAttachmentDirectory(s.goal.id)
        XCTAssertEqual(LedgerMarkdown.attachmentPaths(in: entry.body, directory: directory).count, 1)
        XCTAssertEqual(s.c.state.supervisorUpdates?.last?.detail, entry.body)
    }

    func testNamedFileBudgetsAndRejectedReplyRollBackFiles() throws {
        let s = try fixture()
        let huge = HostAPI.Attachment(type: "application/octet-stream", data: Data(repeating: 0, count: HostAPI.Attachment.maximumTotalBytes + 1), filename: "huge.bin")
        for attachments in [[huge], [.init(data: Data(), filename: "")], Array(repeating: .init(data: Data(), filename: "a"), count: 21)] {
            let request = id()
            XCTAssertThrowsError(try s.service.reply(.init(goalID: s.goal.id, text: "Keep", requestID: request, attachments: attachments)))
            XCTAssertFalse(s.c.goalLedger(s.goal.id).contains { $0.id == request })
        }
        // The total, not just individual files, is bounded across multiple files.
        let part = HostAPI.Attachment(data: Data(repeating: 0, count: 6 * 1024 * 1024), filename: "part.bin")
        XCTAssertThrowsError(try HostService.checkAttachments([part, part], allowingFiles: true))
        let edge = HostAPI.Attachment(data: Data(repeating: 0, count: HostAPI.Attachment.maximumTotalBytes), filename: "edge.bin")
        XCTAssertNoThrow(try HostService.checkAttachments([edge], allowingFiles: true))
        XCTAssertThrowsError(try HostService.checkAttachments([part]), "manager messages still require PNG")
        try s.c.setGoalStatus(s.goal.id, status: "done")
        XCTAssertThrowsError(try s.service.reply(.init(goalID: s.goal.id, text: "", requestID: id(), attachments: [.init(data: Data([1]), filename: "rollback.txt")])))
        let assets = try s.c.goalLedgerAttachmentDirectory(s.goal.id).appendingPathComponent("assets/" + s.goal.id)
        let remaining = (FileManager.default.enumerator(at: assets, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        XCTAssertTrue(remaining.isEmpty, "failed sends leave no uploaded files")
    }

    func testRefusedAttachmentsLeaveNoFilesAndNoEntry() throws {
        let s = try fixture()
        func refused(_ attachments: [HostAPI.Attachment], text: String = "x", goalID: String? = nil) throws -> HostAPI.Failure? {
            let request = id()
            do { _ = try s.service.reply(HostAPI.Reply(goalID: goalID ?? s.goal.id, text: text, requestID: request, attachments: attachments)) }
            catch let failure as HostAPI.Failure { XCTAssertNil(s.c.goalLedger(s.goal.id).first { $0.id == request }); return failure }
            catch { XCTAssertNil(s.c.goalLedger(s.goal.id).first { $0.id == request }); return HostAPI.Failure(.rejected, error.localizedDescription) }
            return nil
        }
        XCTAssertEqual(try refused([.init(data: Data("GIF89a not a png".utf8))])?.code, "rejected")
        XCTAssertEqual(try refused([.init(type: "image/gif", data: Self.png())])?.code, "bad_request")
        XCTAssertEqual(try refused([.init(data: Self.png(width: 12001, height: 2))])?.message, "Choose an image up to 12,000 pixels per side")
        XCTAssertEqual(try refused(Array(repeating: .init(data: Self.png()), count: 21))?.code, "bad_request")
        // A good image, then a bad one: neither is kept.
        XCTAssertNotNil(try refused([.init(data: Self.png()), .init(data: Data([1, 2, 3]))]))
        // The images are fine but the coordinator refuses the message (the goal is done): the stored files go again.
        try s.c.setGoalStatus(s.goal.id, status: "done")
        XCTAssertEqual(try refused([.init(data: Self.png())])?.code, "rejected")
        XCTAssertEqual(try storedPNGs(s), 0)
    }

    func testImagesTravelAsBase64OnTheWire() async throws {
        let s = try fixture()
        let pipe = MemoryPipe()
        s.service.serve(pipe.host, caller: .human(via: "test"))
        func call(_ line: String) async -> [String: Any]? {
            pipe.client.send(line)
            while let reply = await pipe.client.receive() {
                if let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any], object["id"] as? String == "2" { return object }
            }
            return nil
        }
        pipe.client.send(#"{"id":"1","method":"hello","params":{"protocols":[1]}}"#)
        _ = await pipe.client.receive()
        let request = id(), image = Self.png()
        let reply = await call(#"{"id":"2","method":"goal.reply","params":{"goalID":"\#(s.goal.id)","text":"Raw","requestID":"\#(request)","attachments":[{"type":"image/png","data":"\#(image.base64EncodedString())"}]}}"#)
        XCTAssertEqual((reply?["result"] as? [String: Any])?["outcome"] as? String, "sent", String(describing: reply))
        XCTAssertEqual(try files(s, in: s.c.goalLedger(s.goal.id).first { $0.id == request }?.body ?? ""), [image])
    }

    // MARK: Reading attachments

    /// A Mac paste: the PNG stored under the goal's namespace and posted in a message.
    private func paste(_ s: Setup, _ data: Data, namespace: String? = nil, text: String = "Look") throws -> String {
        let directory = try s.c.goalLedgerAttachmentDirectory(s.goal.id)
        let markdown = try LedgerAttachments.storePNG(data, directory: directory, namespace: namespace ?? s.goal.id)
        try s.c.sendGoalMessage(s.goal.id, text: text + "\n\n" + markdown)
        return try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: markdown).first)
    }
    private func readFails(_ s: Setup, _ path: String, goalID: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try s.service.attachment(HostAPI.AttachmentQuery(goalID: goalID ?? s.goal.id, path: path)), path, file: file, line: line) {
            XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "not_found", path, file: file, line: line)
        }
    }

    func testAMacPastedImageReadsBackWholeInChunks() async throws {
        let s = try fixture()
        // Bigger than one chunk, so the client has to read on.
        let big = Self.png() + Data(repeating: 7, count: HostAPI.AttachmentChunk.maximumLength * 2 + 123)
        let path = try paste(s, big)
        let client = try await connected(s)
        let read = try await client.attachment(goalID: s.goal.id, path: path)
        XCTAssertEqual(read, big)
        let first = try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: path))
        XCTAssertEqual(first.size, big.count); XCTAssertEqual(first.data.count, HostAPI.AttachmentChunk.maximumLength); XCTAssertEqual(first.type, "image/png")
        let tail = try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: path, offset: big.count - 10, length: 50))
        XCTAssertEqual(tail.data, big.suffix(10))
        XCTAssertThrowsError(try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: path, offset: big.count + 1))) { XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "bad_request") }
        XCTAssertThrowsError(try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: path, offset: -1))) { XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "bad_request") }
    }

    func testAPhonesImageAndANewGoalSheetsImageBothRead() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let request = id(), image = Self.png(width: 9, height: 9)
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "From the phone", requestID: request, attachments: [.init(data: image)])))
        let body = try XCTUnwrap(s.c.goalLedger(s.goal.id).first { $0.id == request }?.body)
        let phonePath = try XCTUnwrap(LedgerMarkdown.attachmentTargets(in: body).first)
        let phoneRead = try await client.attachment(goalID: s.goal.id, path: phonePath)
        XCTAssertEqual(phoneRead, image)
        // The New goal sheet stores its images under the draft's ID, not the goal's.
        let draftPath = try paste(s, Self.png(width: 5, height: 5), namespace: UUID().uuidString, text: "From the New goal sheet")
        XCTAssertFalse(draftPath.hasPrefix("assets/" + s.goal.id))
        XCTAssertEqual(try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: draftPath)).data, Self.png(width: 5, height: 5))
    }

    func testOnlyFilesTheGoalLinksSafelyCanBeRead() throws {
        let s = try fixture()
        let directory = try s.c.goalLedgerAttachmentDirectory(s.goal.id)
        let mine = try paste(s, Self.png())
        let secret = directory.appendingPathComponent("secret.png")
        try Data("not for phones".utf8).write(to: secret)
        let namespace = directory.appendingPathComponent("assets/" + s.goal.id)
        // A file in the goal's own folder that no message links.
        try Self.png().write(to: namespace.appendingPathComponent("unlinked.png"))
        // A link inside the folder that points out of it, and a linked folder.
        try FileManager.default.createSymbolicLink(at: namespace.appendingPathComponent("link.png"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: namespace.appendingPathComponent("dir"), withDestinationURL: directory)
        // Another goal's image.
        let other = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Other", "project_ids": s.goal.projectIDs])
        let theirs = try LedgerMarkdown.attachmentTargets(in: LedgerAttachments.storePNG(Self.png(), directory: s.c.goalLedgerAttachmentDirectory(other.id), namespace: other.id)).first!
        try s.c.sendGoalMessage(other.id, text: "![Image](\(theirs))")
        // The hostile paths are in this goal's discussion, so only the path checks stop them.
        let hostile = ["assets/\(s.goal.id)/../../secret.png", "assets/\(s.goal.id)/%2e%2e/%2e%2e/secret.png", "assets/\(s.goal.id)/link.png",
                       "assets/\(s.goal.id)/dir/secret.png", "assets/\(s.goal.id)\\..\\..\\secret.png", "assets/\(s.goal.id)/./x.png", "assets/\(s.goal.id)"]
        try s.c.sendGoalMessage(s.goal.id, text: hostile.map { "![x](\($0))" }.joined(separator: "\n"))
        for path in hostile { readFails(s, path) }
        readFails(s, "/etc/hosts"); readFails(s, secret.path); readFails(s, "secret.png")
        readFails(s, "assets/\(s.goal.id)/unlinked.png")
        readFails(s, theirs)
        XCTAssertNoThrow(try s.service.attachment(HostAPI.AttachmentQuery(goalID: other.id, path: theirs)), "their own goal can")
        readFails(s, mine, goalID: other.id)
        readFails(s, mine, goalID: "nope")
        XCTAssertNoThrow(try s.service.attachment(HostAPI.AttachmentQuery(goalID: s.goal.id, path: mine)))
        // An image whose message was deleted isn't shown any more.
        let entry = try XCTUnwrap(s.c.goalLedger(s.goal.id).last { $0.body.contains(mine) })
        try s.c.deleteGoalLedgerComment(s.goal.id, entryID: entry.id, expectedRevision: entry.revision ?? 0)
        readFails(s, mine)
    }

    func testLastActivityIsTheNewestDiscussionEntry() async throws {
        let s = try fixture()
        func listed() -> HostAPI.GoalSummary { s.service.goalsList().goals.first { $0.id == s.goal.id }! }
        let before = try XCTUnwrap(listed().lastActivityAt)
        XCTAssertEqual(before, s.c.goalLedger(s.goal.id).last?.createdAt)
        let client = try await connected(s)
        try await Task.sleep(nanoseconds: 20_000_000)
        try s.c.sendGoalMessage(s.goal.id, text: "Newer")
        let newest = try XCTUnwrap(s.c.goalLedger(s.goal.id).last?.createdAt)
        XCTAssertGreaterThan(newest, before)
        // Dates travel with milliseconds.
        func near(_ date: Date?) -> Bool { date.map { abs($0.timeIntervalSince(newest)) < 0.002 } ?? false }
        let deadline = Date().addingTimeInterval(5)
        while await !near(client.goals[s.goal.id]?.lastActivityAt), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let seen = await client.goals[s.goal.id]?.lastActivityAt
        XCTAssertTrue(near(seen), "a post moves the goal up on the phone, by event: \(String(describing: seen)) vs \(newest)")
    }
}
