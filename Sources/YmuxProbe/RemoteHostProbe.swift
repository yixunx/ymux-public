import Foundation
import YmuxProtocol

extension Probe {
    /// `--remote-host "<command>"`: talks to a server's `ymuxd` as the Mac will, with
    /// `HostClient` over the stdin and stdout of `<command>`, for example
    /// `coder ssh ws -- '~/.local/bin/ymuxd' connect` (docs/ymuxd.md, scripts/coder-sim/e2e.sh).
    ///
    /// With no other option it checks the protocol: hello, goals.list, a new goal, a reply
    /// on it, and the events the subscription brings for both. Then:
    /// - `--create TITLE --detail TEXT [--model MATCH] --expect TOKEN`: a new goal whose
    ///   lead is the first `models.list` model whose ID contains MATCH; waits until an
    ///   agent posts TOKEN and the lead's turn is over. Prints `GOAL <id>`.
    /// - `--goal ID --reply TEXT --expect TOKEN`: replies on a goal and waits the same way
    ///   for a post made after the reply.
    /// - `--goal ID --count TOKEN`: counts the agent posts and the user's replies that mention
    ///   TOKEN, and prints the lead's phase, without changing anything.
    /// - `--timeout SECONDS` (default 600) for those waits; `--list-models` prints them.
    static func remoteHostProbe() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let command = value("--remote-host") else { print("FAIL --remote-host needs a command"); exit(2) }
        let timeout = value("--timeout").flatMap(TimeInterval.init) ?? 600
        let start = Date()
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(start)) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let toRemote = Pipe(), fromRemote = Pipe()
        process.standardInput = toRemote; process.standardOutput = fromRemote
        try process.run()
        let stream = StreamHostConnection(input: fromRemote.fileHandleForReading.fileDescriptor, output: toRemote.fileHandleForWriting.fileDescriptor, ownsDescriptors: false)
        let tap = EventTap(stream)
        let client = HostClient(timeout: 60)
        // `--approve` answers an agent's request, which is protocol 2's.
        try await client.connect(tap, client: "ymux-probe remote", protocols: args.contains("--approve") ? [2, 1] : [1])
        guard let hello = await client.snapshot().hello else { print("FAIL no hello"); exit(1) }
        print("STEP hello: \(elapsed()) host \(hello.hostName) ymux \(hello.ymuxVersion) protocol \(hello.protocol) instance \(hello.instanceID.prefix(8))")
        print("STEP goals.list and subscribe: \(elapsed()) \(await client.snapshot().goals.count) goal(s), revision \(hello.revision)")
        try await client.loadChoices()
        let choices = await client.snapshot()
        print("PROJECTS " + choices.projects.map { "\($0.name)=\($0.id.suffix(40))" }.joined(separator: ", "))
        print("MODELS \(choices.models.count): " + choices.models.prefix(args.contains("--list-models") ? 200 : 8).map(\.id).joined(separator: ", "))

        func finish(_ code: Int32) async -> Never {
            await client.disconnect()
            try? toRemote.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(10)
            while process.isRunning, Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
            print("EVENTS \(tap.counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            print("BRIDGE exited=\(!process.isRunning) status=\(process.isRunning ? -1 : process.terminationStatus) at \(elapsed())")
            exit(code)
        }
        func wait(_ what: String, seconds: TimeInterval, _ done: () async -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while !(await done()) {
                guard Date() < deadline else { print("TIMEOUT \(what) after \(elapsed())"); await finish(1) }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            print("STEP \(what): \(elapsed())")
        }
        func entries(_ goalID: String) async -> [HostAPI.Entry] { await client.snapshot().discussions[goalID]?.entries ?? [] }
        func create(_ goal: HostAPI.NewGoal) async -> String {
            await client.send(.create(goal))
            await wait("goal.create answered", seconds: 60) { await client.snapshot().outcomes[goal.requestID] != nil }
            guard case .done(let result)? = await client.snapshot().outcomes[goal.requestID], let id = result.goalID else {
                print("FAIL goal.create: \(String(describing: await client.snapshot().outcomes[goal.requestID]))"); await finish(1)
            }
            print("GOAL \(id)")
            return id
        }
        func reply(_ goalID: String, _ text: String) async -> String {
            let request = HostAPI.Reply(goalID: goalID, text: text, requestID: UUID().uuidString)
            await client.send(.reply(request))
            await wait("goal.reply answered", seconds: 60) { await client.snapshot().outcomes[request.requestID] != nil }
            guard case .done(let result)? = await client.snapshot().outcomes[request.requestID] else {
                print("FAIL goal.reply: \(String(describing: await client.snapshot().outcomes[request.requestID]))"); await finish(1)
            }
            return result.entryID ?? ""
        }
        /// Waits for an agent's post containing `token` after `after` (an entry ID), then for the lead's turn to end.
        func expectAgent(_ goalID: String, token: String, after: String?) async {
            func agentPost() async -> HostAPI.Entry? {
                let all = await entries(goalID).reversed() as ReversedCollection<[HostAPI.Entry]>  // oldest first
                let later = after.flatMap { id in all.firstIndex { $0.id == id } }.map { Array(all[all.index(after: $0)...]) } ?? Array(all)
                // An agent's ledger_message; the goal's description and the human's reply quote the token too.
                return later.first { $0.kind == "message" && $0.authorID != "human" && $0.markdown.contains(token) }
            }
            await wait("agent posted \(token)", seconds: timeout) { await agentPost() != nil }
            if let post = await agentPost() { print("POST by \(post.author) (\(post.kind)): \(post.markdown.prefix(200).replacingOccurrences(of: "\n", with: " "))") }
            await wait("lead's turn ended", seconds: timeout) {
                guard let goal = await client.snapshot().goals[goalID] else { return false }
                return goal.lead.map { $0.phase != "running" } ?? !goal.running
            }
            if let goal = await client.snapshot().goals[goalID] { print("GOAL STATE phase=\(goal.phase) lead=\(goal.lead.map { "\($0.title) \($0.phase)" } ?? "-") actions=\(goal.humanActions)") }
        }

        if let title = value("--create") {
            let model = value("--model").flatMap { match in choices.models.first { $0.id.contains(match) }?.id }
            if value("--model") != nil && model == nil { print("FAIL no model matches \(value("--model")!)"); await finish(1) }
            let project = choices.projects.first { $0.name == (value("--project") ?? "0_meta") }?.id
            print("MODEL \(model ?? "(ymux's default)") PROJECT \(project ?? "-")")
            let id = await create(HostAPI.NewGoal(title: title, detail: value("--detail") ?? "", projectIDs: project.map { [$0] } ?? [], model: model, requestID: UUID().uuidString))
            try await client.watch(id)
            if let token = value("--expect") { await expectAgent(id, token: token, after: nil) }
            await finish(0)
        }
        if let id = value("--goal") {
            try await client.watch(id)
            // `--count TOKEN`: how many agent posts and replies of the user's mention it, and
            // the lead's phase; reads only (a check that nothing was lost or doubled).
            // `--approve`: approves the goal's agents' pending command requests once, as the
            // Mac's "Approve once" does.
            if args.contains("--approve") {
                let sessions = Set((await client.snapshot().workspace?.sessions ?? []).filter { $0.goalID == id || $0.coordinatorGoalID == id }.map(\.id))
                let requests = (await client.snapshot().workspace?.attention ?? []).filter { sessions.contains($0.sessionID) && $0.method == "item/commandExecution/requestApproval" }
                for request in requests {
                    await client.send(.answer(HostAPI.AttentionAnswer(attentionID: request.id, response: .object(["decision": .string("accept")]), requestID: UUID().uuidString)))
                }
                print("APPROVED \(requests.count) request(s)")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await finish(0)
            }
            if let token = value("--count") {
                let all = await entries(id)
                let posts = all.filter { $0.kind == "message" && $0.authorID != "human" && $0.markdown.contains(token) }.count
                let replies = all.filter { $0.authorID == "human" && $0.markdown.contains(token) }.count
                let goal = await client.snapshot().goals[id]
                print("COUNT \(token) agent_posts=\(posts) user_replies=\(replies) lead=\(goal?.lead.map { $0.phase } ?? "-")")
                await finish(0)
            }
            print("DISCUSSION \(await entries(id).count) entries before the reply")
            let entry = await reply(id, value("--reply") ?? "Continue.")
            if let token = value("--expect") { await expectAgent(id, token: token, after: entry) }
            await finish(0)
        }

        // The protocol check.
        let before = tap.total
        // Its lead is the cheapest model and hands the goal back at once, so a host with logged-in agents doesn't keep working on it.
        let cheapest = choices.models.first { $0.id.contains("gpt-6-luna/low") }?.id ?? choices.models.first { $0.id.contains("haiku") }?.id
        let id = await create(HostAPI.NewGoal(title: "Remote protocol check \(UUID().uuidString.prefix(4))", detail: """
            Created by ymux-probe --remote-host to check the host API over SSH. Do only this: call ymux_update_goal once on this goal \
            with ledger_message "PROTOCOL_CHECK_DONE", work_state "human" and human_actions ["Close this check"]. Don't read files, run commands or start workers.
            """, model: cheapest, requestID: UUID().uuidString))
        await wait("goal appears in the cached list (goals.changed)", seconds: 30) { await client.snapshot().goals[id] != nil }
        try await client.watch(id)
        let text = "Remote reply \(UUID().uuidString.prefix(6)); no action needed."
        let entry = await reply(id, text)
        await wait("reply appears in the watched discussion", seconds: 30) { await entries(id).contains { $0.id == entry && $0.markdown.contains(text) } }
        print("EVENTS RECEIVED during the check: \(tap.total - before)")
        guard tap.total > before else { print("FAIL no events arrived"); await finish(1) }
        print("PASS protocol check")
        await finish(0)
    }
}

/// Passes lines through and counts the host's events by name.
final class EventTap: HostConnection, @unchecked Sendable {
    private let base: HostConnection
    private let lock = NSLock()
    private var byName: [String: Int] = [:], sizes: [String: Int] = [:]
    init(_ base: HostConnection) { self.base = base }
    var counts: [String: Int] { lock.withLock { byName } }
    /// What came of each event, in bytes.
    var bytes: [String: Int] { lock.withLock { sizes } }
    var total: Int { lock.withLock { byName.values.reduce(0, +) } }
    func send(_ line: String) { base.send(line) }
    func receive() async -> String? {
        guard let line = await base.receive() else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let name = object["event"] as? String {
            lock.withLock { byName[name, default: 0] += 1; sizes[name, default: 0] += line.utf8.count }
        }
        return line
    }
    func close() { base.close() }
}
