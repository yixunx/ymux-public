import Foundation
import Network
import YmuxCore
import YmuxMac
import YmuxPairing
import YmuxPhone
import YmuxProtocol

extension Probe {
    /// `--phone-fixture [--port 47900] [--token T] [--perf] [--host IP] [--dns NAME]`: serves a disposable
    /// workspace to the iPhone app over the real phone listener, bound to 127.0.0.1
    /// with a fixed token, so the simulator can connect without anyone's data.
    /// `--perf` serves the perf probe's workspace instead of the small one.
    ///
    /// A plain-HTTP control port (`port + 1`) lets a test drive it:
    /// `/stop` and `/start` the listener (the host going offline and back),
    /// `/count?text=…` counts discussion entries with that text, `/quoted?text=…`
    /// gives the request that entry answers, `/post?text=…[&goal=title]`
    /// adds a lead's post to the first goal (or that one), `/request?goal=title&text=…` adds an
    /// open request to that goal, `/status?title=…` says a goal's
    /// status, `/images?title=…` counts its discussion's images and their files, `/runs?title=…`
    /// counts a scheduled goal's runs and the goals they made, `/manager?text=…` counts the goal manager's
    /// entries with that text (and all of them, and its clears), `/stopping?title=…` counts the goal's
    /// agents Stop Them Too is stopping, `/archived?name=…[&on=0|1]` says (or sets) whether a project
    /// is archived (#298), `/withhold?features=a,b` leaves features out of `hello`
    /// (an older Mac; empty to undo), `/installed?version=…` makes a version "installed" for
    /// `host.restart` (#289), whose restart the fixture acts out by stopping its listener and
    /// starting it again as that version (`/restarts` counts them; `/restart-stays-down?on=1`
    /// keeps the next one down until `/start`), `/triggers?on=1` adds script triggers waiting for
    /// approval (`PhoneFixtureTriggers`; `/trigger?id=…` and `/trigger-events?title=…` read what
    /// the phone decided), `/reset` starts over with a fresh workspace
    /// (`PhoneFixtureHost`, #299), `/quit` exits.
    @MainActor static func phoneFixture() async throws {
        func option(_ name: String) -> String? {
            let args = CommandLine.arguments
            return args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let port = option("--port").flatMap(Int.init) ?? 47900
        let token = option("--token") ?? "fixture-token-0123456789-abcdefghijklmnopqrstu"
        let perf = CommandLine.arguments.contains("--perf")
        let hosts = [option("--host") ?? "127.0.0.1"]
        // --host binds another address (a Tailscale IP, to test a real phone or the network path);
        // --dns puts a name in the link that the app tries first, as a real pairing does.
        let host = PhoneFixtureHost(world: try await PhoneFixtureWorld.make(perf: perf, hostID: nil), port: port, token: token, hosts: hosts)
        guard await host.serve(), var pairing = host.phone.pairing else {
            print("FAIL phone listener: \(host.phone.status)")
            await host.removeData()
            return
        }
        if let dns = option("--dns") { pairing.dnsName = dns }
        host.prepareSpare(perf: perf)
        print("NATIVE_DATA " + host.world.c.directory.path)
        print("PAIRING " + pairing.link.absoluteString)
        print("CONTROL http://127.0.0.1:\(port + 1)/")
        let control = try FixtureControl(port: UInt16(port + 1)) { path, query in
            if path == "/reset" { return await host.reset(perf: perf) }
            if path == "/review-link" { return await host.reviewLink(title: query["goal"] ?? "", delete: query["delete"] == "1") }
            if path == "/quit" { await host.removeData(); exit(0) }
            return await MainActor.run {
                let c = host.world.c, first = host.world.first, project = host.world.project
                let phone = host.phone, withheld = host.withheld, restarter = host.restarter
                switch path {
                case "/stop": phone.enabled = false; return "stopped"
                case "/start": phone.enabled = true; phone.service?.withheldFeatures = withheld.features; return "started"
                case "/count":
                    let text = query["text"] ?? ""
                    return String((c.state.goals ?? []).reduce(0) { $0 + ($1.ledgerEntries ?? []).filter { $0.body == text }.count })
                case "/quoted":
                    // The request the reply with that text answers, or "none". A reply with
                    // images has their links after its text.
                    let text = query["text"] ?? ""
                    let entry = (c.state.goals ?? []).lazy.compactMap { $0.ledgerEntries?.first { $0.body == text || $0.body.hasPrefix(text + "\n\n![") } }.first
                    return entry.map { $0.quotedAction ?? "none" } ?? "missing"
                case "/post":
                    // To the first goal, or to the one titled `goal`.
                    guard let goal = c.state.goals?.first(where: { goal in query["goal"].map { goal.title == $0 } ?? (goal.id == first.id) }) else { return "no goal" }
                    _ = try? c.updateGoal(managerID: goal.managerID, args: ["goal_id": goal.id, "expected_revision": goal.revision, "ledger_message": query["text"] ?? "A new post"])
                    return "posted"
                case "/request":
                    // A new open request on the goal titled `goal`, after its others.
                    guard let goal = c.state.goals?.first(where: { $0.title == query["goal"] }), let text = query["text"], !text.isEmpty else { return "no goal" }
                    _ = try? c.updateGoal(managerID: goal.managerID, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": goal.humanActions + [text]])
                    return c.state.goals?.first { $0.id == goal.id }?.humanActions.contains(text) == true ? "added" : "failed"
                // #478: the ID of the goal titled `title`, for links to it, and its renaming on the "Mac".
                case "/entry-id":
                    return c.state.goals?.first { $0.title == query["title"] }?.ledgerEntries?.last { $0.body == query["text"] }?.id ?? "no entry"
                case "/goal-id": return c.state.goals?.first { $0.title == query["title"] }?.id ?? "no goal"
                // A goal finished too long ago for `goals.list`, with that title; its ID.
                case "/old-goal":
                    var old = Goal(managerID: first.managerID, title: query["title"] ?? "Old")
                    old.status = "done"; old.completedAt = Date().addingTimeInterval(-90 * 86_400); old.completionEvidence = "Done long ago."
                    c.state.goals?.append(old)
                    for n in 1...20 { var newer = Goal(managerID: first.managerID, title: "Finished \(n)"); newer.status = "done"; newer.completedAt = Date().addingTimeInterval(-Double(n) * 3600); c.state.goals?.append(newer) }
                    return old.id
                case "/rename-goal":
                    guard let goal = c.state.goals?.first(where: { $0.title == query["title"] }), let to = query["to"] else { return "no goal" }
                    _ = try? c.updateGoal(managerID: goal.managerID, args: ["goal_id": goal.id, "expected_revision": goal.revision, "title": to])
                    return c.state.goals?.first { $0.id == goal.id }?.title ?? "failed"
                case "/status": return phoneFixtureStatus(c, title: query["title"] ?? "")
                // The sidebar group a goal is in (#373), by title, or "none".
                case "/group":
                    guard let goal = c.state.goals?.first(where: { $0.title == query["title"] }) else { return "no goal" }
                    return c.goalGroupID(ofKey: goal.id).flatMap { id in c.goalGroups.first { $0.id == id }?.name } ?? "none"
                // Renames a group on the "Mac", which the phone sees live.
                case "/rename-group":
                    guard let group = c.goalGroups.first(where: { $0.name == query["from"] }) else { return "no group" }
                    return (try? c.renameGoalGroup(group.id, to: query["to"] ?? "")) != nil ? "renamed" : "failed"
                case "/usage-limits":
                    if let on = query["on"] { c.setUsageLimits(on == "1") }
                    return c.usageLimits?.minimum.map(String.init) ?? "off"
                case "/pi":
                    let pi = [ModelCapability(provider: .pi, model: "google/gemini-fixture", name: "Gemini", efforts: ["low", "high"], defaultEffort: "low", isDefault: false),
                              ModelCapability(provider: .pi, model: "moonshotai/kimi-fixture", name: "Kimi", efforts: ["off", "low"], defaultEffort: "off", isDefault: false)]
                    c.state.settings.modelCatalog = (c.state.settings.modelCatalog ?? []).filter { $0.provider != .pi } + pi
                    c.state.settings.allowedModels = (c.state.settings.modelCatalog ?? []).flatMap(\.choices)
                    if query["manager"] == "1", let id = c.topManager?.id, let i = c.state.sessions.firstIndex(where: { $0.id == id }) { c.state.sessions[i].modelChoice = pi[1].choices[0] }
                    return "pi fixture"
                case "/goal-model":
                    guard let goal = c.state.goals?.first(where: { $0.title == query["title"] }) else { return "missing" }
                    return goal.ownerModelChoice?.id ?? "default"
                case "/quick-chat-approval":
                    guard let chat = c.view.quickChats.last else { return "missing" }
                    return (try? c.askFixtureCommand(chat.id, name: "quick-chat", command: "git log -5 --oneline")) != nil ? "added" : "failed"
                case "/quick-chat":
                    let chats = c.view.quickChats
                    let entries = chats.flatMap { c.view.discussionForQuickChat($0.id)?.entries ?? [] }
                    return "\(entries.filter { $0.body == query["text"] }.count) chats=\(chats.count) entries=\(entries.count)"
                case "/manager":
                    // The goal manager's discussion: how many entries have that text, and how often it was cleared.
                    let text = query["text"] ?? ""
                    return "\(c.managerDiscussion.filter { $0.body == text }.count) entries=\(c.managerDiscussion.count) clears=\(c.view.managerDiscussionClears)"
                case "/app":
                    // #356: the lead of the goal titled `goal` (or the first) posts the archive-review app.
                    guard let goal = c.state.goals?.first(where: { goal in query["goal"].map { goal.title == $0 } ?? (goal.id == first.id) }) else { return "no goal" }
                    // With `request` (#484), the app answers that new request.
                    return (try? phoneFixturePostApp(c, goal: goal, request: query["request"], artifacts: query["artifacts"] == "1")) ?? "failed"
                case "/requests": return phoneFixtureRequests(c, goalTitle: query["goal"] ?? "")
                case "/app-state":
                    // #356: the state the app saved on this Mac, and how many replies carry an app's result.
                    return phoneFixtureAppState(c, goalTitle: query["goal"], manager: query["manager"] == "1")
                case "/images": return phoneFixtureImages(c, title: query["title"] ?? "")
                case "/manager-images": return phoneFixtureManagerImages(c)
                case "/runs": return phoneFixtureRuns(c, title: query["title"] ?? "")
                case "/stopping": return phoneFixtureStopping(c, title: query["title"] ?? "")
                case "/archived":
                    // `/archived?name=…` says whether that project is archived (#298); `&on=0|1` sets it first.
                    guard let project = c.projects.first(where: { $0.name == query["name"] }) else { return "no project" }
                    if let on = query["on"] { try? c.setProjectArchived(project.id, archived: on == "1") }
                    return c.isProjectArchived(project.id) ? "archived" : "active"
                case "/choices":
                    // #400: a goal whose requests have fixed answers, added for the tests that need it.
                    if query["on"] == "1" { return (try? addPhoneChoicesGoal(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed" }
                    removePhoneChoicesGoal(c); return "removed"
                case "/last-reply":
                    // #400: the newest reply to a request on the goal titled `goal`, as the Mac saved it, or "none".
                    return phoneFixtureLastReply(c, goalTitle: query["goal"] ?? "")
                case "/needs-you-working":
                    // #293's goals, added for the test that needs them and removed after it.
                    if query["on"] == "1" { return (try? addPhoneNeedsYouWorkingGoals(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed" }
                    removePhoneNeedsYouWorkingGoals(c); return "removed"
                case "/turn":
                    // `/turn?session=…&on=0|1`: the session with that title ends its turn or starts one (#302).
                    guard let i = c.state.sessions.firstIndex(where: { $0.title == query["session"] }) else { return "no session" }
                    let on = query["on"] == "1"
                    c.state.sessions[i].activeTurn = on ? "fixture-turn" : nil; c.state.sessions[i].activity = on ? "Running" : "Idle"
                    return on ? "running" : "idle"
                case "/agents":
                    // #396's goal of agents in every state, added for the test that needs it and removed after it.
                    if query["on"] == "1" { return (try? PhoneFixtureAgents.add(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed" }
                    PhoneFixtureAgents.remove(c); try? c.persist(); return "removed"
                case "/agent-says": return PhoneFixtureAgents.says(c, id: query["id"] ?? UUID().uuidString, text: query["text"] ?? "", tool: query["tool"] == "1")
                case "/agent-asks": return PhoneFixtureAgents.asks(c, query["request"] ?? "")
                case "/prompts": return PhoneFixtureAgents.prompts(query["session"] ?? "")
                case "/approval-inbox":
                    return (try? PhoneFixtureRequests.addInbox(c, project: project)) != nil ? "added" : "failed"
                case "/approval-rules":
                    return (c.state.settings.agyApprovalRules ?? []).map(\.pattern).joined(separator: ",")
                case "/agent-requests":
                    if query["on"] == "1" { return (try? PhoneFixtureRequests.add(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed" }
                    PhoneFixtureRequests.remove(c); try? c.persist(); return "removed"
                case "/agent-answer": return PhoneFixtureRequests.answer(query["session"] ?? "", c)
                case "/background":
                    // #295's background goals, added for the test that needs them and removed after it.
                    if query["on"] == "1" { return (try? addPhoneBackgroundGoals(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed" }
                    removePhoneBackgroundGoals(c); try? c.persist(); return "removed"
                case "/triggers":
                    // Script triggers for the Triggers segment, added for the test that needs them.
                    return (try? PhoneFixtureTriggers.add(c, frontID: first.managerID, project: project)) != nil ? "added" : "failed"
                case "/trigger": return PhoneFixtureTriggers.status(c, id: query["id"] ?? "")
                case "/trigger-events": return PhoneFixtureTriggers.events(c, title: query["title"] ?? "")
                case "/trigger-waits": return PhoneFixtureTriggers.waits(c, id: query["id"] ?? "")
                case "/trigger-flow": return PhoneFixtureTriggers.flow(c, step: query["step"] ?? "state", frontID: first.managerID, project: project)
                case "/withhold":
                    // Leave these features out of hello, as an older Mac would; the phone sees it on its next connection.
                    withheld.features = Set((query["features"] ?? "").split(separator: ",").map(String.init))
                    phone.service?.withheldFeatures = withheld.features
                    return "withheld " + withheld.features.sorted().joined(separator: ",")
                case "/installed":
                    restarter.installed = query["version"].flatMap { $0.isEmpty ? nil : $0 }
                    return "installed " + (restarter.installed ?? "none")
                case "/restarts": return String(restarter.count)
                case "/restart-stays-down": restarter.staysDown = query["on"] == "1"; return "stays down \(restarter.staysDown)"
                default: return "unknown"
                }
            }
        }
        _ = control
        print("READY")
        while true { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }

    /// Builds the fixture's workspace in a new temporary folder. With `hostID` the data
    /// folder takes that host ID, so a pairing link from an earlier world still works.
    @MainActor static func makePhoneFixtureWorld(perf: Bool, hostID: String?) async throws -> PhoneFixtureWorld {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-phone-fixture-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Garden planner")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/Reading list"), withIntermediateDirectories: true)
        // An archived project (#298): New goal leaves it out until Show archived projects.
        let archivedProject = root.appendingPathComponent("projects/Tax return 2024")
        try FileManager.default.createDirectory(at: archivedProject, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let samples = FixtureUsage()
        c.usageProbeOverride = { await samples.windows($0) }
        if let hostID { try hostID.write(to: c.directory.appendingPathComponent("host-id"), atomically: true, encoding: .utf8) }
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.state.settings.executable = root.appendingPathComponent("offline-fixture-no-codex").path
        c.state.settings.modelCatalog = ModelCapability.codex([
            ["model": "gpt-6", "displayName": "GPT-6", "supportedReasoningEfforts": [["reasoningEffort": "high"], ["reasoningEffort": "medium"]], "defaultReasoningEffort": "high", "isDefault": true],
            ["model": "gpt-6-mini", "displayName": "GPT-6 mini", "supportedReasoningEfforts": [["reasoningEffort": "low"]], "defaultReasoningEffort": "low", "isDefault": false]])
        c.discoverProjects()
        try c.setProjectArchived(archivedProject.resolvingSymlinksInPath().path, archived: true)
        let first: Goal
        if perf {
            first = try PerfFixture.populate(c, project: project)
        } else {
            var lead = Session(projectID: project.path, title: "Garden lead", workspace: project.path, manager: true)
            lead.threadID = "fixture-lead"; lead.activity = "Idle"
            c.state.sessions = [lead]
            first = try c.updateGoal(managerID: lead.id, args: ["title": "Plan the spring beds", "project_ids": [project.path],
                "detail": "Work out what to plant where this spring.",
                "human_actions": ["Choose between **tomatoes** and peppers for bed 2", "Confirm the watering schedule"],
                "ledger_message": "I measured the beds. Bed 2 gets the most sun.\n\n- Bed 1: 6 h\n- Bed 2: 8 h\n\nSee [the planting guide](https://example.com/guide)."])
            for n in 1...30 {
                let current = c.state.goals!.first { $0.id == first.id }!
                _ = try c.updateGoal(managerID: lead.id, args: ["goal_id": first.id, "expected_revision": current.revision, "ledger_message": "Progress note \(n): checked `bed-\(n % 4)` soil, *moist*."])
            }
            _ = try c.updateGoal(managerID: lead.id, args: ["title": "Sort the reading list", "detail": "Tidy the backlog.", "ledger_message": "Started grouping by topic."])
            try addLongPhoneGoal(c, managerID: lead.id, project: project)
            let done = try c.updateGoal(managerID: lead.id, args: ["title": "Order seeds", "ledger_message": "Ordered."])
            try c.setGoalStatus(done.id, status: "done")
            try addPhoneActionGoals(c, managerID: lead.id, project: project)
            try addPhoneScheduledGoals(c, project: project)
            try addPhoneRunningAgentsGoal(c, frontID: lead.id, project: project)
            try await addPhoneManagerDiscussion(c, managerID: lead.id)
            try c.setQuickChatProject(project.resolvingSymlinksInPath().path)
            let chat = try await c.newQuickChatConversation()
            var discussion = ManagerDiscussion(sessionID: chat)
            discussion.entries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "When should I plant basil?"),
                                  GoalLedgerEntry(author: "Quick chat", authorID: chat, kind: "message", body: "After the last frost, in a sunny spot.")]
            c.state.quickChatDiscussion = discussion
        }
        try c.persist()
        return PhoneFixtureWorld(c: c, first: first, project: project, root: root)
    }
}

/// One build of the fixture's workspace: its coordinator, the goal `/post` writes to by
/// default, the main project and the temporary folder that holds it all.
@MainActor final class PhoneFixtureWorld {
    let c: Coordinator, first: Goal, project: URL, root: URL
    init(c: Coordinator, first: Goal, project: URL, root: URL) { self.c = c; self.first = first; self.project = project; self.root = root }
    static func make(perf: Bool, hostID: String?) async throws -> PhoneFixtureWorld { try await Probe.makePhoneFixtureWorld(perf: perf, hostID: hostID) }
}

/// The fixture's listener and its current workspace. `/reset` (#299) swaps in a fresh
/// workspace with the same host ID, port and token, so the pairing link stays valid and
/// every UI test can start from the same state whatever ran before it. A spare workspace is
/// built in the background after each swap, so a reset takes about a second, not the six
/// a build takes (the goal manager's seeded turns wait for the stand-in Codex host).
@MainActor final class PhoneFixtureHost {
    private(set) var world: PhoneFixtureWorld

    /// Adds a link to the discussion, so it survives when the lead deletes the guide.
    func reviewLink(title: String, delete: Bool) async -> String {
        let c = world.c
        guard let index = c.state.goals?.firstIndex(where: { $0.title == title }), let goal = c.state.goals?[index],
              let lead = c.state.sessions.first(where: { $0.id == goal.managerID }) else { return "no goal" }
        if delete {
            guard let guide = goal.reviewGuides?.first else { return "no review" }
            let response = await ProbeReviewGuides.delete(c, lead: lead, goalID: goal.id, guideIDs: [guide.id])
            return response["success"] as? Bool == true && c.reviewGuide(guide.id) == nil ? "deleted" : "failed"
        }
        let guide = ReviewGuide(goalID: goal.id, worktree: c.directory.path)
        c.state.goals?[index].reviewGuides = [guide]
        do {
            _ = try c.updateGoal(managerID: lead.id, args: [
                "goal_id": goal.id, "expected_revision": goal.revision,
                "ledger_message": "[Open the guided review](\(guide.link))"
            ])
            return "posted"
        } catch { return "failed: \(error.localizedDescription)" }
    }

    private(set) var phone: PhoneAccess
    private(set) var restarter: FixtureRestarter
    /// What `/withhold` leaves out of hello; `/start` makes a new HostService, so it's applied again.
    private(set) var withheld = FixtureWithheldFeatures()
    private let port: Int, token: String, hosts: [String], hostID: String
    private var spare: Task<PhoneFixtureWorld?, Never>?

    init(world: PhoneFixtureWorld, port: Int, token: String, hosts: [String]) {
        self.world = world; self.port = port; self.token = token; self.hosts = hosts
        phone = PhoneAccess(model: world.c, ymuxVersion: "fixture", hosts: hosts, token: token, port: port)
        // Starting the listener made the host service, which wrote the data folder's host ID.
        hostID = phone.service?.hostID ?? ""
        restarter = FixtureRestarter(phone: phone, withheld: withheld)
        phone.restarter = restarter
    }

    func serve() async -> Bool { await phone.waitUntilReady() }

    func prepareSpare(perf: Bool) {
        let hostID = self.hostID
        spare = Task { @MainActor in try? await PhoneFixtureWorld.make(perf: perf, hostID: hostID) }
    }

    /// Stops the listener, swaps in a fresh workspace and starts listening again. Phones
    /// connected to the old one are disconnected; one that connects again sees the new state.
    func reset(perf: Bool) async -> String {
        let next: PhoneFixtureWorld
        if let ready = await spare?.value { next = ready } else {
            do { next = try await PhoneFixtureWorld.make(perf: perf, hostID: hostID) } catch { return "failed: \(error)" }
        }
        restarter.retired = true
        phone.enabled = false
        let old = world
        world = next
        withheld = FixtureWithheldFeatures()
        phone = PhoneAccess(model: next.c, ymuxVersion: "fixture", hosts: hosts, token: token, port: port)
        restarter = FixtureRestarter(phone: phone, withheld: withheld)
        phone.restarter = restarter
        let ready = await phone.waitUntilReady()
        try? FileManager.default.removeItem(at: old.root)
        prepareSpare(perf: perf)
        return ready ? "reset" : "failed: \(phone.status)"
    }

    /// Removes the temporary folders, for `/quit`.
    func removeData() async {
        phone.enabled = false
        try? FileManager.default.removeItem(at: world.root)
        if let spare = await spare?.value { try? FileManager.default.removeItem(at: spare.root) }
    }
}

/// Acts out the Mac app's restart (#289) without quitting: the listener stops (phones
/// disconnect), and two seconds later starts again with a new host service (a new
/// `instanceID`) reporting the installed version, if one was set.
@MainActor final class FixtureRestarter: HostRestarter {
    let phone: PhoneAccess, withheld: FixtureWithheldFeatures
    var installed: String?
    var staysDown = false
    /// Set when `/reset` replaces this restarter's listener: a restart still under way leaves it off.
    var retired = false
    private(set) var count = 0
    private var restarting = false
    init(phone: PhoneAccess, withheld: FixtureWithheldFeatures) { self.phone = phone; self.withheld = withheld }
    var versions: (running: String, installed: String?) { (phone.ymuxVersion, installed) }
    var blocker: String? { restarting ? "ymux is already restarting" : nil }
    func restart(source: String) throws {
        count += 1; restarting = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !retired else { return }
            phone.enabled = false
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            restarting = false
            guard !retired else { return }
            if let installed { phone.ymuxVersion = installed; self.installed = nil }
            if staysDown { staysDown = false; return }
            phone.enabled = true; phone.service?.withheldFeatures = withheld.features
        }
    }
}

/// The features the fixture's `/withhold` leaves out, kept across `/stop` and `/start`.
final class FixtureWithheldFeatures: @unchecked Sendable { var features: Set<String> = [] }

/// A tiny HTTP/1.0 server on loopback for the fixture's control requests.
final class FixtureControl: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ymux.fixture-control")
    init(port: UInt16, handle: @escaping @Sendable (String, [String: String]) async -> String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let components = URLComponents(string: "http://x" + target)
                let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
                Task {
                    let body = await handle(components?.path ?? "/", query)
                    let response = "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: queue)
    }
}

/// Only the fixture runs these synthetic probes. The second Codex reading
/// makes an actual refresh round trip observable from the phone.
private actor FixtureUsage {
    var reads = 0
    func windows(_ provider: AgentProvider) -> [HostAPI.UsageLimits.Window] {
        func pair(_ session: Int, _ week: Int, group: String? = nil) -> [HostAPI.UsageLimits.Window] {
            [.init(group: group, label: "5h", remainingPercent: session, resetsAt: Date().addingTimeInterval(7200)),
             .init(group: group, label: "Weekly", remainingPercent: week, resetsAt: Date().addingTimeInterval(190800))]
        }
        switch provider {
        case .codex:
            reads += 1
            return pair(reads == 1 ? 18 : 14, 62)
        case .claude: return pair(76, 45)
        case .agy: return pair(58, 84, group: "Gemini Models") + pair(38, 52, group: "Claude and GPT models")
        case .pi: return []
        }
    }
}
