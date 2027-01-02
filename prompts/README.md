# What ymux tells agents

These Markdown files are the instructions and guides ymux sends. They're compiled into the app and `ymuxd`, so an edit here is a change to what agents get in the next build.

**To read**, open a complete example under "What it gets". **To change** something, edit the source file beside it (or say what you'd like changed, naming the example).

The root Goal Manager discovers app actions on the host through `ymux_app_action`. Keep individual action schemas out of the session prompt. Follow the [app-action parity principle](../docs/architecture.md#goal-manager-app-action-parity-principle) when the UI or host changes.

## Sessions

A session gets its stable instructions via its provider's system/developer prompt mechanism (`--append-system-prompt-file` on Claude Code, `developerInstructions` on Codex, `before_agent_start` system prompt sections on Pi, and `_meta.antigravity.systemPrompt.append` on Antigravity; #522). Because they live in the system prompt, they survive compaction and are refreshed at an idle turn boundary only when the text changes: a new ymux version, or for the goal manager an edit to the routing instructions. They never depend on a goal's state; what applies only sometimes is in a guide.

| Session | What it gets | Source |
| --- | --- | --- |
| Goal manager | [goal-manager](rendered/sessions/goal-manager.md) | [sessions/goal-manager.md](sessions/goal-manager.md) |
| Subordinate manager (started with `ymux_start_manager`) | [subordinate-manager](rendered/sessions/subordinate-manager.md) | [sessions/subordinate-manager.md](sessions/subordinate-manager.md) |
| Goal lead | [goal-lead](rendered/sessions/goal-lead.md) | [sessions/goal-lead.md](sessions/goal-lead.md) |
| Worker | [on Claude Code](rendered/sessions/worker-claude-code.md), [on Codex](rendered/sessions/worker-codex.md), [on Pi](rendered/sessions/worker-pi.md), [on Antigravity](rendered/sessions/worker-agy.md) | [sessions/worker.md](sessions/worker.md) |
| Quick chat | [quick-chat](rendered/sessions/quick-chat.md) | [sessions/quick-chat.md](sessions/quick-chat.md) |
| Side chat (Ask aside on a goal) | [side-chat](rendered/sessions/side-chat.md) | [sessions/side-chat.md](sessions/side-chat.md) |

The examples are for Claude Code. Codex, Pi and Antigravity workers have a different sentence about background commands. Pi and Antigravity also add their own notes. A standalone agent, one that belongs to no goal, gets nothing.

Added at the end:

| When | What it gets | Source |
| --- | --- | --- |
| Every session on a remote Linux host (`ymuxd`) | [linux-server](rendered/notes/linux-server.md) | [notes/linux-server.md](notes/linux-server.md) |
| Every session on Pi | the last paragraph of [the Pi worker's](rendered/sessions/worker-pi.md) | [notes/pi.md](notes/pi.md) |
| Antigravity session | the last paragraph of [the Antigravity worker's](rendered/sessions/worker-agy.md) | [notes/agy.md](notes/agy.md) |

## Guides

An agent reads a guide when its work needs it; its instructions, or a line in a prompt, say when.

| Guide | Who reads it, and when | What it gets | Source |
| --- | --- | --- | --- |
| `ymux_guide` `inline_apps` | managers, lead, quick chat: before it shows an interactive app | [inline-apps](rendered/guides/inline-apps.md) | [guides/inline-apps.md](guides/inline-apps.md) |
| `ymux_guide` `pr_review` | managers, lead: before it reviews someone else's pull request | [pr-review](rendered/guides/pr-review.md) | [guides/pr-review.md](guides/pr-review.md) |
| `ymux_guide` `review_comments` | managers, lead: before it answers comments on a guided review | [review-comments](rendered/guides/review-comments.md) | [guides/review-comments.md](guides/review-comments.md) |
| `ymux_guide` `background_goals` | managers, lead: before it closes a background goal or asks the user for anything on it | [background-goals](rendered/guides/background-goals.md) | [guides/background-goals.md](guides/background-goals.md) |
| `ymux_guide` `goal_routing` | managers, lead: before it chooses the project of a goal that has none | [goal-routing](rendered/guides/goal-routing.md) | [guides/goal-routing.md](guides/goal-routing.md) |
| Writing a guided review | a lead's or manager's first `ymux_review_diff` for a checkout returns it | [review-writing](rendered/guides/review-writing.md) | [guides/review-writing.md](guides/review-writing.md) |

## Tools

[rendered/tools.md](rendered/tools.md) has every tool's description and parameters, which also carry rules. Its source is the Swift code, where each description sits beside the parameters and checks it describes.

## Shared parts

Included by the files above, so one edit changes every place.

| File | In |
| --- | --- |
| [shared/manager-goals.md](shared/manager-goals.md) | goal manager, subordinate manager |
| [shared/manager-workers.md](shared/manager-workers.md) | goal manager, subordinate manager |
| [shared/goal-review.md](shared/goal-review.md) | both managers, lead |
| [shared/goal-completion.md](shared/goal-completion.md) | both managers, lead |
| [shared/goal-link.md](shared/goal-link.md) | both managers, lead |
| [shared/session-end.md](shared/session-end.md) | both managers, lead |
| [shared/inline-apps-pointer.md](shared/inline-apps-pointer.md) | both managers, lead, quick chat |
| [shared/routing-rules.md](shared/routing-rules.md) | `goal_routing` guide; leads in older Codex conversations |
| [shared/lead-routing.md](shared/lead-routing.md) | `goal_routing` guide; [notes/older-codex-routing.md](notes/older-codex-routing.md) |

## Markers

Everything between `{%` and `%}` is ymux's; the rest is sent as it is, blank lines included.

| Marker | Meaning |
| --- | --- |
| `{%# … %}` | A note for whoever edits the file. Not sent. |
| `{%= goal_id %}` | A placeholder: ymux puts the value in. |
| `{% if triggers %}` … `{% else %}` … `{% endif %}` | One text or the other. `{% if not … %}` is the reverse. |
| `{% include shared/goal-link %}` | The text of another file. `name="text"` after it sets a placeholder in that file. |

A note, `if`, `else` or `endif` alone on its line takes the line with it. `{{timestamp}}` in the managers' text isn't a marker: agents write it in a scheduled goal's title.

### Conditions

Which tools the conversation has. They're on for Claude Code, Pi and new Codex conversations. A Codex conversation keeps the tools it started with, so in one that started before a tool existed its condition is off; `/clear` ends that. The [goal manager](rendered/older-codex/goal-manager.md), [lead](rendered/older-codex/goal-lead.md) and [quick chat](rendered/older-codex/quick-chat.md) with all of them off, and what such a [lead gets while it routes its goal](rendered/older-codex/goal-lead-routing.md) (a subordinate manager's differs in the same places as the goal manager's):

| Condition | On when the conversation has |
| --- | --- |
| `guide_tool` | `ymux_guide` |
| `guide_topics` | its topics `review_comments`, `background_goals` and `goal_routing` |
| `app_artifacts` | app field in ymux_update_goal artifact entries |
| `action_choices` | `action_choices` in `ymux_update_goal` |
| `triggers` | `ymux_list_triggers` and `ymux_propose_trigger` |
| `delete_reviews` | `ymux_delete_reviews` |
| `reopen_goal` | `ymux_reopen_goal` |
| `forward_message` | `ymux_forward_message` |
| `app_action` | `ymux_app_action` (goal manager only) |
| `schedule_tools` | the scheduled goal tools (managers) |
| `remote_host_tools` | the remote host tools (managers) |
| `project_archive_tools` | `ymux_set_project_archived` (managers) |
| `denied_calls` | `denied_calls` in `ymux_update_goal`; also off on a remote host whose Mac app can't allow a denied call |

Not about tools:

| Condition | On when |
| --- | --- |
| `claude_code` | the worker runs on Claude Code |
| `answers_requests` | the app's block can be in a goal's discussion |
| `routing_instructions`, `goal_summary` | there is such a text |

### Placeholders

| Placeholder | Value |
| --- | --- |
| `goal_id`, `generation`, `session_id` | the goal, which of its leads this is (1, 2, …), and the session itself |
| `manager_id` | the session a worker or subordinate manager reports to |
| `routing_instructions` | the user's routing instructions, from Settings |
| `goal_summary` | the goal's title, status, projects, description and open requests when the side chat was opened |
| `place` | where that session puts an inline app |
| `host_name`, `projects_folder` | the remote host, and where its projects are |
| `app_block`, `result_block`, `theme_variables`, `default_height`, `minimum_height`, `maximum_height`, `state_kib`, `message_characters`, `file_mib`, `apps_per_message` | inline apps' format and limits (`InlineApp`) |
| `media_count`, `media_mb`, `picture_mb`, `video_mb` | limits on pictures and videos in a guided review (`ReviewMedia`) |

## Changing a prompt

1. Edit the source file, not `rendered/`.
2. Run `scripts/render-prompts.sh` and commit what it changes in `rendered/`: that diff is what agents will see. A test fails while it's out of date.
3. Run `scripts/run-tests.py`: some tests check that a rule which must not be missed is still there.

A new file needs a case in `loader/Prompt.swift` and a line here; a new placeholder or condition also needs its value where the text is made (`Coordinator.instructions`, `Coordinator.promptToolConditions`) and a line above. The tests name what's missing.

## Not here

Messages about one event are built in Swift from that event's data, with a sentence or two of fixed text. [docs/automatic-messages.html](../docs/automatic-messages.html) says when agents get them.

| Message | In `Sources/YmuxCore` |
| --- | --- |
| A goal to review, a user's reply | `Goals.swift`, `DirectReplies.swift` |
| Messages between sessions, the goal manager's inbox | `Inbox.swift`, `ManagerInbox.swift`, `CrossGoalMessages.swift` |
| Review comments, replies, update and proofreading requests | `ReviewTools.swift` |
| A change on a watched pull request, issue list or trigger | `PullRequestWatching.swift`, `IssueWatching.swift`, `TriggerWatching.swift` |
| A guide to read for this prompt | `AgentGuides.swift` |
| A model change, a goal that moved to another host | `ModelSwitch.swift`, `GoalMoveImport.swift` |
| Quick chat's hand-off to the goal manager | `QuickChat.swift` |
| A local task on the owner's Mac | `LocalTasks.swift`, `LocalTaskRunner.swift` |
| `AGENTS.md` in a new project without a template | `ProjectInstructions.swift` |
