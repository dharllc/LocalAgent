'use strict';
const { contextBridge, ipcRenderer, webUtils } = require('electron');

function subscribe(channel, listener) {
  if (typeof listener !== 'function') throw new TypeError('A listener is required.');
  const wrapped = (_event, ...args) => listener(...args);
  ipcRenderer.on(channel, wrapped);
  return () => ipcRenderer.removeListener(channel, wrapped);
}

async function invoke(channel, ...args) {
  const result = await ipcRenderer.invoke(channel, ...args);
  if (!result.ok) throw new Error('The window could not complete this action.');
  return result.value;
}

contextBridge.exposeInMainWorld('localAgent', {
  request: (command, args = {}) => invoke('localagent:request', command, args),
  attachFiles: (files, editing = false, expectedChatID) => {
    // Chromium supplies these paths only for File objects backed by a real drop.
    const paths = Array.from(files, (file) => webUtils.getPathForFile(file)).filter(Boolean);
    return invoke('localagent:drop', paths, Boolean(editing), expectedChatID);
  },
  onChange: (listener) => subscribe('localagent:changed', listener),
  onCommand: (listener) => subscribe('localagent:command', listener),
});
