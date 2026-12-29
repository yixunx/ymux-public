import Foundation

extension TerminalCLITransport {
    static let plugin = #"""
    // Where the person's own prompts come from (PromptAuthor.swift, #381). Claude Code stamps
    // the origin. Every other prompt is its own, and it doesn't send a dropped one again.
    const personOrigins = \#(jsonText(PromptAuthor.personOrigins));
    function fromPerson(e) { return e.origin ? personOrigins.includes(e.origin.kind) : !e.isMeta; }
    let currentTurn = null;
    // Concurrent tools can receive the same offer. Record it only when the
    // result is about to return to the main loop, after the last await. Repeat
    // the receipt on subsequent requests and in the durable turn-end report.
    const receivedInput = new Set();
    let inputAck;
    function stepNote(value, turnId) {
      if (!value.inputID) return value.text;
      if (!turnId || turnId !== currentTurn || !value.text || receivedInput.has(value.inputID)) return;
      receivedInput.add(value.inputID);
      inputAck = value.inputID;
      return value.text;
    }
    let lastStartedTurn = null;
    let output = "";
    let polling = false;
    let submitting = false;
    // The user's prompts from their phone (#396) that Claude Code hasn't started a turn with yet.
    let phonePrompts = 0;
    let lastCommand = null;
    let configuration = {};
    const completedTurns = [];
    // The last turn that ended here, with its conversation: the next saved turn end names it (#384).
    let lastEndedTurn = null;
    let checkpointing = false;
    let completing = false;
    // Texts of messages Claude Code has queued but not yet delivered.
    const queuedTexts = new Map();
    function pendingQueued() { return [...queuedTexts.values()].reduce((sum, n) => sum + n, 0); }
    // Delivered messages whose queue record hasn't arrived yet.
    const deliveredTexts = new Set();
    // Claude Code starts a turn by itself for a message it queued, and takes the
    // message out of the queue (prompt.submit with no turnId) before turn.start:
    // milliseconds, or as long as the person's hooks take (#378). Until then a
    // prompt submitted here would only wait behind that turn. This is when to
    // stop expecting the turn: a shell stopped in /tasks queues a notification
    // that starts none, so a queued message counts for a short time only.
    let turnDueBy = 0;
    const turnDueDelay = 5000;
    // How long a phone's prompt waits for its turn to start before it counts as held for the next one.
    const phonePromptWait = 2000;
    function expectTurn(ms) { turnDueBy = Math.max(turnDueBy, Date.now() + ms); }
    function turnStarting() { return !currentTurn && Date.now() < turnDueBy; }
    // Marks a message Claude Code starts a turn with as delivered. Its queue door
    // fires once: before this when it was queued during a turn, after this when
    // the session was idle. (Delivered into a running turn, the door fires again.)
    function delivered(e) {
      if (skipNotice(e.text)) return;
      const count = queuedTexts.get(e.text) || 0;
      if (count > 1) queuedTexts.set(e.text, count - 1); else if (count) queuedTexts.delete(e.text);
      // Prompts the person, a host or a plugin submits have no queue record of their own.
      else if (!['composer', 'bridge', 'sdk', 'plugin'].includes(e.origin && e.origin.kind)) deliveredTexts.add(e.text);
    }
    // Prompts that are about to start a turn, and what the person typed during one and
    // Claude Code hasn't delivered yet: together they say who the next turn is from.
    let turnStarters = [];
    const typedWaiting = new Set();
    // Whether a turn's text holds a message whole: Claude Code can join several, a line apart.
    function holds(text, part) { return !!part && ('\n' + text + '\n').includes('\n' + part + '\n'); }
    // What started this turn when it wasn't the person. A turn whose text doesn't match,
    // such as one ymux submitted at the same moment, isn't counted as Claude Code's own.
    function takeTurnStarter(text) {
      const typed = [...typedWaiting].filter(waiting => holds(text, waiting));
      for (const waiting of typed) {
        typedWaiting.delete(waiting);
        // It left the queue by starting this turn, with no record of its own.
        const count = queuedTexts.get(waiting) || 0;
        if (count > 1) queuedTexts.set(waiting, count - 1); else queuedTexts.delete(waiting);
      }
      if (typed.length) return undefined;
      if (turnStarters.some(starter => starter.person)) { turnStarters = []; return undefined; }
      const own = turnStarters.filter(starter => starter.command || holds(text, starter.text));
      turnStarters = turnStarters.filter(starter => !own.includes(starter));
      return own.length ? own[own.length - 1].kind : undefined;
    }
    // Background work this conversation started and Claude Code hasn't reported
    // ended: task ID → description. A managed plugin can send `classic.Stop`
    // past this plugin's tier, so Stop can't be the only report (#272): tasks
    // are added from tool results, removed by their end notifications, and the
    // whole list goes to ymux whenever it changes. Stop, when it runs, replaces it.
    const backgroundTasks = new Map();
    // IDs whose end notification arrived; a short task can end before its tool call returns.
    const endedTasks = new Set();
    let reportedBackground = null;
    // What this conversation scheduled for itself (#390): job ID → {id, recurring, prompt,
    // nextFireAt}, and the next wakeup of a self-paced /loop under its own ID. Followed the
    // same way: from tool results, and replaced by Stop when it runs.
    const schedules = new Map();
    const wakeupID = 'wakeup';
    // Complete lists name a wakeup by a job ID, which the tool that set it never says.
    const wakeupPrompts = new Set();
    // Why these lists may not be all there is. Work counts as none only when this is empty,
    // so anything whose result doesn't say what it left running goes in here until Stop, the
    // only complete list, has run. --resume restores jobs, so a conversation this process
    // didn't follow from its start is unknown too, unless ymux kept what the last one knew.
    const unknownWork = new Set();
    const unfollowed = 'earlier turns weren’t followed';
    // A plugin loaded again in its process: background work of that process may be running too,
    // which no list of schedules can rule out.
    const reloadedWork = 'this process was followed only in part';
    // The conversation's last message while no turn runs.
    let lastRow = null;
    // Tools that leave nothing running, or whose results say what they left (below).
    const followedTools = new Set(['AskUserQuestion', 'Agent', 'Bash', 'BashOutput', 'CronCreate', 'CronDelete', 'CronList', 'Edit', 'EnterPlanMode', 'EnterWorktree', 'ExitPlanMode', 'ExitWorktree', 'Glob', 'Grep', 'KillShell', 'ListMcpResourcesTool', 'LSP', 'Monitor', 'MultiEdit', 'NotebookEdit', 'Read', 'ReadMcpResourceDirTool', 'ReadMcpResourceTool', 'ReportFindings', 'ScheduleWakeup', 'Skill', 'SubagentHandback', 'TaskCreate', 'TaskGet', 'TaskList', 'TaskOutput', 'TaskStop', 'TaskUpdate', 'TodoWrite', 'ToolSearch', 'WebFetch', 'WebSearch', 'Workflow', 'Write']);
    // Typed commands that start nothing by themselves.
    const followedCommands = new Set(['clear', 'compact', 'config', 'context', 'copy', 'cost', 'effort', 'export', 'fast', 'help', 'hooks', 'mcp', 'memory', 'model', 'permissions', 'rename', 'status', 'tasks', 'theme', 'usage']);
    let compacting = 0;
    // The permission mode at the last turn's end, when Claude Code told this plugin.
    let permissionMode = null;
    let reportedMode = null;
    let reportedRow = null;
    // Until when prompts from ymux are refused because it's about to stop this process.
    let quiescingUntil = 0;
    function quiescing() { return Date.now() < quiescingUntil; }
    function schedule(job) {
      const id = job.recurring === false && wakeupPrompts.has(job.prompt) ? wakeupID : job.id;
      schedules.set(id, {id, recurring: job.recurring !== false, prompt: String(job.prompt || '').slice(0, 200), ...(typeof job.nextFireAt === 'number' ? {nextFireAt: job.nextFireAt} : {})});
    }
    // A complete list of what's scheduled, from wherever it comes: earlier turns don't matter for
    // schedules any more. It says nothing about background work.
    function replaceSchedules(jobs) {
      schedules.clear();
      for (const job of jobs) schedule(job);
      unknownWork.delete(unfollowed);
    }
    // The task a tool call left running, from its result record.
    function startedTask(e, record) {
      if (!record || typeof record !== 'object') return null;
      // A synchronous subagent's backgrounded command ends with it and sends no notification.
      if (e.tool === 'Bash' && record.backgroundTaskId && !record.backgroundEndsWithFinalResponse) return {id: record.backgroundTaskId, description: e.description || e.command || 'shell'};
      if (e.tool === 'Agent' && (record.status === 'async_launched' || record.status === 'remote_launched')) return {id: record.agentId || record.taskId, description: record.description || e.description || 'subagent'};
      if (e.tool === 'Monitor' && record.taskId) return {id: record.taskId, description: e.description || 'monitor'};
      if (e.tool === 'Workflow' && record.taskId && !record.error) return {id: record.taskId, description: record.workflowName || 'workflow'};
      return null;
    }
    // Waits for work for a second at most; it goes on after that.
    const brieflyLimit = 1000;
    async function briefly($, work) {
      const done = (async () => { try { await work(); } catch (_) {} })();
      let timer = null;
      const limit = new Promise(resolve => { try { timer = $.clock.after(brieflyLimit, resolve); } catch (_) { resolve(); } });
      await Promise.race([done, limit]);
      try { timer.cancel(); } catch (_) {}
    }
    // One report at a time, so a slow one can't arrive after a newer one; what changes
    // meanwhile is one more report after it.
    let sendingBackground = null, nextBackground = null;
    function reportBackground($) {
      if (sendingBackground) {
        nextBackground = nextBackground || sendingBackground.catch(() => {}).then(() => { nextBackground = null; return reportBackground($); });
        return nextBackground;
      }
      sendingBackground = (async () => { try { await sendBackground($); } finally { sendingBackground = null; } })();
      return sendingBackground;
    }
    async function sendBackground($) {
      const taskIds = [...backgroundTasks.keys()], tasks = [...backgroundTasks.values()];
      const work = {schedules: [...schedules.values()], unknown: [...unknownWork]};
      const threadId = await $.session.id();
      const key = JSON.stringify([threadId, taskIds, tasks, work]);
      if (key === reportedBackground) return;
      await request($, 'background', {threadId, tasks, taskIds, ...work});
      reportedBackground = key;
    }
    // What the heartbeat adds when it's new and no turn runs: a turn's end mustn't wait for more requests.
    function settledWork() {
      if (currentTurn || completing) return {};
      return {...(lastRow === null || lastRow === reportedRow ? {} : {row: lastRow}),
        ...(permissionMode === null || permissionMode === reportedMode ? {} : {permissionMode: permissionMode.mode, permissionModeThread: permissionMode.threadId, permissionModeAge: Date.now() - permissionMode.at})};
    }
    // Notes where the conversation ends now, for the next process to tell whether it was followed.
    async function noteRow($) {
      try { const rows = await $.session.messages({last: 1}); lastRow = rows.length ? rows[0].uuid || '' : ''; }
      catch (_) { lastRow = null; }
    }
    function trackSchedules(e, record) {
      if (e.tool === 'CronCreate' && record.id) schedule({id: record.id, recurring: record.recurring, prompt: e.prompt, nextFireAt: record.nextFireAt});
      else if (e.tool === 'CronDelete' && record.id) { schedules.delete(record.id); if (record.endedLoopWakeup) schedules.delete(wakeupID); }
      else if (e.tool === 'CronList' && Array.isArray(record.jobs)) {
        // Claude asked for the whole list. It names a wakeup by an ID of its own.
        replaceSchedules(record.jobs.map(job => ({...job, recurring: job.recurring === true})));
      } else if (e.tool === 'ScheduleWakeup' && record.stopped) schedules.delete(wakeupID);
      else if (e.tool === 'ScheduleWakeup' && record.scheduledFor) {
        wakeupPrompts.add(e.prompt);
        schedule({id: wakeupID, recurring: false, prompt: e.prompt, nextFireAt: record.scheduledFor});
      }
      else return false;
      return true;
    }
    // What a tool call may have left running or scheduled that its result doesn't name.
    function unknownFrom(e, record, result) {
      if (result && result.deny !== undefined) return null;
      // An MCP tool can go on as a background task; nothing in its result says so reliably.
      if (e.tool.startsWith('mcp__')) return result && (result.isReadOnly || result.isError) ? null : 'mcp: ' + e.tool;
      if (!followedTools.has(e.tool)) return 'tool: ' + e.tool;
      // A failed call answers with text.
      if (typeof record === 'string' || (result && result.isError)) return null;
      const known = {
        Agent: r => ['completed', 'async_launched'].includes(r.status) || (r.status === undefined && !!r.content),
        Monitor: r => !!r.taskId, Workflow: r => !!r.taskId && r.status !== 'remote_launched' || !!r.error,
        CronCreate: r => !!r.id, CronDelete: r => !!r.id, CronList: r => Array.isArray(r.jobs),
        ScheduleWakeup: r => !!r.stopped || !!r.scheduledFor, Bash: () => true
      }[e.tool];
      return !known || (record && typeof record === 'object' && known(record)) ? null : 'tool: ' + e.tool;
    }
    // Claude Code ran a job: one that runs once is over. A wakeup's prompt arrives expanded.
    function scheduleFired(text) {
      const job = [...schedules.values()].find(job => job.prompt && text.startsWith(job.prompt));
      const wakeup = schedules.get(wakeupID);
      if (job) { if (!job.recurring) schedules.delete(job.id); }
      else if (wakeup && !(wakeup.nextFireAt > Date.now() + 1500)) schedules.delete(wakeupID);
    }
    // Calls that auto mode's classifier denied (#477): ymux only hears of them. The result goes back
    // to the agent as Claude Code gave it, and the classifier decides about every later try.
    const denialPrefix = 'Permission for this action was denied by the Claude Code auto mode classifier';
    // Running calls that Claude Code let through. `tool.run` never fires for a refused one, so a
    // tool that only prints a denial's words isn't taken for one.
    const letThrough = new Set();
    // The calls ymux has a denial of, to tell it when one of them runs.
    let deniedCalls = new Set();
    const deniedCallLimit = 8000;
    // What the user would allow: the tool and its input, without what a Bash call has beside its command.
    function callText(e) {
      const {tool, tool_use_id: _call, agentId: _agent, requestMeta: _meta, ...given} = e, input = {};
      const aside = tool === 'Bash' ? ['description', 'timeout', 'run_in_background'] : [];
      for (const key of Object.keys(given).sort()) {
        if (!aside.includes(key) && !(key === 'dangerouslyDisableSandbox' && given[key] === false)) input[key] = given[key];
      }
      const text = JSON.stringify({tool, input});
      return text.length <= deniedCallLimit ? text : JSON.stringify({tool, long: text.length, start: JSON.stringify(input).slice(0, 500)});
    }
    // Tells ymux of a denial, or that a denied call ran after all. Returns ymux's note for the agent.
    async function noteDenial($, e, result) {
      const ran = letThrough.has(e.tool_use_id);
      const text = !ran && result && result.ref !== undefined && result.isError && typeof result.text === 'string' ? result.text : '';
      if (text.startsWith(denialPrefix)) {
        const call = callText(e), reason = text.slice(denialPrefix.length).split(/\.? If you have other tasks/)[0].replace(/^[.\s]*(Reason:\s*)?/, '');
        const known = await request($, 'denied-call', {threadId: await $.session.id(), call, reason: reason.slice(0, 500)});
        if (known.id) deniedCalls.add(call);
        return known.note || null;
      }
      if (ran && deniedCalls.size) {
        const call = callText(e);
        if (deniedCalls.delete(call)) await request($, 'denied-call-ran', {threadId: await $.session.id(), call});
      }
      return null;
    }
    async function trackToolResult($, e, result) {
      const record = result && result.result;
      const unknown = unknownFrom(e, record, result);
      if (unknown) unknownWork.add(unknown);
      if (record && typeof record === 'object') trackSchedules(e, record);
      const task = startedTask(e, record);
      if (task && task.id && !endedTasks.has(task.id)) backgroundTasks.set(task.id, task.description);
      if (e.tool === 'TaskStop' && record && record.task_id) { endedTasks.add(record.task_id); backgroundTasks.delete(record.task_id); }
      await reportBackground($);
    }
    // Claude Code says once per process when a link above this plugin sent an
    // event past it, in a queued notification ("ymux: its classic.Stop hook was
    // skipped. "<plugin>" ...") or a notice ("ymux: classic.Stop hook skipped: ...").
    // That notification, for this plugin or any other, starts no turn: the next prompt takes it
    // along (2.1.332, measured for #390). It's no message for the agent, so it isn't counted as
    // queued, and ymux's prompts aren't held for it.
    const skipNoticePattern = new RegExp(\#(jsonText(ClaudeTurnHistory.skippedHookNotice)));
    function skipNotice(text) { return skipNoticePattern.test(text || ''); }
    // A field of a Claude Code <task-notification>, such as its task ID or status.
    function notificationField(text, name) {
      const match = text.startsWith('<task-notification>') ? text.match(new RegExp('<' + name + '>([^<]*)</' + name + '>')) : null;
      return match ? match[1].trim() : '';
    }
    function textOf(message) {
      const content = message && message.content;
      return typeof content === 'string' ? content : (content || []).map(block => block.text || '').join('');
    }
    async function reportSkippedHook($, text) {
      const match = text.match(/\bymux: (?:its )?(classic\.[A-Za-z]+|session\.compact) hook (?:was )?skipped(?:\. "([^"]+)"|: ([^\n<]*))?/);
      if (!match) return;
      try { await request($, 'hook-skipped', {threadId: await $.session.id(), event: match[1], by: (match[2] || match[3] || '').trim()}); } catch (_) {}
    }
    let reportingContext = false;
    const contextReports = [];
    // Per-prompt transient context (e.g. goal manager waiting inbox) that isn't part of the
    // session's stable system prompt (`--append-system-prompt-file`), in a block of its own.
    function contextBlock(text) { return text ? '\n\n<ymux-application-context>\n' + text + '\n</ymux-application-context>' : ''; }
    async function reportContext($) {
      if (reportingContext) return;
      reportingContext = true;
      try {
        while (contextReports.length) {
          await request($, 'context', contextReports[0]);
          contextReports.shift();
        }
      } finally { reportingContext = false; }
    }
    // Tool calls that haven't returned, in start order: call → tool. A dialog
    // Claude Code opens for a call (an approval, computer-use's app access, an
    // MCP server's question) holds that call until the person answers.
    const runningTools = new Map();
    // Claude Code's Notification types for a dialog that waits for the person,
    // with the request's title. It notifies about 6 s after the dialog opens.
    // Other types (idle_prompt, auth_success, elicitation_response, …) don't
    // mean anything is blocked.
    const dialogNotifications = {permission_prompt: 'Approval needed', worker_permission_prompt: 'Approval needed', elicitation_dialog: 'Input needed', elicitation_url_dialog: 'Input needed', agent_needs_input: 'Input needed'};
    // What a dialog is filed under while no tool call is open.
    const sessionDialog = 'Claude Code dialog';
    let sessionDialogOpen = false;
    // Tools that always open a dialog of their own and return once it's
    // answered. Classic hooks can be skipped (#272), so a call that is still
    // running after this long counts as waiting even without a Notification.
    const promptingTools = ['mcp__computer-use__request_access'];
    const promptingToolDelay = 3000;
    // The server of the MCP question last asked; its Notification doesn't say.
    let elicitingServer = null;
    // Approvals and questions that are open now, by call. ymux shows each one and may answer
    // it while Claude Code shows its own dialog: whoever answers first counts.
    const callInputs = new Map(), dialogs = new Map();
    let dialogCount = 0;
    function openDialog(call, fields) {
      let dialog = dialogs.get(call);
      // One call can ask more than once.
      if (!dialog || !dialog.open) dialogs.set(call, dialog = {id: (typeof call === 'string' ? call : 'dialog') + '.' + Date.now() + '.' + ++dialogCount, open: true, fields: {}});
      Object.assign(dialog.fields, fields);
      return dialog;
    }
    // Dialogs that are over, by ID, until ymux knows: nothing else would take a subagent's from it.
    const unclosed = new Set();
    // Not awaited where a tool is about to run: ymux may be slow to answer.
    async function closeDialog($, call) {
      const dialog = dialogs.get(call);
      if (!dialog) return;
      dialogs.delete(call); dialog.open = false; unclosed.add(dialog.id);
      await tellClosed($, dialog.id);
    }
    async function tellClosed($, id) {
      try { await request($, 'attention-resolved', {dialogId: id}); unclosed.delete(id); }
      catch (error) { if (!error.transport) unclosed.delete(id); }
    }
    // What a lost request should have told ymux, with the heartbeat.
    async function resendDialogs($) {
      for (const id of [...unclosed]) await tellClosed($, id);
      for (const dialog of dialogs.values()) if (dialog.open && dialog.unsent) await showDialog($, dialog);
    }
    // The call an approval is for: PermissionRequest names only the tool, its input and the
    // agent, and two subagents can ask for the same command at once. Each approval gets a call of
    // its own, so an answer can't go to another one's. Where several calls fit, such as the same
    // command twice at once, the approval isn't filed under a guess: starting that one would
    // close a dialog another one waits for. It gets an object with the calls it may be for.
    function callOf($, tool, input, agentId) {
      const text = JSON.stringify(sorted(input)), asked = call => { const dialog = dialogs.get(call); return !!dialog && dialog.open && dialog.asked; };
      // A call that runs already waits for no approval.
      const same = [...callInputs].filter(([call, known]) => known.tool === tool && !letThrough.has(call)), exact = same.filter(([, known]) => JSON.stringify(sorted(known.input)) === text);
      const mine = calls => calls.filter(([, known]) => known.agentId === agentId);
      // The last two: an agent named otherwise in one of the events, and input that a hook changed.
      const own = mine(exact), fitting = [own, exact, mine(same)].find(calls => calls.length) || [], call = fitting.length === 1 ? fitting[0][0] : null;
      if (call !== null && own.length) {
        // One call can ask more than once: its earlier approval was answered in the terminal.
        for (const key of sharedDialogs(call)) if (key.calls.size === 1) closeDialog($, key);
        if (asked(call)) closeDialog($, call);
        return call;
      }
      return call !== null && !asked(call) ? call : {calls: new Set(fitting.map(([call]) => call))};
    }
    // The approvals that may be for this call.
    function sharedDialogs(call) { return [...dialogs].filter(([key, dialog]) => key.calls && key.calls.has(call) && dialog.open).map(([key]) => key); }
    // This call no longer waits. An approval that may be for several is over once none of them does.
    async function settleCall($, call) {
      const over = sharedDialogs(call).filter(key => { key.calls.delete(call); return !key.calls.size; });
      await Promise.all([call, ...over].map(key => closeDialog($, key)));
    }
    function sorted(value) {
      if (Array.isArray(value)) return value.map(sorted);
      if (!value || typeof value !== 'object') return value;
      return Object.fromEntries(Object.keys(value).sort().map(key => [key, sorted(value[key])]));
    }
    // Shows a dialog in ymux without waiting for an answer.
    async function showDialog($, dialog) {
      dialog.unsent = false;
      try { await request($, 'dialog', {...dialog.fields, dialogId: dialog.id}); } catch (error) { dialog.unsent = !!error.transport; }
    }
    // Waits for ymux's answer to an open dialog; null once it's over another way. ymux holds each
    // request for a while (Claude Code allows 30 s), and requests in flight don't use up the
    // hook's 10 seconds. Only the first request, or one ymux asks for, carries the fields.
    async function holdDialog($, dialog) {
      let failures = 0, known = false;
      while (dialog.open) {
        let value;
        try { value = await request($, 'dialog', {...(known ? {} : dialog.fields), dialogId: dialog.id, hold: true}); failures = 0; }
        catch (error) { if (!error.transport || ++failures >= 3) return null; continue; }
        if (value.closed) return null;
        known = !value.unknown;
        if (value.answer) return dialog.open ? value.answer : null;
      }
      return null;
    }
    // Answers AskUserQuestion from its own call, so it also works where a managed plugin sends
    // classic events past this one. Returning closes Claude Code's dialog.
    async function askUser($, e, next, call) {
      const dialog = openDialog(call, {tool: e.tool, input: {questions: e.questions}, agentId: e.agentId, answerable: true});
      const native = next(e);
      const answered = holdDialog($, dialog).then(answer => answer && answer.answers ? answer : new Promise(() => {}));
      const first = await Promise.race([native.then(result => ({result})), answered]);
      if (!first.answers) return first.result;
      native.catch(() => {});
      const annotations = {};
      for (const question of e.questions || []) {
        const chosen = (question.options || []).find(option => option.label === first.answers[question.question]);
        if (chosen && chosen.preview) annotations[question.question] = {preview: chosen.preview};
      }
      return {result: {questions: e.questions, answers: first.answers, ...(Object.keys(annotations).length ? {annotations} : {})}};
    }
    // The latest running call of an MCP server's tools, as Claude Code names them.
    function serverTool(server) {
      const prefix = 'mcp__' + String(server || '').replace(/[^A-Za-z0-9_-]/g, '_') + '__';
      return server ? [...runningTools.values()].filter(tool => tool.startsWith(prefix)).pop() || null : null;
    }
    // The call a dialog belongs to: the latest one still running.
    function blockedTool() { return [...runningTools.values()].pop() || null; }
    async function raiseDialog($, tool, title) {
      if (!tool) { tool = sessionDialog; sessionDialogOpen = true; }
      try { await request($, 'attention', {tool, title}); } catch (_) {}
    }
    // A dialog outside any call is over once Claude Code moves on.
    async function settleSessionDialog($) {
      if (!sessionDialogOpen) return;
      sessionDialogOpen = false;
      try { await request($, 'attention-resolved', {tool: sessionDialog}); } catch (_) {}
    }
    // ymux keeps the beginning and end of a long reply (#186); send enough of both.
    function clipAnswer(text) { return text.length <= 200000 ? text : text.slice(0, 100000) + '\n\n[…]\n\n' + text.slice(-100000); }
    async function request($, path, body) {
      let response;
      try {
        response = await $.http.fetch(connection.url + '/' + path, {
          method: 'POST', headers: {'Authorization':'Bearer ' + connection.token, 'Content-Type':'application/json'}, body: JSON.stringify({...body, starting: turnStarting(), binding: connection.binding})
        });
      } catch (error) {
        const failure = new Error(String(error && error.message || error));
        failure.transport = true;
        throw failure;
      }
      if (!response.ok) throw new Error('ymux connection failed');
      const value = JSON.parse(response.text);
      if (value.error) throw new Error(value.error);
      return value;
    }
    // Both tool requests are idempotent: ymux starts a call once and keeps its
    // result. A single request that times out (Claude Code gives up after 30 s,
    // for example while ymux is briefly busy) is sent again rather than ending
    // a long call such as an inbox wait (#180). ymux's own errors are final.
    async function retrying(send) {
      for (let attempt = 1; ; attempt++) {
        try { return await send(); }
        catch (error) {
          if (attempt >= 3 || !error.transport) throw error;
        }
      }
    }
    // session.end still sees the old ID. Only once the Clear command returns does
    // Claude expose the new one. Report the pair together, before acknowledging
    // the button or returning from a typed /clear. A refused command has no end.
    let clearing = null;
    async function runClear($, run) {
      if (clearing) return run();
      const clear = {threadId: await $.session.id()};
      clearing = clear;
      try { return await run(); }
      finally {
        clearing = null;
        if (clear.ended) {
          const event = {kind: 'ended', reason: 'clear', threadId: clear.threadId};
          try { event.nextThreadId = await $.session.id(); } catch (_) {}
          try { await request($, 'event', event); } catch (_) {}
        }
      }
    }
    async function snapshot($) {
      if (checkpointing) throw new Error('A Claude checkpoint is already in progress; retry after it settles');
      checkpointing = true;
      try {
        const threadId = await $.session.id();
        const text = JSON.stringify({threadId, messages: await $.session.messages()});
        const {uploadId} = await request($, 'checkpoint-start', {threadId});
        let index = 0;
        for (let offset = 0; offset < text.length;) {
          let end = Math.min(text.length, offset + 65536);
          // Do not split a UTF-16 surrogate pair across independently encoded requests.
          if (end < text.length && text.charCodeAt(end - 1) >= 0xD800 && text.charCodeAt(end - 1) <= 0xDBFF) end--;
          await request($, 'checkpoint-chunk', {threadId, uploadId, index, text: text.slice(offset, end)});
          offset = end; index++;
        }
        await request($, 'checkpoint-finish', {threadId, uploadId, count: index});
      } finally { checkpointing = false; }
    }
    // Saves a turn's end where ymux finds it if this process is gone before ymux answers
    // (#384): one file per turn, which ymux deletes once it has recorded the turn. A failed
    // or slow write never holds up the turn's end.
    async function saveTurnEnd($, event) {
      if (!connection.turnEnds || !/^[A-Za-z0-9-]{1,64}$/.test(event.turnId || '')) return;
      await briefly($, async () => { await $.fs.write(connection.turnEnds + '/' + event.turnId + '.json', JSON.stringify(event)); });
    }
    // The row of the prompt that starts this turn, which says where the turn begins in the
    // conversation's history if its end is lost (#384).
    async function promptRow($) {
      try {
        const rows = await $.session.messages({last: 1}), row = rows[rows.length - 1];
        return row.role === 'user' && !(row.toolResults || []).length ? row.uuid : undefined;
      } catch (_) { return undefined; }
    }
    // Claude Code's own list of what's scheduled, asked only before a stop when earlier turns
    // weren't followed (#390, approved by the owner): through $.tool.call, so the tool hooks of every
    // plugin above this one see it. Refused, failed or of another shape: it stays unknown, and it
    // isn't asked again another way. It can't tell about background tasks.
    async function listSchedules($) {
      if (!unknownWork.has(unfollowed)) return;
      let answer;
      try { answer = await $.tool.call({tool: 'CronList'}); } catch (_) { return; }
      const jobs = answer && answer.deny === undefined && answer.result && answer.result.jobs;
      if (!Array.isArray(jobs) || !jobs.every(job => job && typeof job.id === 'string')) return;
      replaceSchedules(jobs.map(job => ({...job, recurring: job.recurring === true})));
      try { await reportBackground($); } catch (_) {}
    }
    // What Claude Code is doing now, for a safe stop (#390). What can't be found out is left out.
    async function quiesceReport($) {
      const ask = async work => { try { const value = await work(); return value === null ? undefined : value; } catch (_) { return undefined; } };
      const draft = await ask(async () => (await $.prompt.read()).text);
      const surfaces = await ask(() => $.session.surfaces());
      const threadId = await $.session.id();
      // Last, after everything that waits.
      const idle = !currentTurn && !submitting && !phonePrompts && !completing && !checkpointing && !completedTurns.length && !turnStarting() && !compacting;
      return {idle, draft, surfaces, queued: pendingQueued(), compacting: compacting > 0, runningTools: runningTools.size,
        tasks: [...backgroundTasks.values()], schedules: [...schedules.values()], unknown: [...unknownWork],
        permissionMode: permissionMode && permissionMode.threadId === threadId ? permissionMode.mode : undefined};
    }
    async function flushCompletions($) {
      while (completedTurns.length) {
        const event = completedTurns[0];
        await request($, 'event', event);
        if (completedTurns[0] === event) completedTurns.shift();
      }
    }
    // Once, outside session.start, which Claude Code waits for.
    let introduced = false;
    async function introduce($) {
      if (introduced) return;
      introduced = true;
      try { await reportBackground($); } catch (_) {}
      // ymux waits for this process before it starts another on the conversation; a wrapper
      // script's own PID isn't Claude Code's (#390).
      try {
        const answer = await $.process.run(['/bin/sh', '-c', 'echo $PPID']);
        const pid = parseInt(answer.stdout, 10);
        if (pid > 1) await request($, 'process', {pid});
      } catch (_) {}
    }
    async function poll($) {
      if (polling) return;
      polling = true;
      let current = null;
      try {
        await introduce($);
        try { await reportContext($); } catch (_) { /* Retried on the next poll; a stale record only resends. */ }
        await resendDialogs($);
        await flushCompletions($);
        const threadId = await $.session.id(), mode = permissionMode, row = lastRow, settled = settledWork();
        const idle = !currentTurn && !submitting && !phonePrompts && !completing && !checkpointing && !completedTurns.length && !turnStarting() && !compacting;
        const value = await request($, 'poll', {threadId, turnId: currentTurn, inputAck, output, ...settled, idle});
        if ('row' in settled) reportedRow = row;
        if ('permissionMode' in settled) reportedMode = mode;
        configuration = value.configuration;
        const command = value.command;
        if (completing || checkpointing) return;
        if (!command || command.id === lastCommand) return;
        lastCommand = command.id;
        // Answered below, or handed to Claude Code (a prompt) and answered when that settles.
        current = command;
        if (command.operation === 'interrupt') {
          if (currentTurn) await $.turn.abort({turnId: currentTurn});
          current = null; await request($, 'ack', {id: command.id, result: {}});
        } else if (command.operation === 'snapshot') {
          await snapshot($);
          current = null; await request($, 'ack', {id: command.id, result: {path: connection.snapshot}});
        } else if (command.operation === 'quiesce') {
          // Set first: nothing ymux sends can start a turn while this looks around.
          quiescingUntil = Date.now() + Math.max(0, Math.min(Number(command.milliseconds) || 0, 10000));
          if (!currentTurn && !submitting && !phonePrompts && !turnStarting()) await listSchedules($);
          const report = await quiesceReport($);
          if (!report.idle) quiescingUntil = 0;
          current = null; await request($, 'ack', {id: command.id, result: report});
        } else if (command.operation === 'release') {
          quiescingUntil = 0;
          current = null; await request($, 'ack', {id: command.id, result: {}});
        } else if (quiescing() && ['prompt', 'clear', 'verbatim'].includes(command.operation)) {
          throw new Error('Claude is about to be stopped; ' + command.operation + ' was not carried out');
        } else if (command.operation === 'verbatim') {
          // What the user typed on their phone (#396), as if typed here: exactly their text, read
          // bare (asUser), with no application context. Only this path submits asUser; ymux's own
          // prompts stay the plugin's. Claude Code holds it behind a running turn, as typed text,
          // and starts its turn when it can; ymux's own prompts wait until it has.
          phonePrompts++; current = null;
          if (!currentTurn) expectTurn(turnDueDelay);
          const submitted = (async () => $.prompt.submit({text: command.text, asUser: true}))().then(result => ({result}), error => ({error}))
            .then(outcome => { phonePrompts--; return outcome; });
          $.clock.after(1, async () => {
            let answer;
            try {
              const first = await Promise.race([submitted, new Promise(resolve => $.clock.after(phonePromptWait, () => resolve(null)))]);
              if (first && first.error) throw first.error;
              if (first && first.result && first.result.drop) throw new Error(first.result.drop);
                  answer = {id: command.id, result: first ? {turn: {id: lastStartedTurn}} : {queued: true}};
            } catch (error) {
              answer = {id: command.id, error: String(error)};
              // It starts no turn: ymux's own prompts needn't wait for one.
              if (!currentTurn && !pendingQueued()) turnDueBy = 0;
            }
            try { await request($, 'ack', answer); } catch (_) {}
          });
        } else if (command.operation === 'prompt' || command.operation === 'clear') {
          if (currentTurn || submitting || phonePrompts || turnStarting()) throw new Error(command.operation === 'prompt' ? 'Claude is busy; prompt was not submitted' : 'Claude is busy; the conversation was not cleared');
          submitting = true; current = null;
          $.clock.after(1, async () => {
            let answer;
            try {
              if (command.operation === 'prompt') {
                // The goal manager's mail goes in only over an empty prompt box: the user may be typing there (#393).
                if (command.emptyPromptBox === true) {
                  let box;
                  try { box = (await $.prompt.read()).text; } catch (_) {}
                  if (box !== '') throw new Error("There's text in the prompt box, or it can't be read; the prompt was not submitted");
                }
                const result = await $.prompt.submit({text: (command.human ? 'The user submitted through ymux:\n' : '') + command.text + contextBlock(command.promptContext)});
                if (result.drop) throw new Error(result.drop);
                answer = {id: command.id, result: {turn: {id: lastStartedTurn}}};
              } else {
                // The goal manager's Clear (#280): what /clear typed in the terminal does.
                // A mod runs slash commands with $.command.run; $.prompt.submit refuses them.
                const result = await runClear($, () => $.command.run({command: 'clear'}));
                if (result && result.drop) throw new Error(result.drop);
                answer = {id: command.id, result: {}};
              }
                } catch (error) { answer = {id: command.id, error: String(error)}; }
            finally { submitting = false; }
            try { await request($, 'ack', answer); } catch (_) {}
          });
        }
      } catch (error) {
        // Only a command this heartbeat took can have failed here, and only before it was carried
        // out: a prompt that's still being submitted is answered when it settles.
        if (current) {
          try { await request($, 'ack', {id: current.id, error: String(error)}); } catch (_) {}
        }
      } finally { polling = false; }
    }
    export function register(on) {
      on('session.start', async ($, e, next) => {
        const threadId = await $.session.id();
        const value = await request($, 'ready', {threadId, features: ['quiesce', 'cronList', 'emptyPromptBox', 'verbatim', 'dialogs']});
        configuration = value.configuration;
        deniedCalls = new Set(value.deniedCalls || []);
        await noteRow($);
        if (value.reloaded) unknownWork.add(reloadedWork);
        else if (lastRow === null) unknownWork.add(unfollowed);
        else if (lastRow !== '') {
          // Not a new conversation: what the last process knew counts if nothing was said since.
          if (value.work && value.work.row === lastRow) {
            for (const job of value.work.schedules) schedules.set(job.id, job);
            for (const reason of value.work.unknown) unknownWork.add(reason);
          } else unknownWork.add(unfollowed);
        }
        // All at once (#427): each register reconnects the plugin's MCP server with the tools so far
        // and waits for its tool to be listed, so registering one at a time made Claude Code redraw
        // the conversation's earlier ymux calls for seconds after a resume.
        await Promise.all(value.tools.map(tool => $.tool.register({...tool, isDeferred: false})));
        $.clock.every(400, async () => { await poll($); });
        try { await snapshot($); } catch (_) { /* Native history remains available; control must stay connected. */ }
        return next(e);
      });
      on('prompt.submit', async ($, e, next) => {
        const startsTurn = e.turnId === undefined, lastTurn = lastStartedTurn, person = fromPerson(e);
        if (e.origin && e.origin.kind === 'scheduled-trigger') scheduleFired(e.text || '');
        const starter = {person, kind: e.origin && e.origin.kind || 'unknown', text: e.text, command: !!e.command};
        let entered = false;
        if (startsTurn) {
          delivered(e);
          if (!turnStarting()) turnStarters = [];
          turnStarters.push(starter); expectTurn(60000);
        } else if (person) typedWaiting.add(e.text);
        // A subagent's hand-back has one queue record, after it was delivered into the turn (2.1.331).
        else if (!queuedTexts.has(e.text)) delivered(e);
        try {
          await settleSessionDialog($);
          const threadId = await $.session.id();
          let value = {};
          try {
            value = await request($, 'prompt', {threadId, text: e.text, origin: e.origin, isMeta: e.isMeta, turnId: e.turnId, pending: pendingQueued()});
            configuration = value.configuration;
          } catch (error) { if (person) throw error; }
          const result = await next({...e, context: [...(e.context || []), value.promptContext].filter(Boolean)});
          entered = !result.drop;
          return result;
        } finally {
          // Its turn may have started, and even ended, before next(e) resolved.
          if (startsTurn && lastStartedTurn === lastTurn) turnDueBy = entered ? Date.now() + turnDueDelay : 0;
          if (!entered) { turnStarters = turnStarters.filter(other => other !== starter); typedWaiting.delete(e.text); }
        }
      }).catch(($, e, next) => fromPerson(e) ? {drop: 'ymux is unavailable or changing this session. Reconnect before submitting.'} : next(e));
      on('turn.start', async ($, e, next) => {
        if (e.agentId !== undefined) return next(e);
        receivedInput.clear(); inputAck = undefined;
        currentTurn = e.turnId; lastStartedTurn = e.turnId; output = ""; turnDueBy = 0;
        permissionMode = null;
        // A command typed with `!` isn't a tool call, so one sent to the background isn't seen.
        if ((e.text || '').startsWith('<bash-')) unknownWork.add('shell');
        const threadId = await $.session.id();
        await request($, 'event', {kind: 'started', threadId, turnId: e.turnId, text: e.text, startedBy: takeTurnStarter(e.text || ''), pending: pendingQueued(), row: await promptRow($)});
        return next(e);
      });
      on('turn.step', async function* ($, e, next) {
        if (e.agentId !== undefined) return yield* next(e);
        const stream = next({...e, model: configuration.model, effort: configuration.effort || undefined});
        for await (const chunk of stream) {
          if (chunk.kind === 'text') output = (output + chunk.text).slice(-24000);
          yield chunk;
        }
        return await stream.result;
      });
      on('turn.complete', async ($, e, next) => {
        if (e.agentId !== undefined) return next(e);
        completing = true;
        // Whatever fails below, ymux's commands must not wait for this turn's end for good (#391).
        try {
        if (currentTurn === e.turnId) currentTurn = null;
        // A message still in the queue starts the next turn.
        if (pendingQueued()) expectTurn(turnDueDelay);
        // ymux clears the session's requests when the turn completes.
        sessionDialogOpen = false;
        for (const [call, dialog] of dialogs) if (!dialog.fields.agentId) { dialog.open = false; dialogs.delete(call); }
        // Saved before any request: each can take 30 s when ymux doesn't answer (#384).
        const threadId = await $.session.id();
        const ended = {kind: 'completed', threadId, turnId: e.turnId, inputAck, answer: clipAnswer(e.answer || ''), aborted: e.isAborted, reason: e.reason, model: e.usage ? e.usage.model : '', previous: lastEndedTurn && lastEndedTurn.threadId === threadId ? lastEndedTurn.turnId : ''};
        lastEndedTurn = {threadId, turnId: e.turnId};
        await saveTurnEnd($, ended);
        // Report background work before the turn's end, as Stop does, so its
        // report carries the background note (#272). Subagents follow Claude
        // Code's own list: one resumed by a message, or one that ended unnoticed.
        try {
          for (const agent of await $.agent.list()) {
            if (['pending', 'running', 'waiting'].includes(agent.status)) {
              if (backgroundTasks.has(agent.id) || endedTasks.delete(agent.id)) backgroundTasks.set(agent.id, backgroundTasks.get(agent.id) || agent.description || agent.type);
            } else if (['completed', 'failed', 'killed'].includes(agent.status)) backgroundTasks.delete(agent.id);
          }
        } catch (_) {}
        await noteRow($);
        try { await reportBackground($); } catch (_) { /* The next change or turn end sends the list again. */ }
        completedTurns.push(ended);
        try { await flushCompletions($); } catch (_) { /* The heartbeat retries this idempotent event. */ }
        try { await snapshot($); }
        catch (_) { return {text: 'ymux could not save its conversation checkpoint. Native Claude history is retained; retry the checkpoint before switching providers.'}; }
        } finally { completing = false; }
        return next(e);
      });
      on('tool.call', async ($, e, next) => {
        const turnId = e.agentId === undefined ? currentTurn : null;
        if (!e.tool.startsWith('mcp__ymux__')) {
          await settleSessionDialog($);
          const call = e.tool_use_id || {};
          const {tool: _name, tool_use_id: _id, agentId: _loop, requestMeta: _request, ...input} = e;
          runningTools.set(call, e.tool); callInputs.set(call, {tool: e.tool, input, agentId: e.agentId});
          let prompting = null;
          if (promptingTools.includes(e.tool)) {
            try { prompting = $.clock.after(promptingToolDelay, () => { if (runningTools.has(call)) raiseDialog($, e.tool, 'Approval needed'); }); } catch (_) {}
          }
          let result, notes = [];
          try {
            result = e.tool === 'AskUserQuestion' ? await askUser($, e, next, call) : await next(e);
            // Subagents' calls count too: Claude Code lists their background work under the main loop.
            try { await trackToolResult($, e, result); } catch (_) { /* Sent again with the next change. */ }
            try { notes = [await noteDenial($, e, result)]; } catch (_) { /* The agent reports the denial in its own words. */ }
          } finally {
            runningTools.delete(call); callInputs.delete(call); letThrough.delete(call);
            if (prompting) { try { prompting.cancel(); } catch (_) {} }
            await settleCall($, call);
            // An approval no known call fits is over by the end of its agent's next call of the tool.
            for (const [key, dialog] of [...dialogs]) if (key.calls && !key.calls.size && dialog.fields.tool === e.tool && dialog.fields.agentId === e.agentId) await closeDialog($, key);
            try { await request($, 'attention-resolved', {tool: e.tool}); } catch (_) {}
          }
          if (e.agentId === undefined && result && result.deny === undefined) {
            try {
              const value = await request($, 'next-step-mail', {threadId: await $.session.id(), turnId, inputAck});
              notes.push(stepNote(value, turnId));
            } catch (_) { /* Unconfirmed user input stays pending on the host. */ }
          }
          notes = notes.filter(Boolean);
          return notes.length ? {...result, context: [...(result.context || []), ...notes]} : result;
        }
        const id = e.tool_use_id;
        // Only the tool's own arguments: the event also carries Claude Code's tool, tool_use_id,
        // agentId and requestMeta, which a tool that checks its argument names refuses (#395).
        const {tool: _tool, tool_use_id: _call, agentId: _agent, requestMeta: _meta, ...args} = e;
        await retrying(() => request($, 'tool', {id, name: e.tool.slice('mcp__ymux__'.length), arguments: args}));
        // ymux holds each 'result' request until the tool finishes or a short
        // wait passes. A hook's 10-second budget counts its own time, including
        // $.clock.sleep, but not requests in flight, so long tools never exhaust it.
        const step = turnId ? {threadId: await $.session.id(), turnId} : {};
        while (true) {
          const value = await retrying(() => request($, 'result', {id, ...step, inputAck}));
          if (value.result) {
            const text = (value.result.contentItems || []).map(item => item.text || '').join('\n');
            const note = stepNote(value, turnId);
            if (!value.result.success) return {deny: note ? text + '\n\n' + note : text};
            return note ? {result: text, context: [note]} : {result: text};
          }
        }
      }).catch(($, e, next) => next.called ? next(e) : ({deny: 'ymux could not return this tool result (' + (next.error ? next.error.kind + (next.error.message ? ': ' + next.error.message : '') : 'unknown') + '). The action may still have run; inspect the affected sessions before retrying.' + (['mcp__ymux__ymux_wait_for_updates', 'mcp__ymux__ymux_read_inbox'].includes(e.tool) ? ' No inbox message was lost: messages stay in your inbox until you acknowledge them, so read it again with ymux_read_inbox.' : '')}));
      on('tool.run', async ($, e, next) => {
        if (runningTools.has(e.tool_use_id)) letThrough.add(e.tool_use_id);
        // Approved: a long command mustn't look like an open request.
        settleCall($, e.tool_use_id);
        return next(e);
      });
      on('classic.PermissionRequest', async ($, e, next) => {
        // Its tool.call hook takes the answer.
        if (e.tool_name === 'AskUserQuestion') return next(e);
        const call = callOf($, e.tool_name, e.tool_input, e.agent_id), suggestions = e.permission_suggestions || [];
        const dialog = openDialog(call, {tool: e.tool_name, input: e.tool_input, suggestions, agentId: e.agent_id, answerable: true});
        dialog.asked = true;
        // Another hook's decision, such as one from the person's settings, comes first.
        const others = next(e);
        const answer = await Promise.race([holdDialog($, dialog), others.then(result => result && result.decision ? null : new Promise(() => {}))]);
        const result = await others;
        const decided = result && result.decision;
        if (!answer && !decided && dialog.open) {
          // ymux stopped answering: the dialog stays for the terminal.
          dialog.fields.answerable = false; showDialog($, dialog);
          return result;
        }
        dialog.open = false;
        // A call's own dialog closes when it starts or ends.
        if (call.calls) closeDialog($, call);
        if (!answer || decided) return result;
        if (answer.decision === 'deny') return {...result, decision: {behavior: 'deny', message: 'The user denied this in ymux.'}};
        const decision = {behavior: 'allow'};
        if (answer.decision === 'allow_similar' && suggestions.length) decision.updatedPermissions = suggestions;
        // Claude Code takes an approved plan only with its input.
        if (e.tool_name === 'ExitPlanMode') decision.updatedInput = e.tool_input;
        return {...result, decision};
      }).catch(($, e, next) => {
        const text = JSON.stringify(e.tool_input);
        const dialog = [...dialogs.values()].filter(shown => shown.open && shown.asked && shown.fields.tool === e.tool_name && shown.fields.agentId === e.agent_id && JSON.stringify(shown.fields.input) === text).pop();
        if (dialog) { dialog.fields.answerable = false; showDialog($, dialog); }
        return next(e);
      });
      // Claude Code is drawing an approval: it names the call and says why it asks. This reaches
      // ymux even where a managed plugin sends PermissionRequest past it; there only the terminal
      // takes the answer. An older Claude Code doesn't know the event.
      try {
        on('ui.render', {component: 'Ask'}, async ($, e, next) => {
          const {tool, input, tool_use_id: call, reason} = e.props, known = callInputs.get(call), shown = dialogs.get(call);
          // Drawn again at every resize.
          if (known && !sharedDialogs(call).length && (!shown || (shown.open && !shown.drawn))) {
            const dialog = openDialog(call, {tool, input, reason, agentId: known.agentId});
            dialog.drawn = true;
            $.clock.after(1, async () => { if (dialog.open) await showDialog($, dialog); });
          }
          return next(e);
        });
      } catch (_) {}
      // Dialogs with no PermissionRequest of their own, such as computer-use's
      // app access or an MCP server's question, still notify (probed on 2.1.322).
      // The dialog is filed under the call it holds, so that call's end clears it.
      on('classic.Notification', async ($, e, next) => {
        const title = Object.prototype.hasOwnProperty.call(dialogNotifications, e.notification_type) ? dialogNotifications[e.notification_type] : null;
        const eliciting = /^elicitation_/.test(e.notification_type || '');
        // An approval ymux already shows notifies too.
        if (title && (eliciting || !dialogs.size)) await raiseDialog($, (eliciting && serverTool(elicitingServer)) || blockedTool(), title);
        return next(e);
      });
      // Raising a request waits for the Notification: a question answered
      // within seconds, or by another hook, never reaches Needs you.
      on('classic.Elicitation', async ($, e, next) => {
        elicitingServer = e.mcp_server_name;
        return next(e);
      });
      // An MCP tool can go on working after its question is answered.
      on('classic.ElicitationResult', async ($, e, next) => {
        const tool = serverTool(e.mcp_server_name);
        if (elicitingServer === e.mcp_server_name) elicitingServer = null;
        if (tool) { try { await request($, 'attention-resolved', {tool}); } catch (_) {} }
        return next(e);
      });
      // A turn can end while background shells or subagents keep running;
      // Claude starts its next turn when they finish (#135). Stop's list is
      // Claude Code's own, so when this hook runs it replaces the tracked one.
      on('classic.Stop', async ($, e, next) => {
        backgroundTasks.clear();
        for (const task of e.background_tasks || []) {
          endedTasks.delete(task.id);
          backgroundTasks.set(task.id || '', task.description || task.command || task.type);
        }
        // Both lists are complete, so nothing is unknown any more.
        unknownWork.clear();
        replaceSchedules((e.session_crons || []).map(job => ({id: job.id, recurring: job.recurring, prompt: job.prompt})));
        if (!Array.isArray(e.background_tasks) || !Array.isArray(e.session_crons)) unknownWork.add(unfollowed);
        // Someone connected from elsewhere, such as Remote Control, can change the mode with no
        // key in this terminal.
        let elsewhere = false;
        try { elsewhere = (await $.session.surfaces()).some(surface => surface !== 'terminal'); } catch (_) {}
        permissionMode = typeof e.permission_mode === 'string' && !elsewhere ? {threadId: await $.session.id(), mode: e.permission_mode, at: Date.now()} : null;
        reportedBackground = null;
        // The turn's end reports it again if this fails. Until this hook returns, that end isn't saved (#384).
        await briefly($, () => reportBackground($));
        return next(e);
      });
      // Claude Code queues a finished background task's notification (or any
      // other message) until the running tool call returns, so an inbox wait
      // must end for it or the turn sits until the wait times out (#177).
      // The door fires again with the same text when the message is delivered
      // into a running turn, so a known text marks the removal; `delivered`
      // handles a message that starts a turn of its own. ymux keeps the
      // queued state, so a wait that starts after the record still ends (#184).
      // A task's notification is queued when it ends, but one the person
      // stopped in /tasks stays queued without starting a turn, so its ID and
      // status let ymux drop the task before the next Stop (#253).
      on('session.append', {door: 'queue'}, async ($, e, next) => {
        const text = textOf(e.message);
        // A task ends when its notification is queued, in whichever loop
        // started it; the tracked list follows at once (#272).
        const endedID = ['completed', 'failed', 'killed'].includes(notificationField(text, 'status')) ? notificationField(text, 'task-id') : '';
        if (endedID) { endedTasks.add(endedID); backgroundTasks.delete(endedID); }
        await reportSkippedHook($, text);
        if (e.agentId === undefined && !skipNotice(text)) {
          const count = queuedTexts.get(text) || 0;
          const removed = deliveredTexts.delete(text) || count > 0;
          if (removed) typedWaiting.delete(text);
          if (count > 1) queuedTexts.set(text, count - 1); else if (count) queuedTexts.delete(text);
          else if (!removed) { queuedTexts.set(text, 1); if (!currentTurn) expectTurn(turnDueDelay); }
          const notification = text.startsWith('<task-notification>');
          try { await request($, 'queued', {threadId: await $.session.id(), kind: notification ? 'task-notification' : 'message', removed, pending: pendingQueued(), taskId: notificationField(text, 'task-id'), taskStatus: notificationField(text, 'status')}); } catch (_) {}
        }
        if (endedID) { try { await reportBackground($); } catch (_) {} }
        return next(e);
      });
      on('session.append', {door: 'notice'}, async ($, e, next) => {
        await reportSkippedHook($, textOf(e.message));
        return next(e);
      });
      on('session.compact', async ($, e, next) => {
        if (e.agentId !== undefined || e.isSidechain) return next(e);
        const compactStartedAt = Date.now();
        compacting++;
        try {
          const result = await next(e);
          const threadId = await $.session.id();
          contextReports.push({threadId, text: null, compactStartedAt, compactedAt: Date.now()});
          try { await reportContext($); } catch (_) {}
          return result;
        } finally { compacting--; }
      }).catch(($, e, next) => next(e));
      // A typed command runs outside any turn. /compact is one of them, and a managed plugin
      // can send session.compact past this one, as it can classic events (#272).
      on('command.run', async ($, e, next) => {
        const command = String(e.command || ''), compact = command === 'compact';
        if (compact) compacting++;
        try { return command === 'clear' ? await runClear($, () => next(e)) : await next(e); }
        finally {
          if (compact) compacting--;
          if (!followedCommands.has(command)) unknownWork.add('command: ' + command);
          if (!currentTurn) { await noteRow($); $.clock.after(1, async () => { try { await reportBackground($); } catch (_) {} }); }
        }
      }).catch(($, e, next) => next(e));
      on('session.end', async ($, e, next) => {
        try { await reportContext($); } catch (_) {}
        try { await flushCompletions($); } catch (_) {}
        if (e.reason === 'clear' && clearing) clearing.ended = true;
        else try { await request($, 'event', {kind: 'ended', reason: e.reason}); } catch (_) {}
        return next(e);
      });
    }
    """#
}
