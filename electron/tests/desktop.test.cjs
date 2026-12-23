'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');

// Check the opt-in path without putting a real window in front of the user.
test('only an explicit headful run shows and focuses a test window', (t) => {
  const original = process.env.LOCALAGENT_HEADFUL;
  const setMode = (value) => {
    if (value === undefined) delete process.env.LOCALAGENT_HEADFUL;
    else process.env.LOCALAGENT_HEADFUL = value;
    delete require.cache[require.resolve('./desktop.cjs')];
  };
  t.after(() => setMode(original));
  for (const value of [undefined, '0', 'true', '1']) {
    setMode(value);
    const { headful, windowReady, focusWindow } = require('./desktop.cjs');
    const calls = [];
    let loading = true;
    const win = {
      webContents: { isLoadingMainFrame: () => loading },
      isVisible: () => calls.includes('show'),
      show: () => calls.push('show'),
      focus: () => calls.push('focus'),
    };
    assert.equal(headful, value === '1');
    focusWindow(win);
    assert.deepEqual(calls, headful ? ['show', 'focus'] : []);
    assert.equal(windowReady(win), false);
    loading = false;
    assert.equal(windowReady(win), true);
    win.isVisible = () => !headful;
    assert.equal(windowReady(win), false);
  }
});
