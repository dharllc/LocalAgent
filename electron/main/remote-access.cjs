'use strict';

const { createHash, randomBytes, randomInt, timingSafeEqual } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const actions = new Set(['list', 'read', 'new', 'reply', 'run', 'stop', 'answer']);
const hash = (value) => createHash('sha256').update(value).digest('hex');
const ownerOf = ({ host, login }) => hash(JSON.stringify([host, login]));

// One browser. Only the verifier and the identity it belongs to survive app restarts.
// Keep the secret out of URLs, logs, ambient cookies (shared across ports), and Swift.
class RemoteAccess {
  constructor(dataDir) {
    this.file = path.join(dataDir, 'remote-pair.json');
    if (!fs.existsSync(this.file)) return;
    try {
      const pair = JSON.parse(fs.readFileSync(this.file, 'utf8'));
      if (![pair.owner, pair.digest].every((value) => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value))) {
        throw new Error('Invalid pairing');
      }
      this.pair = pair;
    } catch {
      this.invalid = true;
    }
  }

  matches(identity) {
    return this.pair?.owner === ownerOf(identity);
  }

  issue(now = Date.now()) {
    this.code = String(randomInt(100000000)).padStart(8, '0');
    this.expires = now + 10 * 60 * 1000;
    this.attempts = 5;
    return this.code;
  }

  forget() {
    fs.rmSync(this.file, { force: true });
    this.code = this.pair = undefined;
    this.invalid = false;
  }

  async request(identity, args, authorization, rpc, now = Date.now()) {
    const owner = ownerOf(identity);
    if (args.action === 'pair') {
      if (this.invalid || this.pair || !this.code || now >= this.expires || this.attempts <= 0)
        return { status: 403 };
      this.attempts--;
      if (this.code !== args.code) return { status: 403 };
      this.code = undefined;
      const token = randomBytes(32).toString('base64url');
      const pair = { owner, digest: hash(token) };
      fs.writeFileSync(this.file, JSON.stringify(pair), { mode: 0o600, flag: 'wx' });
      this.pair = pair;
      return { status: 200, value: { token } };
    }
    if (
      this.pair?.owner !== owner ||
      typeof authorization !== 'string' ||
      !/^Bearer [\w-]{43}$/.test(authorization) ||
      !timingSafeEqual(Buffer.from(hash(authorization.slice(7))), Buffer.from(this.pair.digest))
    ) {
      return { status: 401 };
    }
    if (!actions.has(args.action)) return { status: 400 };
    try {
      return { status: 200, value: await rpc('remote.request', args) };
    } catch {
      return { status: 409 };
    }
  }
}

// The standalone macOS installation contains the CLI. Bind to its own account,
// never a peer's, and refuse tagged machines or a tailnet without HTTPS.
function identityFor(status) {
  const dns = status.Self?.DNSName?.replace(/\.$/, '');
  const login = status.User?.[status.Self?.UserID]?.LoginName;
  if (
    status.BackendState !== 'Running' ||
    !login ||
    status.Self.Tags?.length ||
    !/^[a-z0-9-]+\.[a-z0-9-]+\.ts\.net$/.test(dns)
  )
    return null;
  return { host: dns + ':9443', login, https: status.CertDomains?.includes(dns) === true };
}

module.exports = { RemoteAccess, identityFor };
