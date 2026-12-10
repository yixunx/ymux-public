import Foundation
import YmuxCore

extension Probe {
    /// `--review-sidebar-fixture DIR --ymuxd PATH` (#309): Dev data for the screenshots of reviews
    /// as sidebar items. This Mac has goals with no, one and two reviews, a subgoal with one, a
    /// goal whose only review is done, an unread discussion and unread reviews; the local
    /// `ymuxd` at PATH (data under DIR/coder) has a goal with a review of a checkout of its own.
    /// Agents can't start on either side (no Codex or Claude). Prints the Mac's data folder.
    @MainActor static func reviewSidebarFixture() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--review-sidebar-fixture"), dir.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else {
            print("FAIL --review-sidebar-fixture DIR (under /private/tmp) --ymuxd PATH"); exit(2)
        }
        let root = URL(fileURLWithPath: dir), fm = FileManager.default
        let identity = ["GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.invalid", "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.invalid"]
        /// A repository on `main` with `base` files, and a branch with `head`'s changes committed.
        func repository(_ path: URL, branch: String, base: [String: String], head: [String: String]) throws {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            _ = try GoalMoveGit.run(path.path, ["init", "-q", "-b", "main"])
            func write(_ files: [String: String]) throws {
                for (name, text) in files {
                    let file = path.appendingPathComponent(name)
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try text.write(to: file, atomically: true, encoding: .utf8)
                }
            }
            try write(base)
            _ = try GoalMoveGit.run(path.path, ["add", "-A"]); _ = try GoalMoveGit.run(path.path, ["commit", "-q", "-m", "Start"], environment: identity)
            _ = try GoalMoveGit.run(path.path, ["checkout", "-q", "-b", branch])
            try write(head)
            _ = try GoalMoveGit.run(path.path, ["add", "-A"]); _ = try GoalMoveGit.run(path.path, ["commit", "-q", "-m", "Change on " + branch], environment: identity)
        }
        func lines(_ items: [String]) -> String { items.joined(separator: "\n") + "\n" }
        let store = lines(["struct Store {", "    var items: [String] = []", "    func save() {}", "}"])
        let sync = lines(["func sync(_ store: Store) {", "    store.save()", "}"])
        try repository(root.appendingPathComponent("git/sidebar-app"), branch: "sync-fix", base: ["Sources/Store.swift": store, "Sources/Sync.swift": sync],
                       head: ["Sources/Store.swift": lines(["struct Store {", "    var items: [String] = []", "    var revision = 0", "    mutating func save() { revision += 1 }", "}"]),
                              "Sources/Sync.swift": lines(["func sync(_ store: inout Store) {", "    guard !store.items.isEmpty else { return }", "    store.save()", "}"])])
        try repository(root.appendingPathComponent("git/cache-lib"), branch: "feature/cache", base: ["Cache.swift": lines(["final class Cache {}"])],
                       head: ["Cache.swift": lines(["final class Cache {", "    private var values: [String: Data] = [:]", "    func value(_ key: String) -> Data? { values[key] }", "}"])])
        try repository(root.appendingPathComponent("git/notes-site"), branch: "notes-2.5", base: ["CHANGELOG.md": lines(["# 2.4", "", "- Faster sync"])],
                       head: ["CHANGELOG.md": lines(["# 2.5", "", "- Reviews are sidebar items", "", "# 2.4", "", "- Faster sync"])])
        try repository(root.appendingPathComponent("git/review-api"), branch: "review-api", base: ["Review.swift": lines(["enum Review {}"])],
                       head: ["Review.swift": lines(["enum Review {", "    static let version = 2", "}"])])
        try repository(root.appendingPathComponent("git/build-scripts"), branch: "tidy", base: ["build.sh": lines(["#!/bin/sh", "swift build"])],
                       head: ["build.sh": lines(["#!/bin/sh", "set -eu", "swift build -c release"])])
        try repository(root.appendingPathComponent("coder/git/server-tls"), branch: "tls-1.3", base: ["server.conf": lines(["tls 1.2"])],
                       head: ["server.conf": lines(["tls 1.3", "ciphers modern"])])

        func coordinator(_ data: URL, projects: URL, project: String) throws -> (Coordinator, String) {
            let c = try Coordinator(directory: data)
            let folder = projects.appendingPathComponent(project)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try "# \(project)\n\nFixture project for the review sidebar (#309).\n".write(to: folder.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
            c.state.settings.projectRoot = projects.path
            c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
            c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude-here").path
            c.discoverProjects()
            guard let id = c.projects.first?.id else { print("FAIL no project in \(projects.path)"); exit(1) }
            return (c, id)
        }
        func lead(_ c: Coordinator, project: String) -> Session {
            var lead = Session(projectID: project, title: "Lead", workspace: project, manager: true)
            lead.threadID = UUID().uuidString.lowercased(); lead.threadStartedAt = Date()
            c.state.sessions.append(lead)
            return lead
        }
        func goal(_ c: Coordinator, _ lead: Session, _ title: String, project: String, parent: String? = nil, post: String) throws -> Goal {
            var args: Object = ["title": title, "detail": title + ".", "project_ids": [project], "ledger_message": post]
            if let parent { args["parent_goal_id"] = parent }
            return try c.updateGoal(managerID: lead.id, args: args)
        }
        func index(_ c: Coordinator, _ id: String) -> Int { c.state.goals!.firstIndex { $0.id == id }! }

        // This Mac.
        let (c, project) = try coordinator(root.appendingPathComponent("data"), projects: root.appendingPathComponent("projects"), project: "Sidebar demo")
        let mac = lead(c, project: project)
        let fix = try goal(c, mac, "Fix the sidebar sync bug", project: project, post: "Fixed the sync and the cache it reads from; both checkouts have a guided review.")
        let notes = try goal(c, mac, "Write the 2.5 release notes", project: project, post: "Drafted the notes in `CHANGELOG.md`.")
        _ = try goal(c, mac, "Plan the Q1 roadmap", project: project, post: "Collected the themes from last quarter's issues.")
        // `--flat` (#327): the same goals with no subgoals, so no goal row has a caret.
        let flat = args.contains("--flat")
        let ship = try goal(c, mac, "Ship remote review", project: project, post: "Split the work into a subgoal for the API.")
        let api = try goal(c, mac, "Port the review API", project: project, parent: flat ? nil : ship.id, post: "Ported the review API to protocol 2.")
        let tidy = try goal(c, mac, "Tidy the build scripts", project: project, post: "The scripts stop on the first error now.")
        // `--many` (#312): a longer sidebar, with a parent that has reviews of its own, a pull
        // request review and more goals with none. `--no-reviews`: the same goals without any.
        // `--reviews-read`: no review has unread replies, so builds before #309 don't mark their goals.
        let many = args.contains("--many"), noReviews = args.contains("--no-reviews"), reviewsRead = args.contains("--reviews-read")
        // `--names` (#320): reviews named by the lead's title, by their first step (no title),
        // by the reviewer, and by their checkout (no steps), with a long and a CJK name.
        let names = args.contains("--names")
        var extra: [String: Goal] = [:]
        if many {
            for (key, title, parent) in [("pr", "Review PR #482 in the web app", nil), ("sqlite", "Migrate settings to SQLite", nil), ("memory", "Investigate the memory spike", nil),
                                         ("iphone", "Polish the iPhone app", nil), ("offline", "Offline banner on the iPhone", "iphone"), ("widget", "Home screen widget", "iphone"),
                                         ("deps", "Update the dependencies", nil), ("onboarding", "Draft the onboarding doc", nil)] as [(String, String, String?)] {
                extra[key] = try goal(c, mac, title, project: project, parent: flat ? nil : parent.flatMap { extra[$0]?.id }, post: title + ": first pass done.")
            }
        }
        let app = try await ProbeReviewGuides.save(c, lead: mac, goalID: fix.id, worktree: root.appendingPathComponent("git/sidebar-app").path, base: "main", summary: "Sync saves the store only when it has items, and the store counts its saves.",
                                                     title: names ? "Save the store only when it has items" : nil, stepTitles: names ? ["Count the store's saves", "Skip syncing an empty store"] : [])
        // With `--names`, the cache's review is of a linked worktree of `git/cache-lib` in a folder
        // named after the task, as agents make them (#326): it's named after the repository.
        var cacheCheckout = root.appendingPathComponent("git/cache-lib")
        if names {
            let linked = root.appendingPathComponent("worktrees/cache-lib_cache-keys-326")
            try fm.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try GoalMoveGit.run(cacheCheckout.path, ["checkout", "-q", "main"])
            _ = try GoalMoveGit.run(cacheCheckout.path, ["worktree", "add", "-q", linked.path, "feature/cache"])
            cacheCheckout = linked
        }
        let cache = try await ProbeReviewGuides.save(c, lead: mac, goalID: fix.id, worktree: cacheCheckout.path, base: "main", summary: "The cache keeps values by key.",
                                                       stepTitles: names ? ["Keep cache values by key"] : [])
        let notesGuide = try await ProbeReviewGuides.save(c, lead: mac, goalID: notes.id, worktree: root.appendingPathComponent("git/notes-site").path, base: "main", summary: "The 2.5 section of the changelog.",
                                                          title: names ? "Release notes for 2.5" : nil)
        if names { try c.renameReviewGuide(notesGuide, to: "2.5 notes, last look") }
        let apiGuide = try await ProbeReviewGuides.save(c, lead: mac, goalID: api.id, worktree: root.appendingPathComponent("git/review-api").path, base: "main", summary: "The review API's version 2.",
                                                          title: names ? "Review API version 2" : nil)
        let tidyGuide = try await ProbeReviewGuides.save(c, lead: mac, goalID: tidy.id, worktree: root.appendingPathComponent("git/build-scripts").path, base: "main", summary: "Stricter build script.")
        // Review threads: the lead answered one on the cache and one on the API, unread.
        let onCache = try await c.postReviewComment(guideID: cache, version: 1, stepID: nil, anchor: nil, text: "Should the cache have a size limit?")
        let onAPI = try await c.postReviewComment(guideID: apiGuide, version: 1, stepID: nil, anchor: nil, text: "Does version 1 still work?")
        // Everything is seen so far except what follows.
        for g in c.state.goals!.indices {
            c.state.goals![g].unseenUpdateAt = nil
            for r in (c.state.goals![g].reviewGuides ?? []).indices { c.state.goals![g].reviewGuides![r].unseenAt = nil }
            c.state.goals![g].unseenReplyAt = nil
        }
        try await ProbeReviewGuides.reply(c, lead: mac, commentID: onCache.id, text: "Yes: 64 MB, the same as the disk cache. Added in the next commit.")
        try await ProbeReviewGuides.reply(c, lead: mac, commentID: onAPI.id, text: "Yes, a version 1 client keeps working; the host answers it in the old shape.")
        try c.setReviewGuideRemoved(tidyGuide, true)
        _ = try c.updateGoal(managerID: mac.id, args: ["goal_id": fix.id, "expected_revision": c.state.goals![index(c, fix.id)].revision, "work_state": "human",
                                                     "human_actions": ["Review [the sync fix](ymux://review?guide=\(app)) and [the cache](ymux://review?guide=\(cache))"]])
        c.state.goals![index(c, fix.id)].unseenUpdateAt = nil
        _ = try c.updateGoal(managerID: mac.id, args: ["goal_id": notes.id, "expected_revision": c.state.goals![index(c, notes.id)].revision,
                                                     "ledger_message": "The notes are ready for a last look; the review has the diff."])
        if many {
            // Guides without a checkout behind them: the sidebar lists only their folder and branch.
            func add(_ goal: Goal?, _ folder: String, _ branch: String, unseen: Bool = false, pullRequest: Int? = nil) {
                guard let goal else { return }
                var guide = ProbeReviewGuides.sample(goalID: goal.id, worktree: root.appendingPathComponent("git/" + folder).path, branch: branch, unseen: unseen ? Date() : nil)
                if let pullRequest { guide.pullRequest = ReviewPullRequest(url: "https://github.com/example/web/pull/\(pullRequest)", number: pullRequest) }
                c.state.goals![index(c, goal.id)].reviewGuides = (c.state.goals![index(c, goal.id)].reviewGuides ?? []) + [guide]
                // As a reply in its thread marks it, for builds before #309 too.
                if unseen { c.state.goals![index(c, goal.id)].unseenReplyAt = Date() }
            }
            add(ship, "remote-review", "remote-review")
            add(extra["pr"], "web", "fix-login", unseen: true, pullRequest: 482)
            add(extra["sqlite"], "settings-store", "sqlite"); add(extra["sqlite"], "settings-ui", "sqlite-ui")
            if names, let sqlite = extra["sqlite"], let guides = c.state.goals![index(c, sqlite.id)].reviewGuides, guides.count == 2 {
                c.state.goals![index(c, sqlite.id)].reviewGuides![0].userTitle = "设置迁移到 SQLite 后删除旧文件"
                c.state.goals![index(c, sqlite.id)].reviewGuides![1].title = "Drop the old settings file after migrating every key to SQLite"
            }
            add(extra["iphone"], "ios-app", "polish")
            add(extra["offline"], "ios-app", "offline-banner", unseen: true)
            add(extra["deps"], "deps", "bump-2026-11")
            if let pr = extra["pr"] {
                _ = try c.updateGoal(managerID: mac.id, args: ["goal_id": pr.id, "expected_revision": c.state.goals![index(c, pr.id)].revision, "work_state": "human",
                                                             "human_actions": ["Approve or comment on PR #482"]])
                c.state.goals![index(c, pr.id)].unseenUpdateAt = nil
            }
            if let memory = extra["memory"] { c.state.goals![index(c, memory.id)].unseenUpdateAt = Date() }
        }
        if args.contains("--marks") {
            // `--marks` (#312): the marks at the rows' right edge, in a sidebar shaped like the
            // owner's: Starred and Needs you with counts only, Background with a waiting goal's
            // clock, and goals with warnings, dots and clocks in every combination. Titles run
            // from short to about the sidebar's width. Every goal has a next step on record, so
            // only those goals warn (on both hosts). `--no-warnings`: the same without warnings.
            let warnings = !args.contains("--no-warnings")
            func add(_ title: String, needs actions: Int = 0) throws -> Int {
                let g = try goal(c, mac, title, project: project, post: title + ": first pass done.")
                if actions > 0 {
                    _ = try c.updateGoal(managerID: mac.id, args: ["goal_id": g.id, "expected_revision": c.state.goals![index(c, g.id)].revision, "work_state": "human",
                                                                 "human_actions": (1...actions).map { "Answer question \($0) about " + title }])
                }
                let i = index(c, g.id); c.state.goals![i].unseenUpdateAt = nil
                return i
            }
            func wait(_ i: Int) { c.state.goals![i].checks = [GoalCheck(condition: "The next run", method: "Look again", nextCheck: Date().addingTimeInterval(3 * 3600))] }
            for (title, actions) in [("Learn the operating systems book", 1), ("Write a language model from scratch", 2)] {
                c.state.goals![try add(title, needs: actions)].starred = true
            }
            for (title, actions) in [("Learn to improvise whole songs on the piano by ear", 1), ("Personal growth", 1), ("How to read and remember more?", 1),
                                     ("Revisit the models", 1), ("Japanese listening practice", 1), ("Track the school messages", 1),
                                     ("Do we need to rethink long-running goals here", 3), ("Language model milestone zero", 12)] {
                _ = try add(title, needs: actions)
            }
            let background = try add("Address the issue queue (standing)")
            c.state.goals![background].background = true; wait(background)
            // Idle and waiting goals with the other marks.
            let warningOnly = try add("Stuck lead with a warning only"), warningDot = try add("A warning and new posts to read")
            let warningClock = try add("A warning on a goal that waits"), clockDot = try add("Waiting, with new posts to read")
            let all = try add("Waiting, warning and new posts"), dot = try add("New posts to read in this one")
            let clock = try add("Waiting on the next check only"), long = try add("A long title that runs close to the marks column edge")
            for i in [warningClock, clockDot, all, clock] { wait(i) }
            for i in [warningDot, clockDot, all, dot, long] { c.state.goals![i].unseenUpdateAt = Date() }
            for i in c.state.goals!.indices where c.state.goals![i].completionEvidence.isEmpty { c.state.goals![i].completionEvidence = "First pass recorded." }
            if warnings {
                for i in [warningOnly, warningDot, warningClock, all] { c.state.goals![i].ownerSetupError = "The lead agent's folder is missing." }
            }
        }
        if args.contains("--closed-runs") {
            // `--closed-runs` (#327): Background with a goal of its own and runs its lead closed
            // with nothing for you, which the sidebar lists in Closed runs (#295).
            let standing = try goal(c, mac, "Watch the nightly build", project: project, post: "Watching the nightly build.")
            c.state.goals![index(c, standing.id)].background = true
            for (n, title) in ["Nightly build, Tuesday", "Nightly build, Monday", "Nightly build, Sunday"].enumerated() {
                let run = try goal(c, mac, title, project: project, post: title + ": green.")
                let i = index(c, run.id)
                c.state.goals![i].background = true; c.state.goals![i].status = "done"; c.state.goals![i].closedInBackground = true
                c.state.goals![i].completedAt = Date().addingTimeInterval(-Double(n + 1) * 86400); c.state.goals![i].completionEvidence = "Green."
            }
        }
        if noReviews || reviewsRead {
            for g in c.state.goals!.indices {
                if noReviews { c.state.goals![g].reviewGuides = nil }
                for r in (c.state.goals![g].reviewGuides ?? []).indices { c.state.goals![g].reviewGuides![r].unseenAt = nil }
                c.state.goals![g].unseenReplyAt = nil
            }
        }
        // `--inbox` (#376): requests of every kind for Inbox mode: two ordinary actions on one goal, a
        // review request (above) with an answered thread and one where the lead asks something, a
        // background goal with a problem, and (on the remote host) a request for a local task. Their
        // lead stays, so Done can reach it. The app injects an agent's question.
        let inbox = args.contains("--inbox")
        if inbox {
            let n = index(c, notes.id)
            c.state.goals![n].humanActions = ["Pick the release date: **Dec 4** or Dec 11. The site freeze starts on Dec 9, so Dec 11 needs a waiver from the release owner.", "Confirm the contributor list"]
            c.state.goals![n].workState = "human"
            c.state.goals![n].ledgerEntries?.append(GoalLedgerEntry(author: "Lead", authorID: mac.id, kind: "message", body: "The notes are ready. Two things need you:\n\n1. the release date (Dec 4 or Dec 11)\n2. whether the contributor list is complete", actions: c.state.goals![n].humanActions))
            let f = index(c, fix.id)
            if let g = c.state.goals![f].reviewGuides?.firstIndex(where: { $0.id == cache }) {
                c.state.goals![f].reviewGuides![g].comments[0].replies.append(ReviewReply(authorID: mac.id, authorName: "Lead", body: "One more: should an evicted key count as a miss in the hit rate, or be left out of it?", asksUser: true))
                c.state.goals![f].reviewGuides![g].unseenAt = Date()
            }
            let standing = try goal(c, mac, "Watch the nightly build", project: project, post: "Watching the nightly build.")
            let s = index(c, standing.id)
            c.state.goals![s].background = true; c.state.goals![s].automaticOwner = true
            c.state.goals![s].ownerSetupError = "The lead agent's folder is missing."
        }
        // `--post-comments` (#452): the sync review is of a pull request on GitHub, with comments
        // kept to post (on the summary, on new lines, on removed lines), an agent comment the
        // reviewer adopted and one posted earlier. The lead stays, so it can be asked to proofread
        // (no agent can start). `gh-stub` stands in for gh on both hosts: it answers for the fixture
        // repositories from `gh/` and records the reviews it is sent.
        let postComments = args.contains("--post-comments")
        if postComments {
            try GitHubStub.write(root: root, pulls: [("example/sidebar-app/7", root.appendingPathComponent("git/sidebar-app")),
                                                     ("example/server-tls/3", root.appendingPathComponent("coder/git/server-tls"))])
            let f = index(c, fix.id), g = c.state.goals![f].reviewGuides!.firstIndex { $0.id == app }!
            c.state.goals![f].reviewGuides![g].pullRequest = ReviewPullRequest(url: "https://github.com/example/sidebar-app/pull/7", number: 7)
            let v = c.state.goals![f].reviewGuides![g].latest!
            func at(_ file: String, _ side: String, _ start: Int, _ lines: [String]) -> ReviewAnchor {
                ReviewAnchor(file: file, side: side, start: start, end: start + lines.count - 1, head: v.head, lines: lines)
            }
            let store = v.steps.first { $0.title.contains("Store") } ?? v.steps[0], syncStep = v.steps.first { $0.title.contains("Sync") } ?? v.steps[v.steps.count - 1]
            try await c.postReviewComment(guideID: app, version: v.number, stepID: nil, anchor: nil, text: "Thanks, this fixes the duplicate saves I saw last week. Two small questions below.", keep: true)
            try await c.postReviewComment(guideID: app, version: v.number, stepID: store.id, anchor: at("Sources/Store.swift", "new", 3, ["    var revision = 0"]),
                                          text: "Does `revision` need to survive a relaunch? If it does, it should be saved with the items.", keep: true)
            try await c.postReviewComment(guideID: app, version: v.number, stepID: syncStep.id,
                                          anchor: at("Sources/Sync.swift", "new", 1, ["func sync(_ store: inout Store) {", "    guard !store.items.isEmpty else { return }"]),
                                          text: "nit: with `inout` every caller has to pass `&store`. Returning the new store might reads better.", keep: true)
            try await c.postReviewComment(guideID: app, version: v.number, stepID: store.id, anchor: at("Sources/Store.swift", "old", 3, ["    func save() {}"]),
                                          text: "Was anything still calling the old non-mutating `save()`?", keep: true)
            try await c.postReviewComment(guideID: app, version: v.number, stepID: syncStep.id, anchor: nil, text: "Could the sync skip be logged, so an empty store isn't a silent no-op?", keep: true)
            var agent = ReviewComment(version: v.number, stepID: syncStep.id, anchor: at("Sources/Sync.swift", "new", 2, ["    guard !store.items.isEmpty else { return }"]), authorID: mac.id,
                                      body: "An empty store is never synced now, so deleting the last item won't reach the server.")
            agent.authorName = "Lead"; agent.kind = "issue"; agent.adoptedAt = Date()
            c.state.goals![f].reviewGuides![g].comments.append(agent)
            let earlier = try await c.postReviewComment(guideID: app, version: v.number, stepID: nil, anchor: nil, text: "First pass: the approach looks right to me.", keep: true)
            if let e = c.state.goals![f].reviewGuides![g].comments.firstIndex(where: { $0.id == earlier.id }) {
                c.state.goals![f].reviewGuides![g].comments[e].postedAt = Date().addingTimeInterval(-3600)
                c.state.goals![f].reviewGuides![g].comments[e].postedURL = "https://github.com/example/sidebar-app/pull/7#pullrequestreview-1"
                c.state.goals![f].reviewGuides![g].comments[e].resolvedAt = Date().addingTimeInterval(-3600)
            }
        }
        try c.acknowledgeInbox(mac.id, ids: (c.state.supervisorUpdates ?? []).map(\.id))
        let mid = c.state.sessions.firstIndex { $0.id == mac.id }!
        c.state.sessions[mid].archived = !(inbox || postComments)
        c.state.settings.remoteHosts = [RemoteHostConfig(id: "coder-sim", name: "Coder sim",
            command: "YMUXD_DATA='\(root.path)/coder/ymuxd' YMUXD_HOST_NAME=coder-sim YMUX_MOVE_HOME='\(root.path)/coder' "
                + (postComments ? "YMUX_GH_EXECUTABLE='\(root.path)/gh-stub' " : "") + "'\(ymuxd)' connect")]
        if args.contains("--fresh-lead") {
            for i in c.state.goals!.indices { c.state.goals![i].automaticOwner = true }
            c.state.goals![index(c, fix.id)].background = true
        }
        try c.persist("fixture.review_sidebar")

        // The remote host: ymuxd's state folder, with projects under its own data folder.
        let (r, remoteProject) = try coordinator(root.appendingPathComponent("coder/ymuxd/state"), projects: root.appendingPathComponent("coder/ymuxd/projects"), project: "Server")
        let host = lead(r, project: remoteProject)
        let tls = try goal(r, host, "Upgrade the server's TLS", project: remoteProject, post: "Moved the server to TLS 1.3.")
        _ = try await ProbeReviewGuides.save(r, lead: host, goalID: tls.id, worktree: root.appendingPathComponent("coder/git/server-tls").path, base: "main", summary: "TLS 1.3 with modern ciphers only.",
                                             title: names ? "TLS 1.3 with modern ciphers" : nil)
        if many { _ = try goal(r, host, "Rotate the backup keys", project: remoteProject, post: "Rotated the keys on the staging host.") }
        for g in r.state.goals!.indices {
            r.state.goals![g].unseenUpdateAt = nil
            if args.contains("--marks") { r.state.goals![g].completionEvidence = "First pass recorded." }
            if noReviews { r.state.goals![g].reviewGuides = nil }
            if noReviews || reviewsRead {
                for i in (r.state.goals![g].reviewGuides ?? []).indices { r.state.goals![g].reviewGuides![i].unseenAt = nil }
                r.state.goals![g].unseenReplyAt = nil
            }
        }
        try r.acknowledgeInbox(host.id, ids: (r.state.supervisorUpdates ?? []).map(\.id))
        r.state.sessions[r.state.sessions.firstIndex { $0.id == host.id }!].archived = true
        // `--groups` (#373): the remote host's goal is starred too, so Starred has both hosts' goals
        // before the upgrade and the Starred group gets them after it.
        if args.contains("--groups") { r.state.goals![index(r, tls.id)].starred = true }
        if args.contains("--fresh-lead") {
            r.state.goals![index(r, tls.id)].automaticOwner = true
            r.state.goals![index(r, tls.id)].background = true
        }
        if inbox {
            let t = index(r, tls.id)
            r.state.goals![t].localTasks = [LocalTask(id: "inbox-local-task", goalID: tls.id, sessionID: host.id, requester: "Lead", title: "Download the DNS zone file from the registrar portal",
                                                      brief: "Sign in to the registrar's portal in your browser, export the zone file for example.com and send it back.", why: "The portal only allows logins from a residential IP; this host can't reach it.")]
        }
        if postComments, let t = r.state.goals?.firstIndex(where: { $0.id == tls.id }), let guide = r.state.goals![t].reviewGuides?.first, let v = guide.latest {
            r.state.goals![t].reviewGuides![0].pullRequest = ReviewPullRequest(url: "https://github.com/example/server-tls/pull/3", number: 3)
            r.state.sessions[r.state.sessions.firstIndex { $0.id == host.id }!].archived = false
            try await r.postReviewComment(guideID: guide.id, version: v.number, stepID: v.steps.first?.id, anchor: ReviewAnchor(file: "server.conf", side: "new", start: 2, end: 2, head: v.head, lines: ["ciphers modern"]),
                                          text: "Which clients did you check still connect with only the modern ciphers?", keep: true)
        }
        try r.persist("fixture.review_sidebar")
        print("GOALS fix=\(fix.id) notes=\(notes.id) ship=\(ship.id) api=\(api.id) tidy=\(tidy.id) remote=\(tls.id)")
        print(root.appendingPathComponent("data").path)
    }
}
