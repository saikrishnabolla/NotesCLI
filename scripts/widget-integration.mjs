// node scripts/widget-integration.mjs [path/to/notescli]
// Record the built server's responses, then replay them offline in its own widget.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';

const cli = process.argv[2] ? resolve(process.argv[2]) : fileURLToPath(new URL('../.build/debug/notescli', import.meta.url));
const browser = [process.env.CHROMIUM, '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/usr/bin/chromium'].find(p => p && existsSync(p));
if (!browser) throw Error('Set CHROMIUM to an installed Chromium browser.');
if (!existsSync(cli)) throw Error(`Missing notescli executable: ${cli}`);

const base = join(tmpdir(), 'opencode');
const dir = mkdtempSync(join(existsSync(base) ? base : tmpdir(), 'notes-widget-integration-'));
// MCPConfiguration.home reads HOME. Fake state, including searches, lives in $HOME/.notescli-fake.
const env = { HOME: dir, CFFIXED_USER_HOME: dir, TMPDIR: dir, PATH: '/usr/bin:/bin' };
const mime = 'text/html;profile=mcp-app';
const _meta = {
  'io.modelcontextprotocol/protocolVersion': '2026-07-28',
  'io.modelcontextprotocol/clientCapabilities': { extensions: { 'io.modelcontextprotocol/ui': { mimeTypes: [mime] } } }
};
const saved = { name: 'Groceries', query: 'tag:shopping' };
const longDraft = 'Walk to the café.\n' + '江戸🌸'.repeat(6000);

// Wait for the active child to exit before removing its files, even on Ctrl-C.
function stopWithParent(child) {
  const stop = () => child.kill();
  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.once(signal, stop);
    child.once('close', () => process.off(signal, stop));
  }
}

async function record(readOnly) {
  const args = ['mcp', '--backend', 'fake', '--mode', 'essential'];
  if (readOnly) args.push('--read-only');
  const child = spawn(cli, args, { cwd: dir, env: { ...env, NOTESCLI_BACKEND: 'fake', NOTESCLI_CAPABILITY_HOST: 'direct' },
    stdio: ['pipe', 'pipe', 'inherit'], timeout: 15000, killSignal: 'SIGKILL' });
  stopWithParent(child);
  const closed = once(child, 'close');
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let id = 0;
  async function request(method, params = {}) {
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params: { ...params, _meta } }) + '\n');
    const { value } = await lines.next();
    assert(value, `Server closed during ${params.name || method}`);
    const reply = JSON.parse(value);
    assert.equal(reply.id, id);
    assert(!reply.error && !reply.result?.isError, `${params.name || method}: ${JSON.stringify(reply.error || reply.result.structuredContent)}`);
    return reply.result;
  }
  const calls = [];
  async function call(name, args = {}) {
    const result = await request('tools/call', { name, arguments: args });
    calls.push({ name, args, result });
    return result.structuredContent;
  }
  const note = ref => ({ ref, format: 'markdown', offset: 0, limit: 16000, attachments: true });
  async function workspace() {
    const info = await call('workspace_overview');
    assert.equal(info.mode, 'essential');
    assert.equal(info.read_only, readOnly);
    assert.deepEqual(info.saved, readOnly ? { [saved.name]: saved.query } : {});
    assert.equal((await call('get_write_policy')).read_only, readOnly);
    await call('list_notes', { sort: 'modified', limit: 24 });
    return call('get_note', note('id:welcome'));
  }
  try {
    const { tools } = await request('tools/list');
    for (const name of ['update_note', 'save_search']) assert.equal(tools.some(t => t.name === name), !readOnly, name);
    const uri = tools.find(t => t.name === 'list_notes')._meta.ui.resourceUri;
    const [widget] = (await request('resources/read', { uri })).contents;
    assert.equal(widget.mimeType, mime);
    const original = await workspace();
    assert.match(original.body, /Browse your shopping notes/);
    if (!readOnly) {
      const longEdit = { ref: 'id:welcome', expect_revision: original.revision, body: longDraft, preserve_line_breaks: true, dry_run: true };
      const rejected = await call('update_note', longEdit);
      assert(!('body' in rejected.arguments));
      assert.match(rejected.preview.body_sha256, /^[a-f0-9]{64}$/);
      // The first reply tests the widget's refusal to accept a mismatched draft.
      rejected.preview.body_sha256 = '0'.repeat(64);
      const stale = await call('update_note', longEdit);
      stale.preview.before_sha256 = '0'.repeat(64);
      const approved = await call('update_note', longEdit);
      assert.match(approved.preview.before_sha256, /^[a-f0-9]{64}$/);
      const body = original.body.replace('shopping', 'picnic') + '\nPack two lunches.';
      const edit = { ref: 'id:welcome', expect_revision: original.revision, body, preserve_line_breaks: true };
      const preview = await call('update_note', { ...edit, dry_run: true });
      assert.deepEqual(preview.preview, { before: original.body, after: body });
      // This independent read is a server assertion, not a widget request.
      const check = await request('tools/call', { name: 'get_note', arguments: note(edit.ref) });
      assert.equal(check.structuredContent.body, original.body);
      assert.equal(check.structuredContent.revision, original.revision);
      assert.equal((await call('update_note', edit)).result.outcome, 'verified');
      const changed = await workspace();
      assert.equal(changed.body, body);
      assert.notEqual(changed.revision, original.revision);
    }
    await call('query_notes', { query: saved.query, limit: 24 });
    await call('get_note', note('id:shopping'));
    if (!readOnly) await call('save_search', saved);
    return { html: widget.text, calls, saved, readOnly, longDraft };
  } finally {
    child.stdin.end();
    const [code, signal] = await closed;
    assert.equal(code, 0, `notescli exited with ${signal || code}`);
  }
}

