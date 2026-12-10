import Foundation
import YmuxCore

/// A stand-in for `gh` (#452) that answers the calls posting review comments makes, for the
/// fixture's own repositories only, so Dev can post without GitHub. `YMUX_GH_EXECUTABLE`
/// points ymux and its local `ymuxd` at it. Each pull request has a file of its head and state,
/// a file of its changed files with their hunks (from the fixture repository's own diff), and
/// the reviews and review comments it was sent. Every call is logged to `gh-calls.log`.
/// Files the capture writes change what it does: `gh/fail-post` refuses the next post (HTTP
/// 422), `gh/lose-answer` records the next post and then fails as a lost answer would.
enum GitHubStub {
    static func write(root: URL, pulls: [(name: String, repository: URL)]) throws {
        let folder = root.appendingPathComponent("gh"), fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, repository) in pulls {
            let key = name.replacingOccurrences(of: "/", with: "_")
            let head = try GoalMoveGit.run(repository.path, ["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let pr: Object = ["number": Int(name.split(separator: "/").last ?? "0") ?? 0, "state": "open", "head": ["sha": head]]
            try JSONSerialization.data(withJSONObject: pr).write(to: folder.appendingPathComponent(key + ".pr.json"))
            var lines: [String] = []
            for file in try GoalMoveGit.run(repository.path, ["diff", "--name-only", "main...HEAD"]).split(separator: "\n").map(String.init) {
                let diff = try GoalMoveGit.run(repository.path, ["diff", "main...HEAD", "--", file])
                guard let start = diff.range(of: "\n@@") else { continue }
                var patch = String(diff[diff.index(after: start.lowerBound)...])
                if patch.hasSuffix("\n") { patch.removeLast() }
                let entry: Object = ["filename": file, "status": "modified", "patch": patch]
                lines.append(String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self))
            }
            try (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent(key + ".files.jsonl"), atomically: true, encoding: .utf8)
        }
        let script = #"""
        #!/bin/bash
        # gh stand-in for ymux's review posting fixture (#452). Not GitHub.
        dir="$(cd "$(dirname "$0")" && pwd)/gh"
        printf '%s\n' "$*" >> "$dir/../gh-calls.log"
        args=" $* "
        pull="$(printf '%s' "$args" | sed -nE 's#.*repos/([^/]+)/([^/]+)/pulls/([0-9]+).*#\1_\2_\3#p')"
        case "$args" in
          *" api user "*) echo octocat ;;
          *" --method POST "*)
            body="$(cat)"
            if [ -f "$dir/fail-post" ]; then rm -f "$dir/fail-post"; echo 'gh: Validation Failed (HTTP 422)' >&2; exit 1; fi
            count=$(cat "$dir/$pull.reviews.jsonl" 2>/dev/null | wc -l | tr -d ' ')
            url="https://github.com/$(printf '%s' "$pull" | sed -E 's#^([^_]+)_(.+)_([0-9]+)$#\1/\2/pull/\3#')#pullrequestreview-$((count + 100))"
            printf '%s' "$body" > "$dir/$pull.last-review.json"
            /usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(json.dumps({"body": d.get("body",""), "html_url": sys.argv[2]}))' "$body" "$url" >> "$dir/$pull.reviews.jsonl"
            /usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); [print(json.dumps({"body": c["body"], "html_url": sys.argv[2]})) for c in d.get("comments",[])]' "$body" "$url" >> "$dir/$pull.comments.jsonl"
            if [ -f "$dir/lose-answer" ]; then rm -f "$dir/lose-answer"; echo 'gh: connection reset' >&2; exit 1; fi
            echo "{\"html_url\": \"$url\"}" ;;
          *"/reviews?"*) cat "$dir/$pull.reviews.jsonl" 2>/dev/null; true ;;
          *"/comments?"*) cat "$dir/$pull.comments.jsonl" 2>/dev/null; true ;;
          *"/files?"*) cat "$dir/$pull.files.jsonl" ;;
          *"/pulls/"*) cat "$dir/$pull.pr.json" ;;
          *) echo "gh stub: unexpected call: $*" >&2; exit 1 ;;
        esac
        """#
        let stub = root.appendingPathComponent("gh-stub")
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
    }
}
