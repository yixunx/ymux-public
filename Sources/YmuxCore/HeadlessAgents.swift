import Foundation
import YmuxProtocol

/// Agents that run without a terminal: their CLI speaks its own protocol over pipes and the
/// panel shows the conversation. Everything else about the session stays as it is for a terminal agent:
/// the driver reports to `terminalCLIRequest` what the CLI's plugin reports from a terminal.
///
/// - Claude Code: `claude -p` with stream-json in both directions (`HeadlessClaude`).
/// - Pi: `pi --mode rpc` with the same ymux extension as in its terminal (`HeadlessPi`).
/// - Codex: nothing to start; ymux already talks to its app server, and a terminal is only attached to it.
@MainActor protocol HeadlessAgent: AnyObject {
    var isRunning: Bool { get }
    /// Ends the process. `gracefully` closes its input and lets it finish by itself.
    func stop(gracefully: Bool)
    /// A command waits for it in `claudeCommands`.
    func wake()
    /// The user answered what it asked with a card of its own (`Attention.piDialog`, `Attention.folderTrust`).
    func answer(_ request: Attention, _ response: Object) async throws
}

/// Where agents' processes run: without a terminal for the sessions set to that, else in the host's terminals.
@MainActor final class AgentRuns: TerminalBackend {
    let terminals: TerminalBackend
    private unowned let model: Coordinator
    private(set) var headless: [String: HeadlessAgent] = [:]
    private var starting: [String: UUID] = [:]
    init(terminals: TerminalBackend, model: Coordinator) { self.terminals = terminals; self.model = model }

    func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws {
        // As it is now: the user may have switched it since the caller looked, and the plan is for what it is now.
        let id = session.id, session = model.state.sessions.first { $0.id == id } ?? session
        guard session.headless == true, session.provider != .codex else { try await terminals.launch(session, plan: plan); return }
        guard !isRunning(id) else { return }
        let ticket = UUID(); starting[id] = ticket
        defer { if starting[id] == ticket { starting[id] = nil } }
        let plan = try await plan()
        // Stopped, or switched to its terminal, while the plan was made.
        guard starting[id] == ticket else { throw YmuxError.message("\(session.title) was stopped while it was starting") }
        headless[session.id] = session.provider == .pi ? try HeadlessPi(session, plan: plan, model: model) : try HeadlessClaude(session, plan: plan, model: model)
        model.terminalStarted(session.id)
    }
    func isRunning(_ id: String) -> Bool { starting[id] != nil || (headless[id].map(\.isRunning) ?? terminals.isRunning(id)) }
    func stop(_ id: String) { end(id, gracefully: false) { terminals.stop(id) } }
    func hangUp(_ id: String) { end(id, gracefully: true) { terminals.hangUp(id) } }
    private func end(_ id: String, gracefully: Bool, else other: () -> Void) {
        starting[id] = nil
        guard let agent = headless.removeValue(forKey: id) else { other(); return }
        agent.stop(gracefully: gracefully)
        model.feed(id) { $0.settle() }
        model.terminalEnded(id, exit: nil)
    }
    func stopAll() { for id in Set(headless.keys).union(starting.keys) { stop(id) }; terminals.stopAll() }
    func screenText(_ id: String) -> String? { headless[id] == nil ? terminals.screenText(id) : nil }
    func activeScreenText(_ id: String) -> String? { headless[id] == nil ? terminals.activeScreenText(id) : nil }
    /// Its process ended by itself.
    func ended(_ agent: HeadlessAgent, _ id: String, status: Int32, output: String) {
        guard headless[id] === agent else { return }
        headless[id] = nil
        // One that ends before it connected is a start that failed, which ymux reports by itself.
        if model.claudeReady.contains(id), let provider = model.view.session(id)?.provider {
            let said = output.split(separator: "\n").suffix(6).joined(separator: "\n").trimmingCharacters(in: .whitespaces)
            let text = [said, "Your next message starts it again, in this conversation."].filter { !$0.isEmpty }.joined(separator: "\n\n")
            model.feed(id) { $0.settle(); $0.upsert(AgentFeedItem(kind: .status, text: text, title: "\(provider.title) ended by itself" + (status == 0 ? "" : " (exit status \(status))"), timestampKnown: true)) }
        }
        model.terminalEnded(id, exit: TerminalExit(status: UInt32(bitPattern: status), output: output))
    }
}

