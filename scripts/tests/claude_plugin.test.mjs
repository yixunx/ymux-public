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
async function fixture({messages = [], failCheckpoint = false, failCompletion = false, failReadySnapshot = false, checkpointGate = null, resultTimeouts = 0, resultError = null, turnEnds = undefined, saveFails = false, noAnswer = []} = {}) {
  const files = {}, order = [];
  const events = [], hooks = new Map(), timers = [], later = [], requests = [], chunks = [];
  let command = null, submissions = 0, snapshotCount = 0, fsWrites = 0;
  const register = (await import('data:text/javascript;base64,' + Buffer.from('const connection = {url:"http://test/session", token:"test", binding:"binding", snapshot:"/test/transcript.json", turnEnds:' + JSON.stringify(turnEnds) + '};\n' + plugin + '\n// ' + serial++).toString('base64'))).register;
  register((name, hook) => { hooks.set(name, hook); return {catch() {}}; });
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
    prompt: {submit: async () => { submissions++; await fire('turn.start', {turnId: 'next'}); return {}; }},
    http: {fetch: async (url, opts) => {
      assert.ok(Buffer.byteLength(opts.body) < 4_000_000, 'bounded UTF-8 request');
      const body = JSON.parse(opts.body), op = url.split('/').at(-1); requests.push({op, body}); order.push(op === 'event' ? body.kind : op);
      if (noAnswer.includes(op)) throw new Error('$.http.fetch(' + url + ') aborted: no complete answer within 30000ms');
      let response = {};
      if (op === 'ready') response = {configuration:{}, tools:[]};
      if (op === 'prompt') response = {configuration:{}, context:''};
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
  async function fire(name, e = {}) { return hooks.get(name)($, e, async x => x); }
  return {fire, files, order, events, requests, chunks, timers, later, setCommand: x => command = x, submissions: () => submissions};
}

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
