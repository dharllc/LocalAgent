'use strict';
const { Menu, BrowserWindow, app, dialog } = require('electron');

function installMenu({ createWindow, openSurface, remote, command, windows }) {
  const focused = () => BrowserWindow.getFocusedWindow();
  const send = (name) => () => {
    const win = focused();
    if (win) command(win, name);
  };
  const task = (fn) => () => {
    Promise.resolve()
      .then(fn)
      .catch(() => dialog.showErrorBox(app.name, 'This menu action could not be completed.'));
  };
  const open = (options) => task(() => createWindow(options));
  const surface = (kind) => task(() => openSurface(kind));
  const template = [
    {
      label: app.name,
      submenu: [
        { label: 'About LocalAgent', role: 'about' },
        { type: 'separator' },
        { label: 'Settings…', accelerator: 'Command+,', click: surface('settings') },
        { label: 'Remote Control…', click: task(() => remote.show()) },
        { type: 'separator' },
        { role: 'services' },
        { type: 'separator' },
        { role: 'hide' },
        { role: 'hideOthers' },
        { role: 'unhide' },
        { type: 'separator' },
        { role: 'quit' },
      ],
    },
    {
      label: 'File',
      submenu: [
        { label: 'New Chat', accelerator: 'Command+N', click: open({}) },
        { label: 'New Zero Retention Chat', accelerator: 'Command+Shift+N', click: open({ anonymous: true }) },
        { label: 'New Agent Chat…', click: open({ agent: true }) },
        {
          label: 'New Tab',
          accelerator: 'Command+T',
          click: task(() => {
            // A tab joins a chat window. Settings and its like have none.
            const host = windows.has(focused()?.id) ? focused() : undefined;
            return createWindow({ anonymous: windows.get(host?.id)?.anonymous ?? false, tabOf: host });
          }),
        },
        { type: 'separator' },
        { role: 'close' },
      ],
    },
    {
      label: 'Edit',
      submenu: [
        { role: 'undo' },
        { role: 'redo' },
        { type: 'separator' },
        { role: 'cut' },
        { role: 'copy' },
        { role: 'paste' },
        { role: 'selectAll' },
      ],
    },
    {
      label: 'View',
      submenu: [
        { label: 'Show or Hide Sidebar', accelerator: 'Control+Command+S', click: send('toggleSidebar') },
        { label: 'Show or Hide Inspector', accelerator: 'Option+Command+I', click: send('toggleInspector') },
        { type: 'separator' },
        { role: 'togglefullscreen' },
      ],
    },
    {
      label: 'Chat',
      submenu: [
        { label: 'Choose Model…', accelerator: 'Command+K', click: send('chooseModel') },
        { label: 'Stop Generating', accelerator: 'Command+.', click: send('stop') },
        { type: 'separator' },
        { label: 'Search Chats', accelerator: 'Command+F', click: send('searchChats') },
        { type: 'separator' },
        // Copies the trace of the chat the focused window shows, at once; an anonymous window
        // has no trace to give (docs/spec/trace-export.md).
        { label: 'Copy Trace (Unredacted)', click: send('copyTrace') },
      ],
    },
    {
      role: 'windowMenu',
      submenu: [
        { role: 'minimize' },
        { role: 'zoom' },
        { type: 'separator' },
        { label: 'Analytics', accelerator: 'Command+Shift+A', click: task(() => openSurface('analytics')) },
        { label: 'Tasks', accelerator: 'Command+Shift+T', click: surface('tasks') },
        { type: 'separator' },
        { role: 'selectPreviousTab' },
        { role: 'selectNextTab' },
        { role: 'moveTabToNewWindow' },
        { role: 'mergeAllWindows' },
        { role: 'front' },
      ],
    },
  ];
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
}

module.exports = { installMenu };
