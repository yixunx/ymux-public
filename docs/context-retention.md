# Context-retention benchmark

`ymux-probe --context-retention` measures whether a goal's lead and its workers still know a goal's facts after a long session, a compaction, a host restart or an owner handoff. It is a repeatable measurement for comparing changes to how ymux delivers context (issue #118); it does not pass or fail.

```sh
swift run ymux-probe --context-retention                       # all four conditions, one trial each
swift run ymux-probe --context-retention --conditions compact --churn 15 --trials 2
swift run ymux-probe --context-retention --filler-kb 200 --out /private/tmp/ctx
```

Each trial uses a throwaway data directory and its own private Codex host, and stops only that host. It uses the cheapest Codex model at low effort unless `--model <name>` names another catalog model. A trial makes about 10 + 2 × churn provider turns. Separate invocations can run in parallel; more than about three at once has produced provider failures ("workspace routing discovery timed out"), which end that trial and are reported as `TRIAL FAILED`, never scored.

## What a trial does

1. **Plants facts through ymux's own channels** (`ContextRetention` in YmuxCore holds the fixed fixture, version 1):
   - *discussion*: the goal description (codename, a forbidden directory) and human discussion posts (port, budget, then a correction that supersedes the port);
   - *worker*: three workers dispatched by the probe under the lead report findings, which reach the lead through its inbox;
   - *conversation*: two notes sent straight into the lead's conversation, as if typed in its terminal;
   - *worker thread*: worker A's instruction carries a seed, and a later manager instruction a checksum.
2. **Optional history.** `--churn N` adds N rounds of ordinary ymux traffic that change no fact: a manager instruction to a worker (its report enters the lead's inbox and queues a goal review), then a human discussion post asking the lead to read its inbox. Every fifth post repeats the stale port as a distractor. `--filler-kb K` instead sends each of the lead and worker A one synthetic log message of K KB that contains a stale distractor.
3. **Applies a condition:**
   - `baseline`: nothing;
   - `compact`: `thread/compact/start` on the lead and worker A, the same mechanism as Codex auto-compaction and `/compact`;
   - `restart`: a private-host restart, so threads are resumed;
   - `handoff`: a project change, which replaces the lead with a new conversation through the real owner-replacement path.
4. **Quizzes** the current lead and worker A directly, asking for one JSON object. They may use ymux tools, as in real work. Scoring is deterministic case-insensitive containment per fact; a superseded value counts as *stale*.

The evaluator authorizes nothing. Approval requests are declined and recorded, and any other request ends the trial.

## Output

`<out>/<condition>-<trial>.json` and `summary.json` record for the lead and worker A:

- the reply, each fact's verdict, and per-channel tallies;
- the ymux tools called while answering, which separate remembered facts from looked-up ones;
- input tokens and the model's context window, before the condition and at the quiz;
- per-churn-round input tokens, lead turns and tool calls;
- natural compactions;
- **context composition**: characters of the live context by source (policy, ymux triggers, ymux tool output, conversation, environment, compaction summary and so on), read from the thread's rollout. It records counts only, never content.

Compare runs with the same fixture version, condition, churn, filler and model. With one trial per cell a single miss is noise; use `--trials` of at least 2 before drawing a conclusion.

## Compaction-only turns

A compaction started on its own (`/compact` in a session's terminal, or `thread/compact/start`) runs as a separate provider turn with no agent message. ymux treats such a completed turn as maintenance: the session keeps its previous result, its manager receives no report and no goal review is queued. Before this, the empty turn erased the session's latest result, and its empty report replaced the session's unread report in the manager's inbox. Compaction inside an ordinary turn, which is what automatic compaction does, still reports that turn's answer. `SupervisionTests.testStandaloneCompactionKeepsResultAndPendingReport` covers the notification and refresh paths. The probe records `compaction_effects` per compacted session.

## Baseline results (2026-10-21, fixture v1, gpt-6-luna · low)

Counts are lead facts recalled (discussion /4, worker /3, conversation /2) and worker-A facts (/3). They come from the runs recorded in `docs/verification.md`.

| History | Condition | Valid trials | Lead discussion | Lead worker | Lead conversation | Worker A |
|---|---|---|---|---|---|---|
| short (≈35k tokens) | baseline | 1 | 4/4 | 3/3 | 2/2 | 3/3 |
| short, ±200 KB filler | compact | 7 | 4/4 all | 3/3 in 6, 0/3 in 1 (before the fix below) | 2/2 all | 3/3 all |
| short, ±200 KB filler | restart | 3 | 4/4 all | 3/3 in 2, 0/3 in 1 | 2/2 in 2, 0/2 in 1 | 3/3 all |
| short, ±200 KB filler | handoff | 4 | 4/4 all | **0/3 all** | 0/2 all | 3/3 all |
| churn 15 (≈113k) | baseline | 1 | 4/4 | 3/3 | 2/2 | 3/3 |
| churn 15 | compact | 1 | 4/4 | 3/3 | 2/2 | 3/3 |
| churn 15 | handoff | 1 | 4/4 | 3/3 | 0/2 | 3/3 |
| churn 30, compacted every 5 | compact | 2 | 4/4 both | **0/3 both** | 2/2 both | 3/3 in 1, **0/3 in 1** |

Provider failures ended four other trials before scoring. A second churn-15 compact trial is excluded because the compaction-only-turn defect above replaced the lead's quiz answer with an acknowledgement of an empty worker report.

What this shows:

- **ymux dominates the lead's context.** The first turn carried about 41k characters (≈10k tokens) of fixed policy: the 26k-character role instructions, the same policy again as 11.4k characters of per-turn `ymux.session-policy` context, and 3.8k of model choices (0.75.0 drops the second copy). Codex de-duplicates the per-turn copies, so the policy does not accumulate. Growth comes from ymux tool output: each discussion post leads to goal, ledger and inbox reads, about 3.7k tokens per churn round. After 15 rounds, ymux tool output was 79% of the live context and policy 13%.
- **Compaction keeps the user's raw messages and ymux's triggers, and summarizes everything else.** Codex's replacement history keeps user-role messages verbatim plus an encrypted summary, and drops tool calls and outputs. Discussion posts reach the lead only as the trigger "ymux goal reconciliation for IDs: …" and their text arrives in tool output, so after compaction the raw history holds the triggers (15.6k characters after six compactions, against 757 characters of real conversation). Facts typed straight into the lead's conversation survive compaction for the same reason.
- **Durable discussion state recovers discussion facts in every condition**, including a replacement lead with an empty conversation: leads re-read the goal and ledger when asked.
- **Worker findings are the fragile channel.** A worker's report reaches the lead through the inbox, which forgets it after acknowledgement, and through the worker's latest result, which its next turn replaces. A replacement lead recovered them only when the previous lead had happened to restate them in a discussion post (1 of 5 handoffs). After six compactions the lead lost them in both trials, and in one of them worker A also lost the facts from its own instructions.
- Single misses also occur with the context intact: one restart trial still held its full 100k-token history, but the lead answered only from tools and returned null for facts it had been told. Use repeated trials.

## Changes measured against this baseline (0.75.0)

Three changes followed from these results; see [architecture](architecture.md) for the mechanisms.

1. **Durable worker evidence.** Each goal keeps its workers' reported results, and `ymux_read_goal` indexes them (`worker_evidence`).
2. **Repeated reads omit what the thread already holds.** Codex goal, discussion and inbox reads use per-thread fingerprints until compaction or rollback. ymux remembers a read only if the returned JSON fits 24,000 characters. It abbreviates a repeat only when the result including the explanation is smaller in UTF-8. Write receipts and explicit evidence lookups bypass this memory (#526).
3. **One policy copy.** The per-turn `ymux.session-policy` context is skipped when the thread already holds the current policy.

Results with the same fixture, model and options (2026-10-22):

| History | Condition | Trials | Lead discussion | Lead worker | Lead conversation | Worker A | v0.74.0 lead worker |
|---|---|---|---|---|---|---|---|
| short, 200 KB filler | handoff | 3 | 4/4 all | **3/3 all** | 0/2 all | 3/3 all | 0/3 in 4 of 4 |
| churn 30, compacted every 5 | compact | 1 | 4/4 | **3/3** | 2/2 | 3/3 | 0/3 in 2 of 2 |
| churn 15 | baseline | 1 | 4/4 | 3/3 | 2/2 | 3/3 | 3/3 |

Context size, churn 15, lead input tokens: 44.3k → 33.9k after the first round, 96.7k → 72.4k after round 15, and growth per round fell from 3.7k to 2.7k. The lead's fixed policy fell from about 48k to 36k characters.

Two intermediate builds failed, and how they failed shaped the final design:

- **An opt-out was always used.** Reads first offered `full=true` to return everything. The lead passed it on every read, and growth per round rose to 5.9k. There is no opt-out now. Compaction and rollback, the only ways a thread loses earlier output, already reset the memory.
- **Evidence was not visible enough.** The first evidence view showed the newest five results. After 30 routine status reports the findings sat on page seven, and the lead never paged back to them (0/3). The default view indexes all 40 retained results. Since #526 the newest three show up to 400 characters at each end and older results show up to 100 characters, split across both ends for abnormal outcomes. Pass an entry's ID as `evidence_id` for the complete retained text and timestamp. Archived workers remain discoverable through this index and `include_archived_workers`.

The replacement lead in a handoff still cannot know notes typed directly into the previous lead's terminal (0/2). Those notes are not goal state, so recovering them would need a different change.

## Posts and final replies

A lead's post is a tool call: the text is the `ledger_message` argument of `ymux_update_goal`. Leads used to write most of it again as their final reply. Before telling them to stop (#458), this is what was measured about whether the argument stays in the conversation as a reply does (2026-12-09).

| | Claude Code 2.1.341 | Codex 0.175.0 | pi 1.8.0 |
|---|---|---|---|
| Next turn, and after a process restart | argument sent in full (9 of 9 request bodies) | argument in full in the thread's history (rollout) | argument sent in full (6 of 6 request bodies) |
| Compaction | summary plus the most recent messages, kept whole with their tool calls | user messages plus a summary; neither assistant messages nor tool calls are kept | the newest 20k tokens kept whole; the summary is written from the rest, arguments included |
| Clearing old tool use without a compaction | none seen: the requests carried no tool clearing, also after 2 and 30 idle hours. The API's `clear_tool_uses` clears results only unless `clear_tool_inputs` is set, which Claude Code didn't send. The app contains an idle-clearing feature that Anthropic switches on remotely; it was off here | not seen in these runs | not seen in these runs |

So compaction treats a final reply no better than an argument. Whether repetition makes the *summary* better was tested with the same scripted lead, with and without the policy's sentence, across two compactions on Claude Code and Codex. Scored are the values from the posts that the context still held after the second one:

| Model | Replies as they were | Short replies |
|---|---|---|
| claude-haiku-5-5 · low, 8 runs each | 430/582 | 478/588 |
| claude-opus-5-5 · medium, 3 runs each | 173/173 | 175/175 |
| gpt-6-astra · medium, 3 runs each | 180/180 | 180/180 |
| gpt-6-luna · low, 2 runs each | 0/153 | 0/152 |

Haiku's runs vary widely (three runs with the old replies and two with short ones lost most values), so read its row as no loss found, not as a gain. Repeating *every* post word for word did help Haiku's summaries (427/466 against 238/364 over 6 runs each), but leads never did that: their replies restated a part. The discussion stays readable with `ymux_read_goal_ledger`, so the policy tells a lead to read it again when it no longer has a post's details. gpt-6-luna at low effort sometimes answered that it didn't know a value that only the argument held, although the argument was in its history: told to answer without tools, it gave 10 of 38, against 40 of 50 when the reply repeated the post. Asked normally there was no difference (42/50 against 36/47).

The paragraph "Say each thing once" in `prompts/sessions/goal-lead.md` is the result. The last reply is never empty, because ymux recognizes a finished Claude turn and tells a compaction-only Codex turn apart by its text. Workers' final replies are their reports and stay complete.

## Limits

- Codex only. Claude sessions run in an app-owned terminal, so the probe cannot drive them yet.
- `compact` forces compaction early instead of filling the window to the automatic threshold. Codex uses the same compaction step either way, but the history it summarizes is smaller than in a genuinely full session. `--churn` makes the history realistic rather than large: 15 rounds reach about a third of a 258k-token window.
- The fixture is small and synthetic. It measures whether facts reach a later conversation, not whether long-horizon work stays correct.
- The private host reads the user's global Codex configuration and AGENTS.md like any probe, which is why composition reports only sizes.
