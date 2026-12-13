import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';

const source = readFileSync(process.env.YMUX_PLUGIN_SOURCE || 'Sources/YmuxCore/ClaudeTransport.swift', 'utf8');
// The plugin takes its list of the person's prompt origins from Swift (#381); anything else Swift
// would fill in isn't known here and fails as a syntax error.
const origins = readFileSync('Sources/YmuxCore/PromptAuthor.swift', 'utf8').match(/static let personOrigins = (\[[^\]]*\])/)[1];
// The pattern of Claude Code's skipped-hook notice, a raw string shared with ClaudeTurnHistory (#390).
const skipNotice = readFileSync('Sources/YmuxCore/ClaudeTurnEnds.swift', 'utf8').match(/static let skippedHookNotice = #"(.*)"#/)[1];
const plugin = source.split('static let plugin = #"""')[1].split('"""#')[0].replace('\\#(jsonText(PromptAuthor.personOrigins))', origins)
  .replace('\\#(jsonText(ClaudeTurnHistory.skippedHookNotice))', JSON.stringify(skipNotice));
let serial = 0;
async function fixture({messages = [], failCheckpoint = false, failCompletion = false, failReadySnapshot = false, checkpointGate = null, resultTimeouts = 0, resultError = null, turnEnds = undefined, saveFails = false, noAnswer = [], dropFirstSubmit = false, typedContext = '', heldContext} = {}) {
  const files = {}, order = [], submitted = [];
  const events = [], hooks = new Map(), timers = [], later = [], requests = [], chunks = [];
  let compactedAt, promptContext, command = null, submissions = 0, snapshotCount = 0, fsWrites = 0;
  const register = (await import('data:text/javascript;base64,' + Buffer.from('const connection = {url:"http://test/session", token:"test", binding:"binding", snapshot:"/test/transcript.json", turnEnds:' + JSON.stringify(turnEnds) + '};\n' + plugin + '\n// ' + serial++).toString('base64'))).register;
  register((name, options, hook) => {
    hooks.set(hook ? name + ':' + options.door : name, hook ?? options);
    return {catch() {}};
  });
  const $ = {
    session: {id: async () => 'thread', messages: async () => messages},
    fs: {write: async (path, text) => {
      if (turnEnds && path.startsWith(turnEnds + '/')) { order.push('save'); if (saveFails) throw new Error('ENOSPC'); files[path] = text; return; }
      const call = fsWrites++;
      if (Buffer.byteLength(text) > 4194304 || (failCheckpoint && call > 0) || (failReadySnapshot && call === 0))
        throw new Error('$.fs.write: over 4194304-byte limit');
    }},
    tool: {register: async () => {}},
    clock: {every: (_, fn) => timers.push(fn), after: (_, fn) => later.push(fn)},
    prompt: {submit: async ({text}) => {
      submissions++; submitted.push(text);
      if (dropFirstSubmit && submissions === 1) return {drop:'fixture refusal'};
      await fire('turn.start', {turnId: 'next'}); return {};
    }},
    http: {fetch: async (url, opts) => {
      assert.ok(Buffer.byteLength(opts.body) < 4_000_000, 'bounded UTF-8 request');
      const body = JSON.parse(opts.body), op = url.split('/').at(-1); requests.push({op, body}); order.push(op === 'event' ? body.kind : op);
      if (noAnswer.includes(op)) throw new Error('$.http.fetch(' + url + ') aborted: no complete answer within 30000ms');
      let response = {};
      if (op === 'ready') response = {configuration:{}, tools:[], heldContext, heldContextSince: 1};
      if (op === 'prompt') response = {configuration:{}, context:typedContext, contextParts:'fixture parts', promptContext, compactedAt};
      if (op === 'context-check') response = {compactedAt};
      if (op === 'checkpoint-start') {
        snapshotCount++; chunks.length = 0;
        if (failCheckpoint || (failReadySnapshot && snapshotCount === 1)) throw new Error('disk unavailable');
        if (checkpointGate) await checkpointGate;
        response = {uploadId:'upload'};
      }
      if (op === 'checkpoint-chunk') chunks.push(body.text);
      if (op === 'event') {
        if (body.kind === 'completed' && failCompletion) { failCompletion = false; throw new Error('response lost'); }
        events.push(body);
      }
      if (op === 'poll') response = {configuration:{}, command};
      if (op === 'result') {
        if (resultTimeouts-- > 0) throw new Error('$.http.fetch(' + url + ') aborted: no complete answer within 30000ms');
        response = resultError ? {error: resultError} : {result: {success: true, contentItems: [{text: '{"messages":[]}'}]}};
      }
      return {ok:true, text:JSON.stringify(response)};
    }}
  };
  async function fire(name, e = {}, next = async x => x) { return hooks.get(name)($, e, next); }
  return {api: $, fire, files, order, events, requests, chunks, timers, later, submitted, setCommand: x => command = x, setPromptContext: x => promptContext = x, compact: x => compactedAt = x, submissions: () => submissions};
}

test('Clear reports the new conversation only after Claude rotates it, for the button and typed command', async () => {
  for (const typed of [false, true]) {
    const f = await fixture();
    await f.fire('session.start');
    let threadId = 'old';
    f.api.session.id = async () => threadId;
    const clear = async () => {
      await f.fire('session.end', {reason:'clear'});
      assert.equal(f.events.length, 0);
      threadId = 'fresh';
      return {};
    };
    if (typed) await f.fire('command.run', {command:'clear'}, clear);
    else {
      f.api.command = {run:clear};
      f.setCommand({id:'c', operation:'clear', threadId:'old'});
      await f.timers[0](); await f.later[0]();
      assert.ok(f.order.indexOf('ended') < f.order.indexOf('ack'));
      assert.ok(f.requests.some(r => r.op === 'ack' && r.body.result));
    }
    assert.equal(f.events.length, 1);
    const [event] = f.events;
    assert.equal(event.kind, 'ended');
    assert.equal(event.reason, 'clear');
    assert.equal(event.threadId, 'old');
    assert.equal(event.nextThreadId, 'fresh');
  }
});

test('a dropped clear reports no change and does not swallow a later session end', async () => {
  const f = await fixture();
  await f.fire('command.run', {command:'clear'}, async () => ({drop:'busy'}));
  assert.equal(f.events.length, 0);
  await f.fire('session.end', {reason:'clear'});
  assert.equal(f.events[0].reason, 'clear');
  assert.equal(f.events[0].nextThreadId, undefined);
});

test('checkpoint failure still reports completion and permits the next instruction', async () => {
  const f = await fixture({failCheckpoint:true});
  await f.fire('session.start');
  assert.equal(f.timers.length, 1);
  await f.fire('turn.start', {turnId:'first'});
  await f.fire('turn.complete', {turnId:'first', answer:'done'});
  assert.equal(f.events.filter(x => x.kind === 'completed').length, 1);
  f.setCommand({id:'command', operation:'prompt', text:'next task', context:''});
  await f.timers[0](); await f.later[0]();
  assert.equal(f.submissions(), 1);
  assert.ok(f.requests.some(x => x.op === 'ack' && x.body.result?.turn.id === 'next'));
});

test('large Unicode checkpoint round-trips beyond the old 4 MiB limit', async () => {
  const messages = [{role:'assistant', content:'A'.repeat(65500) + '😀中文'.repeat(600000)}];
  const f = await fixture({messages});
  await f.fire('session.start');
  assert.ok(f.chunks.length > 10);
  assert.deepEqual(JSON.parse(f.chunks.join('')), {threadId:'thread', messages});
});

test('lost completion notification is retried before accepting a new command', async () => {
  const f = await fixture({failCompletion:true}); await f.fire('session.start');
  await f.fire('turn.start', {turnId:'first'});
  await f.fire('turn.complete', {turnId:'first', answer:'done'});
  assert.equal(f.events.filter(x => x.kind === 'completed').length, 0);
  await f.timers[0](); await f.timers[0]();
  assert.equal(f.events.filter(x => x.kind === 'completed').length, 1);
});

test('startup checkpoint failure does not disable command polling', async () => {
  const f = await fixture({failReadySnapshot:true}); await f.fire('session.start');
  f.setCommand({id:'command', operation:'prompt', text:'test', context:''});
  await f.timers[0](); await f.later[0](); assert.equal(f.submissions(), 1);
});

test('explicit handoff checkpoint errors remain visible and prompts are not replayed', async () => {
  const f = await fixture({failCheckpoint:true}); await f.fire('session.start');
  f.setCommand({id:'checkpoint', operation:'snapshot'}); await f.timers[0]();
  assert.ok(f.requests.some(x => x.op === 'ack' && x.body.error?.includes('disk unavailable')));
  f.setCommand({id:'prompt', operation:'prompt', text:'test', context:''});
  await f.timers[0](); await f.later[0](); await f.timers[0]();
  assert.equal(f.submissions(), 1);
});

test('session-end notification survives checkpoint failure; subagent completion is ignored', async () => {
  const f = await fixture({failCheckpoint:true});
  await f.fire('turn.complete', {agentId:'child', turnId:'child'});
  assert.equal(f.requests.length, 0);
  await f.fire('session.end', {reason:'exit'});
  assert.equal(f.events[0].kind, 'ended');
});


test('a prompt waits for an in-progress startup checkpoint without being lost', async () => {
  let release;
  const checkpointGate = new Promise(resolve => { release = resolve; });
  const f = await fixture({checkpointGate});
  const starting = f.fire('session.start');
  const deadline = Date.now() + 1000;
  while (!f.requests.some(x => x.op === 'checkpoint-start') && Date.now() < deadline) await new Promise(resolve => setImmediate(resolve));
  assert.ok(f.requests.some(x => x.op === 'checkpoint-start'), 'checkpoint began');
  f.setCommand({id:'prompt', operation:'prompt', text:'test', context:''});
  await f.timers[0](); assert.equal(f.later.length, 0);
  release(); await starting;
  await f.timers[0](); await f.later[0](); assert.equal(f.submissions(), 1);
});


test('standalone native prompts do not append an empty application-context block', async () => {
  const f = await fixture();
  const result = await f.fire('prompt.submit', {text:'hello', context:['existing context']});
  assert.deepEqual(result.context, ['existing context']);
});

test('a timed-out result request is sent again instead of failing a long ymux tool call (#180)', async () => {
  const f = await fixture({resultTimeouts: 2});
  const value = await f.fire('tool.call', {tool: 'mcp__ymux__ymux_wait_for_updates', tool_use_id: 'call-1'});
  assert.deepEqual(value, {result: '{"messages":[]}'});
  assert.equal(f.requests.filter(x => x.op === 'tool').length, 1, 'the call is started once');
  assert.equal(f.requests.filter(x => x.op === 'result').length, 3);
});

test('repeated transport failures and ymux errors still end the tool call', async () => {
  const lost = await fixture({resultTimeouts: 5});
  await assert.rejects(lost.fire('tool.call', {tool: 'mcp__ymux__ymux_wait_for_updates', tool_use_id: 'call-2'}), /30000ms/);
  assert.equal(lost.requests.filter(x => x.op === 'result').length, 3, 'bounded retries');
  const refused = await fixture({resultError: 'Unknown Claude operation'});
  await assert.rejects(refused.fire('tool.call', {tool: 'mcp__ymux__ymux_read_goal', tool_use_id: 'call-3'}), /Unknown Claude operation/);
  assert.equal(refused.requests.filter(x => x.op === 'result').length, 1, 'ymux errors are not retried');
});

test('a long final answer keeps its beginning for ymux (#186)', async () => {
  const f = await fixture();
  await f.fire('session.start');
  await f.fire('turn.start', {turnId:'first'});
  const answer = 'IDEA 1 ' + 'x'.repeat(30000) + ' LAST';
  await f.fire('turn.complete', {turnId:'first', answer});
  assert.equal(f.events.find(x => x.kind === 'completed').answer, answer);
  await f.fire('turn.start', {turnId:'second'});
  const huge = 'IDEA 1 ' + '界'.repeat(300000) + ' LAST';
  await f.fire('turn.complete', {turnId:'second', answer:huge});
  const sent = f.events.filter(x => x.kind === 'completed').at(-1).answer;
  assert.ok(sent.startsWith('IDEA 1 ') && sent.endsWith(' LAST') && sent.length < 200100);
});

test('a turn end is saved before any request, whatever ymux answers (#384)', async () => {
  const f = await fixture({turnEnds: '/data/turn-ends', noAnswer: ['background', 'checkpoint-start'], failCompletion: true});
  await f.fire('turn.start', {turnId: 'first'});
  f.order.length = 0;
  await f.fire('turn.complete', {turnId: 'first', answer: 'done', isAborted: false, reason: 'answer', usage: {model: 'm'}});
  assert.equal(f.order[0], 'save');
  assert.deepEqual(JSON.parse(f.files['/data/turn-ends/first.json']), {kind: 'completed', threadId: 'thread', turnId: 'first', answer: 'done', aborted: false, reason: 'answer', model: 'm', previous: ''});
  // The app's copy is the one it would have been sent.
  await f.timers[0]?.();
  await f.fire('turn.complete', {turnId: 'second', answer: 'more', isAborted: true, reason: 'aborted'});
  assert.equal(JSON.parse(f.files['/data/turn-ends/second.json']).previous, 'first');
  assert.ok(f.order.indexOf('save') < f.order.indexOf('completed'));
});

test('a turn end that cannot be saved is still reported, and an older ymux saves nothing (#384)', async () => {
  for (const options of [{turnEnds: '/data/turn-ends', saveFails: true}, {}]) {
    const f = await fixture(options);
    await f.fire('turn.complete', {turnId: 'first', answer: 'done', isAborted: false, reason: 'answer'});
    assert.equal(f.events.filter(x => x.kind === 'completed').length, 1);
    assert.deepEqual(f.files, {});
  }
});

test('context from an app prompt is reported only after an accepted submit', async () => {
  const f = await fixture({dropFirstSubmit:true});
  await f.fire('session.start');
  f.setCommand({id:'dropped', operation:'prompt', text:'first', context:'same context'});
  await f.timers[0](); await f.later.shift()();
  f.setCommand({id:'accepted', operation:'prompt', text:'second', context:'same context', contextParts:'fixture parts'});
  await f.timers[0]();
  assert.equal(f.requests.filter(x => x.op === 'context').length, 0);
  await f.later.shift()();
  f.setCommand(null);
  await f.timers[0](); await f.timers[0]();
  const reports = f.requests.filter(x => x.op === 'context');
  assert.equal(reports.length, 1);
  assert.equal(reports[0].body.text, 'same context');
  assert.equal(reports[0].body.contextParts, 'fixture parts');
  assert.equal(reports[0].body.turnId, 'next');
  assert.ok(reports[0].body.receipt);
});

test('typed context waits for its turn and compaction clears the held context', async () => {
  const f = await fixture({typedContext:'role guidance'});
  await f.fire('session.start');
  await f.fire('prompt.submit', {text:'dropped'}, async () => ({drop:'fixture refusal'}));
  await f.timers[0]();
  assert.equal(f.requests.filter(x => x.op === 'context').length, 0);
  const accepted = await f.fire('prompt.submit', {text:'typed'});
  assert.deepEqual(accepted.context, ['role guidance']);
  await f.fire('turn.start', {turnId:'typed'});
  await f.timers[0]();
  const held = await f.fire('prompt.submit', {text:'same', turnId:'typed'});
  assert.deepEqual(held.context, []);
  await f.fire('session.compact');
  const reports = f.requests.filter(x => x.op === 'context');
  assert.deepEqual(reports.map(x => [x.body.text, x.body.turnId]), [['role guidance','typed'], [null,undefined]]);
});

test('context for one prompt goes with each prompt and is never held (#464)', async () => {
  const f = await fixture({typedContext:'role guidance'}), block = text => '\n\n<ymux-application-context>\n' + text + '\n</ymux-application-context>';
  await f.fire('session.start');
  f.setPromptContext('1 message waits');
  assert.deepEqual((await f.fire('prompt.submit', {text:'one', context:['a hook']})).context, ['a hook', 'role guidance', '1 message waits']);
  await f.fire('turn.start', {turnId:'one'}); await f.timers[0]();
  f.setPromptContext('2 messages wait');
  assert.deepEqual((await f.fire('prompt.submit', {text:'two'})).context, ['2 messages wait']);
  await f.fire('turn.start', {turnId:'two'}); await f.fire('turn.complete', {turnId:'two', answer:'done'});
  f.setCommand({id:'app', operation:'prompt', text:'from the app', context:'role guidance', promptContext:'3 messages wait'});
  await f.timers[0](); await f.later.at(-1)();
  assert.equal(f.submitted.at(-1), 'from the app' + block('3 messages wait'));
  f.setCommand({id:'changed', operation:'prompt', text:'again', context:'new guidance', promptContext:'3 messages wait'});
  await f.fire('turn.complete', {turnId:'next', answer:'done'});
  await f.timers[0](); await f.later.at(-1)();
  assert.equal(f.submitted.at(-1), 'again' + block('new guidance') + block('3 messages wait'));
  f.setCommand(null); await f.fire('turn.start', {turnId:'last'}); await f.timers[0]();
  assert.deepEqual(f.requests.filter(x => x.op === 'context').map(x => x.body.text), ['role guidance', 'new guidance']);
});

test('pi reports context only when the transformed user message enters its run', async () => {
  const source = readFileSync('Sources/YmuxCore/PiExtension.swift', 'utf8');
  const script = source.split('static let piExtension = #"""')[1].split('"""#')[0];
  const prefix = 'const connection = {url:"http://test/session", token:"test", binding:"binding", tools:[]};\n';
  const register = (await import('data:text/javascript;base64,' + Buffer.from(prefix + script).toString('base64'))).default;
  const hooks = new Map(), events = [];
  let promptContext;
  register({on: (event, fn) => hooks.set(event, fn), registerCommand() {},
    getActiveTools: () => [], setActiveTools() {}, getThinkingLevel: () => ''});
  const ctx = {sessionManager: {getSessionId: () => 'pi-thread', getSessionFile: () => undefined, getEntries: () => []}};
  const previous = globalThis.fetch;
  globalThis.fetch = async (url, options) => {
    const op = url.split('/').at(-1);
    events.push([op, JSON.parse(options.body)]);
    const answer = op === 'prompt' ? {context:'pi context', contextParts:'fixture parts', promptContext} : {};
    return {ok:true, json:async () => answer};
  };
  const reports = () => events.filter(([op]) => op === 'context').map(([,body]) => body);
  try {
    await hooks.get('session_start')({reason:'new'}, ctx);
    const dropped = await hooks.get('input')({source:'interactive', text:'dropped'}, ctx);
    assert.equal(dropped.action, 'transform');
    assert.deepEqual(reports(), []);
    await hooks.get('agent_start')({}, ctx);
    await hooks.get('message_start')({message:{role:'user', content:'an unrelated prompt'}});
    assert.deepEqual(reports(), []);
    const accepted = await hooks.get('input')({source:'interactive', text:'accepted'}, ctx);
    await hooks.get('message_start')({message:{role:'user', content:accepted.text}});
    assert.equal(reports().length, 1);
    assert.equal(reports()[0].turnId, events.find(([op, body]) => op === 'event' && body.kind === 'started')[1].turnId);
    assert.equal(reports()[0].contextParts, 'fixture parts');
    assert.equal((await hooks.get('input')({source:'interactive', text:'same'}, ctx)).action, 'continue');
    promptContext = '1 message waits';
    assert.equal((await hooks.get('input')({source:'interactive', text:'mail'}, ctx)).text, 'mail\n\n<ymux-application-context>\n1 message waits\n</ymux-application-context>');
    await hooks.get('message_start')({message:{role:'user', content:'mail'}});
    assert.equal(reports().length, 1, 'what goes with one prompt is not held (#464)');
    await hooks.get('session_compact')();
    assert.deepEqual(reports().map(body => body.text), ['pi context', null]);
  } finally {
    await hooks.get('session_shutdown')({});
    globalThis.fetch = previous;
  }
});

test('a skipped compact hook reports the notice and the boundary resends context', async () => {
  for (const door of ['queue', 'notice']) {
    const context = 'role guidance';
    const f = await fixture({typedContext:context, heldContext:context});
    await f.fire('session.start');
    const text = door === 'queue'
      ? '<task-notification>\nymux: its session.compact hook was skipped. "managed" sent it on.\n</task-notification>'
      : 'ymux: session.compact hook skipped: threw Error';
    await f.fire('session.append:' + door, {message:{content:text}});
    const early = await f.fire('prompt.submit', {text:'before the boundary', turnId:'t1'});
    assert.deepEqual(early.context, [], 'a skip notice is not a completed compaction');
    f.compact(10);
    const after = await f.fire('prompt.submit', {text:'after the boundary', turnId:'t1'});
    assert.deepEqual(after.context, [context]);
    assert.deepEqual(f.requests.filter(x => x.op === 'hook-skipped').map(x => x.body.event), ['session.compact']);
    assert.ok(!f.requests.some(x => x.op === 'queued'), 'a skipped hook must not look like a real queued turn');
    const next = await f.fire('prompt.submit', {text:'next prompt', turnId:'t1'});
    assert.deepEqual(next.context, []);
  }
});

test('an app prompt checks for every boundary and attaches context once per compaction', async () => {
  const guidance = 'role guidance';
  const f = await fixture({heldContext:guidance});
  await f.fire('session.start');
  async function turn(id) {
    f.setCommand({id, operation:'prompt', text:id, context:guidance});
    await f.timers[0]();
    await f.later.shift()();
    f.setCommand(null);
    await f.fire('turn.complete', {turnId:'next', answer:'done'});
  }
  const hasContext = text => text.includes('<ymux-application-context>\n' + guidance);
  f.compact(10);
  await turn('first after compaction');
  await turn('next steady prompt');
  await new Promise(resolve => setTimeout(resolve, 5));
  f.compact(Date.now());
  await turn('second compaction without a notice');
  await turn('next steady one');
  assert.deepEqual(f.submitted.map(hasContext), [true, false, true, false]);
  assert.equal(f.requests.filter(x => x.op === 'context-check').length, 4);
});
