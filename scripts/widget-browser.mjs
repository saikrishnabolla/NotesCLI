// Run one offline fixture in a disposable browser profile. Chrome's virtual clock
// can finish --dump-dom before the iframe has handled all its messages. Wait for
// the test's own result over a private pipe, without opening a debugging port.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const browser = [process.env.CHROMIUM, '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/usr/bin/chromium'].find(p => p && existsSync(p));
if (!browser) throw Error('Set CHROMIUM to an installed Chromium browser.');

export async function runFixture(file, profile, query = '') {
  const dir = dirname(file);
  const url = pathToFileURL(file);
  url.search = query;
  const child = spawn(resolve(browser), ['--headless', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--disable-sync', '--disable-extensions', '--disable-component-update', '--use-mock-keychain',
    '--host-resolver-rules=MAP * ~NOTFOUND', '--proxy-server=http://offline.invalid', '--proxy-bypass-list=<-loopback>',
    '--user-data-dir=' + join(dir, profile), '--window-size=1200,840', '--remote-debugging-pipe', 'about:blank'],
  { cwd: dir, env: { HOME: dir, CFFIXED_USER_HOME: dir, TMPDIR: dir, PATH: '/usr/bin:/bin' },
    stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] });
  const closed = once(child, 'close');
  const stop = () => child.kill('SIGKILL');
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
  let errors = '', buffer = '', id = 0, step = 'launch';
  child.stderr.setEncoding('utf8').on('data', chunk => { errors = (errors + chunk).slice(-1500); });
  const input = child.stdio[3], output = child.stdio[4];
  const send = (method, params = {}, sessionId) => {
    step = method;
    input.write(JSON.stringify({ id: ++id, method, params, sessionId }) + '\0');
  };
  let timer;
  try {
    return await new Promise((done, fail) => {
      timer = setTimeout(() => fail(Error(`${profile}: browser timed out at ${step}. ${errors}`)), 60000);
      closed.then(([code, signal]) => fail(Error(`${profile}: browser exited with ${signal || code}. ${errors}`)), fail);
      input.on('error', fail);
      output.on('error', fail);
      let session;
      output.setEncoding('utf8').on('data', chunk => {
        const messages = (buffer + chunk).split('\0');
        buffer = messages.pop();
        for (const raw of messages) {
          const { id: reply, error, method, params, result, sessionId } = JSON.parse(raw);
          if (error) return fail(Error(`${profile}: ${error.message}`));
          if (reply && reply === id) {
            switch (step) {
              case 'Target.createTarget': send('Target.attachToTarget', { targetId: result.targetId, flatten: true }); break;
              case 'Target.attachToTarget': session = result.sessionId; send('Runtime.enable', {}, session); break;
              case 'Runtime.enable': send('Runtime.addBinding', { name: 'reportFixture' }, session); break;
              case 'Runtime.addBinding': send('Page.navigate', { url: url.href }, session); break;
              case 'Page.navigate':
                if (result.errorText) return fail(Error(`${profile}: ${result.errorText}`));
                step = 'waiting for test result';
            }
          }
          if (session && sessionId === session && method === 'Runtime.exceptionThrown') {
            const { text, exception } = params.exceptionDetails;
            return fail(Error(`${profile}: ${exception?.description || text}`));
          }
          if (session && sessionId === session && method === 'Runtime.bindingCalled' && params.name === 'reportFixture') {
            return done(params.payload);
          }
        }
      });
      send('Target.createTarget', { url: 'about:blank' });
    });
  } finally {
    clearTimeout(timer);
    if (child.exitCode === null && child.signalCode === null && !input.destroyed) send('Browser.close');
    const force = setTimeout(stop, 2000);
    await closed.catch(() => {});
    clearTimeout(force);
    process.off('SIGINT', stop);
    process.off('SIGTERM', stop);
  }
}
