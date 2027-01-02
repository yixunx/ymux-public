# Inline apps

An agent can show a small interactive app in its reply ([#356](https://github.com/yixunx/ymux/issues/356)). For example, you can compare mockups side by side, explore a chart or timeline, adjust parameters in a simulation or decide which of 70 projects to archive. On the Mac, click **Open in Panel** in the discussion to run the app beside it ([#530](https://github.com/yixunx/ymux/issues/530)). On iPhone, tap its card in the discussion to open a full-screen pane ([#357](https://github.com/yixunx/ymux/issues/357)). On both devices the app runs in a sandbox with no network and talks to ymux only through `window.ymux`.

Where: a goal's Artifacts, a goal's discussion (the lead's `ledger_message`), the goal manager's answers and quick chat's answers (Mac and iPhone). Review threads don't show apps yet.

## For agents

Agents don't carry these details on every turn ([#394](https://github.com/yixunx/ymux/issues/394)). Their instructions say when an app fits and that `ymux_guide` with topic `inline_apps` has the details: the block, `window.ymux`, the sandbox and the limits below. The guide is built from `InlineApp`'s limits and its list of the bridge's members, which a test compares with the page, so it can't drift. The goal manager, goal leads and quick chat have the tool.

1. Write one self-contained `.html` file: inline `<script>` and `<style>` only, data and images (as `data:` URLs) inside the file.
2. Put a fenced block in the saved reply (`ledger_message`, or the final answer of the goal manager or quick chat):

   ````markdown
   ```ymux-app
   {"path":"/absolute/path/app.html","title":"Archive candidates","height":420}
   ```
   ````

   `path` is the file's real absolute path on the host that runs the agent, with no symbolic link in it (on macOS `/private/tmp/…`, not `/tmp/…`). `title` and `height` (120–1600 points, default 420) are optional. Use a responsive layout that fills the available width and height as the Mac panel resizes. `height` is a hint for clients that show the app inline. Up to 4 apps per message.
3. ymux copies the file into the discussion's folder when it saves the entry. Later changes to the file show only after the user's **Reload app source**.
4. To ask the user to answer in the app with a request in `human_actions`, add `"action"` to the block: the request's 0-based index in the same call's `human_actions`, or in the goal's current list when the call doesn't send one ([#484](https://github.com/yixunx/ymux/issues/484)). ymux writes the request's text into the block as `request` when it saves the entry. While that request is open, the app's sent message is the user's reply to it: the request closes, as with a typed reply or a fixed answer, and the lead's inbox names the request it answers. Once the request is answered, removed or reworded, a Send is an ordinary reply and no other request changes. An index that names no line is reported in `app_actions_dropped`, and the app's Send is an ordinary reply. Without `action`, a Send is an ordinary reply, as before.

`docs/examples/inline-app-archive-review.html` is a complete app: 70 projects in groups, keep or archive and a note each, saved as the user goes, and one Send with every choice. Copy it and replace `ITEMS`.

### Save an app to a goal

For a reusable practice deck or checklist, call `ymux_update_goal` with a title and one of `app`, `url`, `path` or `worktree` per artifact. For example,

```json
{"add_artifacts":[{"title":"Practice","app":"/absolute/path/cards.html","description":"Daily drills"}]}
```

The host reads a nonempty, self-contained `.html` or `.htm` file (up to 10 MiB, no symlinks). A matching `ymux-app` block in the same call or a live discussion entry shares the snapshot and its `state.json`. You can also pass the saved snapshot path of an app on this goal. The artifact works without a discussion post. Its Send posts an ordinary reply to the discussion, even if a discussion card links to a request.

Use the source path, snapshot or ID from `ymux_read_goal` to pin, unpin, finish, unfinish or remove it. Re-adding the same path preserves added, pin and finish dates. Unchanged HTML preserves choices. Changed HTML replaces the artifact's copy and leaves earlier discussion copies available. To keep both versions in Artifacts, add a new path and use `finish_artifacts` on the old one. Editing the label and description preserves the app. Reload explicitly replaces the shared copy and resets choices for all its live references.

### `window.ymux`

| | |
|---|---|
| `ymux.state` | The JSON value the app last saved for this message, or `null`. |
| `ymux.setState(value)` | Saves a JSON value (at most 256 KiB), kept with the message on the host that owns the discussion: the Mac and the phone see the same state, also after a restart. Call it on every change; ymux writes it shortly after the last call. Returns a promise. |
| `ymux.theme`, `ymux.onThemeChange(callback)` | `{dark, background, text, secondaryText, accent, border, font, monoFont, fontSize}`. The same values are CSS variables: `--ymux-background`, `--ymux-text`, `--ymux-secondary-text`, `--ymux-accent`, `--ymux-border`, `--ymux-font`, `--ymux-mono-font`, `--ymux-font-size`. A `ymux:themechange` event also fires on `window`. |
| `ymux.sendMessage({text, data, title})` | Asks the user, showing the text and the data. They can **Send** it, **Put in Reply Box** or **Cancel**; the promise resolves to `"sent"`, `"composer"` or `"cancelled"`. A sent message is the user's own reply: `text`, then `data` as a ` ```ymux-app-result ` JSON block, at most 32,000 characters together. It reaches the agent as any reply does (a goal's lead gets it in its inbox with `origin=user`), or as the reply to the request the block's `action` names while that request is open. The app can't start a turn without the user. |
| `ymux.openLink(url)` | Asks the user, then opens an `http`, `https` or `mailto` link. A click on a link in the app does the same. |
| `ymux.ready` | Resolved: everything above is there when the app's scripts run. |
| `ymux.title`, `ymux.version` | The block's title, and the bridge's version. |

### What the sandbox doesn't allow

No network of any kind: `fetch`, XHR, WebSocket, EventSource, beacons, preconnect and preload hints, and images, fonts, scripts or stylesheets from URLs all fail. No navigation (links, forms, `location`, refresh) except links to a place in the page (`#id`), no new windows, iframes, workers or WebRTC, no `eval`, no `alert`/`confirm`/`prompt` (they return at once), no context menus, no camera or microphone, no cookies or storage shared with anything else. File pickers return nothing on the Mac; on the iPhone the system picker opens, and only a file the user picks reaches the app (which can't send it anywhere but in a message the user confirms). The app can't reach ymux's pages, schemes (`ymux-ledger:`, `ymux-asset:`), files or other apps. A network option may come later; there is none now.

## For the user

- On the Mac, **Open in Panel** opens the right panel even when collapsed. Drag the divider to resize it. **Stop** saves your choices and **Run** resumes the app. Press Esc, close the app or select the page’s agent to return to the agent. Switching apps or discussions, leaving the app for another panel or collapsing the panel also saves and stops it. Up to three apps can run across windows. Opening a fourth stops the one used longest ago.
- On iPhone, an app's card shows **Open** or **Continue** if it has saved state. Tap it to run the app full screen. Use Back or swipe from the left edge to return to the same place in the discussion. Leaving the pane stops the app and saves its latest choices. **Send** and **Put in Reply Box** return you to the discussion. **Cancel** keeps the app open.
- **Reload** (the panel header on Mac, **Reload app source** in the ⋯ menu on iPhone) copies the agent's file again and clears its saved state. On iPhone, tap the card again to start the new copy.
- Editing the agent's message keeps the app's copy. Changing the block (its title, height or path) starts the state over; removing the block or deleting the message releases its copy. Other live entries, artifacts (including finished ones) and pending Undo tokens keep the copy and its state. Clearing the goal manager or quick chat removes theirs.
- Each message's apps are copied into the discussion's folder (in a vault, `_ymux/goals/assets/`, which Obsidian syncs): up to 4 × 10 MiB per message, and a new copy on each Reload. There is no total quota yet.
- When the agent's request asks you to answer in an app, the app's **Send** answers that request and it leaves your list. The confirmation says so.
- A remote goal's app is copied and kept on its host. A Mac or phone connected to an older ymux or `ymuxd` shows a note to update it instead of the app.

## How it works

docs/architecture.md, "Inline apps", has the data flow and the sandbox; docs/host-api.md, "Inline apps", the host API.