/// A process that reads and writes one JSON object per line. Pipe work runs off the main actor; lines and the
/// exit arrive on it, in order.
final class JSONLineProcess: @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private let queue = DispatchQueue(label: "ymux.headless.io", qos: .userInitiated)
    private var buffer = Data(), errorTail = Data(), closed = false
    var onLine: (@MainActor (Object) -> Void)?
    var onExit: (@MainActor (Int32, String) -> Void)?
    /// The end of what it wrote to its error output, whenever there's more.
    var onErrors: (@MainActor (String) -> Void)?
    var pid: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    init(_ plan: LaunchPlan) {
        process.executableURL = URL(fileURLWithPath: plan.arguments[0]); process.arguments = Array(plan.arguments.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory); process.environment = plan.effectiveEnvironment
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        input.throwsWithoutReader()
    }
    func start() throws {
        let done = DispatchGroup()
        done.enter()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; self?.queue.async { done.leave() }; return }
            self?.queue.async { self?.receive(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.queue.async {
                guard let self else { return }
                self.errorTail = Data((self.errorTail + data).suffix(8192))
                let text = String(decoding: self.errorTail, as: UTF8.self)
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onErrors?(text) } }
            }
        }
        done.enter()
        process.terminationHandler = { _ in done.leave() }
        try process.run()
        // A child it left behind can hold its output open; the exit is reported all the same.
        process.terminationHandler = { [weak self] _ in self?.queue.asyncAfter(deadline: .now() + 1) { self?.finish() }; done.leave() }
        done.notify(queue: queue) { [weak self] in self?.finish() }
    }
    private func receive(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end]); buffer.removeSubrange(...end)
            guard let value = (try? JSONSerialization.jsonObject(with: line)) as? Object else { continue }
            let box = UncheckedObject(value)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.onLine?(box.value) } }
        }
    }
    private func finish() {
        guard !closed, !process.isRunning else { return }
        closed = true
        let status = process.terminationStatus, text = String(decoding: errorTail, as: UTF8.self)
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onExit?(status, text) } }
    }
    func send(_ value: Object) {
        guard var line = try? JSONSerialization.data(withJSONObject: value) else { return }
        line.append(10)
        queue.async { [input, line] in try? input.fileHandleForWriting.write(contentsOf: line) }
    }
    func stop(gracefully: Bool) {
        queue.async { [self] in
            try? input.fileHandleForWriting.close()
            if !gracefully { queue.asyncAfter(deadline: .now() + 2) { [self] in if process.isRunning { process.terminate() } } }
        }
    }
}

@MainActor extension Coordinator {
    /// The host's own terminals, for what only they can do.
    var hostTerminals: TerminalBackend? { (terminals as? AgentRuns)?.terminals ?? terminals }

    func answerHeadless(_ request: Attention, response: Object) async throws {
        guard attention.contains(where: { $0.id == request.id }), let agent = (terminals as? AgentRuns)?.headless[request.sessionID] else { throw YmuxError.message("This request is no longer open.") }
        try await agent.answer(request, response)
    }
    /// Shows what an agent without a terminal asks.
    func showHeadlessRequest(_ request: Attention, asks: String) {
        guard !attention.contains(where: { $0.id == request.id }) else { return }
        attention.append(request)
        if request.holdsAgent { enqueueUpdate(from: request.sessionID, kind: "Needs human input", detail: "Asked the user: " + asks) }
        saveUI()
    }
    func closeHeadlessRequest(_ key: String, session id: String) {
        guard attention.contains(where: { $0.id == key }) else { return }
        attention.removeAll { $0.id == key }
        settleHumanInputUpdate(id)
        saveUI()
    }

    /// Whether this agent can go between its terminal and the panel now; the reason when it can't.
    public func headlessBlocker(_ id: String) -> String? {
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider != .agy, !s.archived, !s.isHistoryOnly else { return "Choose an active Claude Code, Codex or Pi agent." }
        if s.provider == .codex { return nil }
        if s.activeTurn != nil || inFlight.contains(id) || claudeStartingTurns.contains(id) { return "It's working; wait for it to finish." }
        if isHeldUp(id) { return "Answer its open request first." }
        if switchingModels.contains(id) || restartingAgents.contains(id) { return "It's restarting." }
        if let tasks = claudeBackgroundTasks[id], !tasks.isEmpty { return "A background task is running; it would end." }
        return nil
    }
    /// Moves an idle agent between its terminal and the panel, on the same conversation. Codex only changes what's shown.
    public func setHeadless(_ id: String, _ headless: Bool) async throws {
        if let blocker = headlessBlocker(id) { throw YmuxError.message(blocker) }
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), (state.sessions[i].headless == true) != headless else { return }
        // Closed with the mode it ran in, so that its own backend ends it.
        if state.sessions[i].provider != .codex || headless { parkingTerminals.insert(id); terminals?.hangUp(id); parkingTerminals.remove(id) }
        state.sessions[i].headless = headless ? true : nil
        sessionFeeds[id] = nil
        try persist("session.headless")
        guard state.sessions[i].provider != .codex, !state.sessions[i].isHibernated else { return }
        try await ensureTerminalCLI(id)
    }
}
