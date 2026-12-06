import Foundation
import YmuxCore

extension Probe {
    /// A goal with a long discussion like a real troubleshooting one (#261): many
    /// posts, some screens long, with Markdown tables, code blocks and lists, and
    /// two open requests. It reproduces the phone's table rendering and the blank
    /// screen on opening a long goal.
    @MainActor static func addLongPhoneGoal(_ c: Coordinator, managerID: String, project: URL) throws {
        let table = """
        | Address | Result | Code |
        |---|---|---|
        | studio.tail1234.ts.net | can't resolve the name | -1003 |
        | 100.75.127.22 | blocked by App Transport Security | -1022 |
        | 127.0.0.1 | connected | — |
        """
        let wide = """
        | Step | What I ran | What happened | Next |
        |:--|:--|:--|--:|
        | 1 | `tailscale status` | both devices online, direct connection | 2 |
        | 2 | `dig studio.tail1234.ts.net @100.100.100.100` | NXDOMAIN on the phone, resolves on the Mac | 3 |
        | 3 | Toggled MagicDNS in the admin console | no change after 5 minutes | 4 |
        | 4 | Connected by IP | refused by ATS before any packet left the phone | — |
        """
        var posts: [String] = []
        posts.append("""
        ## Where things stand

        The phone can't reach the Mac. I tried each address the pairing link gives:

        \(table)

        So the name doesn't resolve on the phone, and the IP is refused by iOS before it's tried.
        """)
        for n in 1...60 {
            switch n % 4 {
            case 0:
                posts.append("""
                ### Check \(n)

                \(wide)

                The direct connection is fine; only name resolution and ATS fail.
                """)
            case 1:
                posts.append((1...(8 + n)).map { "Line \($0) of the trace for attempt \(n): the resolver answered with an empty record set, so the client moved on to the next address after 2 s." }.joined(separator: "\n\n"))
            case 2:
                posts.append("""
                Log from attempt \(n):

                ```
                \((1...14).map { "2026-11-08 09:\(String(format: "%02d", $0)):11 nw_connection ws://100.75.127.22:47800 failed: -1022 (ATS)" }.joined(separator: "\n"))
                ```

                - The listener on the Mac never saw a connection.
                - Settings → Phone says "No phone has reached this Mac".
                - Tailscale's own ping works both ways.
                """)
            default:
                posts.append("Short update \(n): still the same result. I'll try the next idea.")
            }
        }
        posts.append("""
        ## Summary

        | Option | Needs | Risk |
        |---|---|---|
        | Turn ATS off for the app | nothing | plain ws:// inside the tailnet |
        | Tailscale HTTPS certificates | MagicDNS and HTTPS on | more setup |
        | Wait for MagicDNS | nothing | may never resolve |

        I recommend turning ATS off; the traffic is still WireGuard-encrypted and token-authenticated.

        ### 手机还是连不上时

        | 看到的情况 | 下一步怎么做 |
        |---|---|
        | 名字解析失败 | **先查 MagicDNS**（admin console → DNS） |
        | IP 被 ATS 拦截 | **关掉 ATS**：在 Info.plist 里设 NSAllowsArbitraryLoads，只影响这个 app，流量仍走 WireGuard 加密 |
        | 连上后又断开 | 看 Mac 上 Settings → Phone 的最后一次连接；**如果写着 wrong pairing code**，重新扫一次配对链接，再试 ws://100.75.127.22:47800 |
        | 两边都在线但 ping 不通 | **重启 Tailscale**，然后确认两台设备在同一个 tailnet 里 |
        | 一切正常 | 不用做什么 |

        Each row above is one thing to try, in order; stop at the first that works.
        """)
        let goal = try c.updateGoal(managerID: managerID, args: ["title": "Reach the Mac over Tailscale", "project_ids": [project.path],
            "detail": "Make the phone connect over Tailscale.",
            "human_actions": ["Choose how the phone should connect: **ATS off** or Tailscale HTTPS", "Check that MagicDNS is on in the admin console"],
            "ledger_message": posts[0]])
        // The goal manager created it, and its own lead writes the rest (#296), titled as a real
        // lead is ("Goal · <title>"), so the phone names its posts as it would the owner's. The goal
        // has no coordinator generation, so `/post` needn't acknowledge the lead's inbox first.
        var lead = Session(projectID: project.path, title: "Goal · " + goal.title, workspace: project.path, manager: true)
        lead.threadID = "fixture-tailscale-lead"; lead.activity = "Idle"; lead.parentID = managerID; lead.coordinatorGoalID = goal.id
        c.state.sessions.append(lead)
        guard let index = c.state.goals?.firstIndex(where: { $0.id == goal.id }) else { throw YmuxError.message("no goal") }
        c.state.goals![index].managerID = lead.id
        // Near the end, as a real goal reads (#296, #297): consecutive long lead posts, the last
        // asking for something; the owner's reply to that request, quoting it; more lead posts;
        // one of ymux's own lines; the summary.
        let ipRequest = "Try connecting by IP on the phone and tell me whether it works"
        for post in posts.dropFirst() {
            let current = c.state.goals!.first { $0.id == goal.id }!
            var args: [String: Any] = ["goal_id": goal.id, "expected_revision": current.revision, "ledger_message": post]
            if post.hasPrefix("Log from attempt 58") { args["human_actions"] = current.humanActions + [ipRequest] }
            if post.hasPrefix("## Summary") {
                c.state.goals![index].ledgerEntries?.append(GoalLedgerEntry(author: "ymux", authorID: "ymux", kind: "status", body: "Goal projects: Garden planner (primary first)."))
            }
            _ = try c.updateGoal(managerID: lead.id, args: args)
            if post.hasPrefix("Short update 7") { try c.postGoalLedgerReply(goal.id, text: "Did you try the IP address directly?") }
            // Answering the request closes it, so the goal keeps its two original requests.
            if post.hasPrefix("Log from attempt 58") {
                try c.postGoalLedgerReply(goal.id, text: "Can we skip MagicDNS and keep the IP? I'd rather not touch the admin console.", action: ipRequest)
            }
        }
    }
}