async function exercise({ html, calls, saved, readOnly, longDraft }) {
  const frame = document.querySelector('iframe');
  const $ = selector => frame.contentDocument.querySelector(selector);
  const button = label => [...frame.contentDocument.querySelectorAll('button')].find(b => b.textContent === label);
  let initialized = false, confirmed = false, saving = false, failure;
  addEventListener('message', e => {
    if (e.source !== frame.contentWindow || e.data?.jsonrpc !== '2.0') return;
    const { id, method, params } = e.data;
    const send = result => frame.contentWindow.postMessage({ jsonrpc: '2.0', id, result }, '*');
    if (method === 'ui/initialize') return send({ protocolVersion: '2026-01-26', hostCapabilities: { serverTools: {} }, hostContext: {} });
    if (method === 'ui/notifications/initialized') { initialized = true; return; }
    if (method === 'ui/notifications/size-changed') return;
    const next = calls.shift(), args = params?.arguments;
    if (!initialized || method !== 'tools/call' || !next || next.name !== params.name || !args ||
        Object.keys(args).length !== Object.keys(next.args).length || Object.keys(next.args).some(k => args[k] !== next.args[k]) ||
        (next.name === 'update_note' && !args.dry_run && !confirmed) || (next.name === 'save_search' && !saving)) {
      failure ??= `Unexpected ${method}: ${JSON.stringify(params)}; expected ${next?.name} ${JSON.stringify(next?.args)}`;
      return;
    }
    send(next.result);
  });
  const input = (field, value) => { field.value = value; field.dispatchEvent(new Event('input', { bubbles: true })); };
  async function until(label, test) {
    for (let i = 0; i < 150; i++) {
      await new Promise(resolve => setTimeout(resolve, 10));
      if (failure) throw Error(failure);
      if (test()) return;
    }
    throw Error(`Timed out: ${label} | ${$('#issue')?.textContent} | ${$('#page')?.textContent}`);
  }
  frame.srcdoc = html;
  await until('Welcome', () => $('#document')?.textContent.includes('Browse your shopping notes') && button('#shopping'));
  if (readOnly) {
    if (!$('#tools').textContent.includes('Read only') || button('Edit') || button('Move') || $('.noteRow').draggable ||
        $(`[title="Remove ${saved.name}"]`)) throw Error('Write controls in read-only mode');
    button(saved.name).click();
  } else {
    button('Edit').click();
    input($('#fields textarea'), longDraft);
    button('Review changes').click();
    await until('mismatched draft refused', () => !$('#issue').hidden && $('#issue').textContent.includes('cannot be confirmed'));
    if (button('Confirm replacement')) throw Error('Unverified long draft could be confirmed');
    button('Review changes').click();
    await until('mismatched original refused', () => !$('#issue').hidden && $('#issue').textContent.includes('cannot be confirmed'));
    if (button('Confirm replacement')) throw Error('Unverified original could be replaced');
    button('Review changes').click();
    await until('long draft verified', () => button('Confirm replacement') && $('.proposal')?.textContent === longDraft);
    button('Cancel').click();
    button('Edit').click();
    const body = $('#fields textarea');
    input(body, body.value.replace('shopping', 'picnic') + '\nPack two lunches.');
    button('Review changes').click();
    await until('review', () => button('Confirm replacement') && $('.diff ins')?.textContent === 'picnic');
    confirmed = true;
    button('Confirm replacement').click();
    await until('reload after confirmation', () => !$('#sheet').open && $('#document')?.textContent.includes('Browse your picnic notes') && $('#document .block:last-child')?.textContent === 'Pack two lunches.');
    button('#shopping').click();
  }
  await until('shopping search', () => $('#search').value === saved.query && $('#count').textContent === '1' && $('#document')?.textContent.includes('Apples, coffee'));
  if (!readOnly) {
    if ($('#save').hidden) throw Error('Save search unavailable');
    $('#save').click();
    input($('#fields input'), saved.name);
    saving = true;
    $('#commands .primary').click();
    await until('saved search', () => !$('#sheet').open && button(saved.name));
  } else if (!$('#save').hidden || button('Edit')) throw Error('Writable search result in read-only mode');
  if (calls.length) throw Error(`Missing widget calls: ${calls.map(c => c.name)}`);
  document.body.textContent = 'PASS';
}

