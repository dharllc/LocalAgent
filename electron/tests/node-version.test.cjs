'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { resolve } = require('node:path');
const test = require('node:test');

test('doctor accepts supported stable versions and rejects unpatched Node 26', () => {
  const accepted = ['22.22.2', '24.15.0', '26.15.1', '26.16.0', '27.0.0'];
  const rejected = ['22.22.1', '23.0.0', '24.14.9', '25.0.0', '26.8.1', '26.15.0', '27.0.0-alpha.0.3.0'];
  for (const version of [...accepted, ...rejected]) {
    const result = spawnSync('sh', ['-c', '. ./scripts/node-version.sh; node_supported "$1"', 'sh', version], {
      cwd: resolve(__dirname, '../..'),
    });
    assert.equal(result.status, accepted.includes(version) ? 0 : 1, version);
  }
});
