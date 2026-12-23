'use strict';

// Only the test launcher and its disposable copy read this switch.
const headful = process.env.LOCALAGENT_HEADFUL === '1';

// A hidden window can have a URL before its page has finished loading.
function windowReady(win) {
  return !win.webContents.isLoadingMainFrame() && win.isVisible() === headful;
}

function focusWindow(win) {
  if (!headful) return;
  win.show();
  win.focus();
}

module.exports = { headful, windowReady, focusWindow };