try {
  for (const readOnly of [false, true]) {
    const data = await record(readOnly);
    const file = join(dir, 'host.html');
    const fixture = JSON.stringify(data).replaceAll('<', '\\u003c');
    writeFileSync(file, `<!doctype html><meta charset="utf-8"><iframe width="1150" height="760"></iframe>
      <script>(${exercise})(${fixture}).catch(e => document.body.textContent = 'FAIL ' + e.message)</script>`);
    const headless = spawn(resolve(browser), ['--headless', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
      '--disable-background-networking', '--disable-sync', '--disable-extensions', '--disable-component-update', '--use-mock-keychain',
      '--host-resolver-rules=MAP * ~NOTFOUND', '--proxy-server=http://offline.invalid', '--proxy-bypass-list=<-loopback>',
      '--user-data-dir=' + join(dir, readOnly ? 'reader' : 'writer'), '--window-size=1200,840',
      '--virtual-time-budget=12000', '--dump-dom', pathToFileURL(file).href],
      { cwd: dir, env, stdio: ['ignore', 'pipe', 'ignore'], timeout: 30000, killSignal: 'SIGKILL' });
    stopWithParent(headless);
    // Edge can stay open after a complete dump, even after SIGTERM. Only stop
    // our isolated browser once a final result and the closing tag are present.
    let stdout = '', closeTimer, forceTimer, stopped = false, forced = false;
    headless.stdout.setEncoding('utf8').on('data', chunk => {
      stdout += chunk;
      if (!closeTimer && /<body>(?:PASS|FAIL)[^<]*<\/body>\s*<\/html>/.test(stdout)) {
        closeTimer = setTimeout(() => {
          stopped = headless.kill();
          if (stopped) forceTimer = setTimeout(() => { forced = headless.kill('SIGKILL'); }, 2000);
        }, 1000);
      }
    });
    const [code, signal] = await once(headless, 'close');
    clearTimeout(closeTimer);
    clearTimeout(forceTimer);
    const report = stdout.match(/<body>((?:PASS|FAIL)[^<]*)<\/body>/)?.[1];
    assert.equal(report, 'PASS', report || `Browser exited with ${signal || code} without a widget result`);
    assert(code === 0 || (stopped && signal === 'SIGTERM') || (forced && signal === 'SIGKILL'), `Browser exited with ${signal || code}`);
    assert.deepEqual(JSON.parse(readFileSync(join(dir, '.notescli-fake/searches.json'), 'utf8')), { [saved.name]: saved.query });
    console.log('PASS', readOnly ? 'read-only: reopen saved search' : 'write: review, confirm, reload, save search');
  }
} finally {
  rmSync(dir, { recursive: true, force: true, maxRetries: 3 });
}
