'use strict';

const { clipboard, dialog, utilityProcess } = require('electron');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const path = require('node:path');
const { RemoteAccess, identityFor } = require('./remote-access.cjs');
const { spawnWatched } = require('./remote-serve.cjs');

const tailscale = '/Applications/Tailscale.app/Contents/MacOS/Tailscale';
const env = { ...process.env, TAILSCALE_BE_CLI: '1' };
const setup =
  'Install Tailscale in Applications, sign in and connect on this Mac. Use the same account on your iPhone.';
const https =
  'Enable MagicDNS and HTTPS Certificates in the DNS section of the Tailscale admin console, then try again.';
const unavailable =
  'Could not start private Tailscale Serve. Check the connection and make sure HTTPS port 9443 is free.';
const ask = async (message, detail, buttons) =>
  (
    await dialog.showMessageBox({
      type: 'info',
      title: 'Remote Control',
      message,
      detail,
      buttons,
      cancelId: buttons.length - 1,
    })
  ).response;

const privateNetwork = {
  async status() {
    const { stdout } = await promisify(execFile)(tailscale, ['status', '--json'], {
      env,
      timeout: 6000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return JSON.parse(stdout);
  },
  serve(port) {
    // Foreground Serve uses a session that vanishes with this child. Never set
    // --bg, reset other services, or use Funnel (public access).
    return spawnWatched(tailscale, ['serve', '--https=9443', 'http://127.0.0.1:' + port], env);
  },
};

// Only the application menu and app lifecycle call this controller. In particular,
// a desktop webContents cannot opt in, request a code, or impersonate the phone.
class RemoteControl {
  constructor(dataDir, rpc, network = privateNetwork) {
    this.rpc = rpc;
    this.network = network;
    this.access = new RemoteAccess(dataDir);
  }

  resume() {
    if (this.access.pair) this.start();
  }

  start() {
    if (!this.starting)
      this.starting = this.launch().finally(() => {
        this.starting = null;
      });
    return this.starting;
  }

  async launch() {
    this.problem = setup;
    try {
      const identity = identityFor(await this.network.status());
      if (!identity || this.closed) return;
      if (this.access.pair && !this.access.matches(identity)) {
        this.problem = 'This Tailscale account or Mac name has changed. Turn off Remote Control and pair again.';
        return;
      }
      if (!identity.https) {
        this.problem = https;
        return;
      }
      this.problem = unavailable;
      const helper = utilityProcess.fork(path.join(__dirname, 'remote-server.cjs'), [], {
        serviceName: 'LocalAgent Remote Control',
        stdio: 'ignore',
      });
      this.helper = helper;
      const ready = await new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), 12000);
        const finish = (ok) => {
          clearTimeout(timer);
          resolve(ok);
        };
        const lost = () => {
          if (this.helper === helper) this.stop();
          finish(false);
        };
        helper.once('exit', lost);
        helper.once('error', lost);
        helper.on('message', async ({ port, id, args, authorization }) => {
          if (this.helper !== helper) return;
          if (port && !this.proxy) {
            const proxy = this.network.serve(port);
            this.proxy = proxy;
            proxy.once('error', lost);
            proxy.once('exit', lost);
            let output = '';
            proxy.stdout.on('data', (part) => {
              output = (output + part).slice(-4096);
              if (output.includes('https://' + identity.host + '/')) finish(true);
            });
            return;
          }
          if (!this.url || !Number.isSafeInteger(id)) return;
          let response;
          try {
            response = await this.access.request(identity, args, authorization, this.rpc);
          } catch {
            response = { status: 500 };
          }
          if (this.helper === helper) helper.postMessage({ id, ...response });
        });
        helper.postMessage({ start: identity });
      });
      if (ready && this.helper === helper) this.url = 'https://' + identity.host + '/';
      else this.stop();
    } catch {
      this.stop();
    }
  }

  stop() {
    this.url = undefined;
    const { helper, proxy } = this;
    this.helper = this.proxy = undefined;
    this.access.code = undefined;
    proxy?.kill();
    helper?.kill();
    if (helper) this.rpc('remote.close').catch(() => {});
  }

  close() {
    this.closed = true;
    this.stop();
  }

  async show() {
    if (this.showing || this.closed) return;
    this.showing = true;
    try {
      await this.starting;
      if (this.access.invalid) {
        const choice = await ask('The pairing file is unreadable', 'Forget the pairing and pair again.', [
          'Turn Off and Forget',
          'Cancel',
        ]);
        if (choice === 0) this.access.forget();
        return;
      }
      if (this.access.pair && !this.url) {
        const choice = await ask('Remote Control is offline', this.problem, [
          'Retry',
          'Turn Off and Forget',
          'Close',
        ]);
        if (choice === 1) this.access.forget();
        if (choice !== 0) return;
      } else if (!this.url) {
        const choice = await ask(
          'Enable Remote Control?',
          'One paired browser can read saved chats, send messages, run tasks and approve individual tool calls. Existing permissions apply, including Always Allow. Zero retention chats stay on this Mac.\n\nRequires Tailscale on both devices. Once paired, this starts whenever LocalAgent opens.',
          ['Enable', 'Cancel']
        );
        if (choice !== 0 || this.closed) return;
      }
      if (!this.url) await this.start();
      if (this.closed) return;
      if (!this.url) {
        await ask('Remote Control is offline', this.problem, ['OK']);
        return;
      }
      const paired = this.access.pair;
      const detail = paired
        ? 'The paired browser can access this Mac while LocalAgent is open. To pair a different browser, turn off Remote Control first.'
        : 'In Safari, open this address and add it to your Home Screen. Open the new icon and enter this one-time code within 10 minutes.\n\n' +
          this.access.issue();
      const choice = await ask(paired ? 'Remote Control is on' : 'Pair your iPhone', this.url + '\n\n' + detail, [
        'Copy Address',
        'Turn Off and Forget',
        'Done',
      ]);
      if (choice === 0 && this.url) clipboard.writeText(this.url);
      if (choice === 1) {
        this.stop();
        this.access.forget();
      }
    } finally {
      this.showing = false;
    }
  }
}

module.exports = { RemoteControl };
