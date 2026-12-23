'use strict';

const { app, BrowserWindow, clipboard, dialog, ipcMain, protocol, screen, session } = require('electron');
const { randomUUID } = require('node:crypto');
const path = require('node:path');
const fs = require('node:fs');
const { NativeApp } = require('./native.cjs');
const { configureChromium, offlineSession, lockWindow, surfaces, surfaceAllows } = require('./policy.cjs');
const { SavedWindows, isID, placeFrame } = require('./restoration.cjs');
const { RemoteControl } = require('./remote-control.cjs');
const { installMenu } = require('./menu.cjs');

async function start({
  // The folder keeps the name it had while this app was "LocalAgent Electron", beside a
  // SwiftUI edition whose data is in "LocalAgent", so the chats and settings made then
  // are still here.
  dataDir = path.join(app.getPath('appData'), 'LocalAgent Electron'),
  // The packaged tests can load the same pages and bridge without taking the desktop.
  showWindows = true,
  resources = process.resourcesPath,
  // The packaged tests name a pasteboard of their own, so that what they copy never
  // reaches the clipboard of the person at the Mac. The app itself uses the general one.
  pasteboard,
  // The packaged tests name a home folder for the tasks, so that a launch agent a test
  // turns on is written there and never loaded. The app itself uses the user's home.
  tasksHome,
} = {}) {
  // Set paths and switches before Chromium creates any profile. No command-line
  // arguments can redirect the native database or register a renderer as a chat.
  fs.mkdirSync(dataDir, { recursive: true });
  app.setPath('userData', dataDir);
  configureChromium(app, protocol);
  if (!app.requestSingleInstanceLock()) {
    app.quit();
    return;
  }

  const windows = new Map();
  // The one window of each kind other than chat: kind -> { win, ready }.
  const surfaceWindows = new Map();
  const restoration = new SavedWindows(dataDir);
  const observers = new Set();
  let native, profile, policy;
  // Every renderer, whatever it shows, runs under the same restrictions.
  const webPreferences = () => ({
    preload: path.join(__dirname, 'preload.cjs'),
    session: profile,
    contextIsolation: true,
    sandbox: true,
    nodeIntegration: false,
    webSecurity: true,
    webviewTag: false,
    devTools: false,
    spellcheck: false,
    navigateOnDragDrop: false,
    disableDialogs: true,
    safeDialogs: true,
    backgroundThrottling: false,
  });
  let restoring = true,
    quitting = false,
    quitReady = false;
  let restoreErrorShown = false;
  // Each window with its frame, which is kept so that it reopens where it was and as large.
  const framed = (entries) =>
    Array.from(entries, (entry) => ({
      ...entry,
      frame: entry.win.isDestroyed() ? undefined : entry.win.getNormalBounds(),
    }));
  const saved = () => {
    if (restoring || quitting) return;
    try {
      restoration.write(framed(windows.values()));
    } catch {
      if (!restoreErrorShown) {
        restoreErrorShown = true;
        dialog.showErrorBox(
          'Window restoration unavailable',
          'LocalAgent could not save the list of open windows.'
        );
      }
    }
  };
  const command = (win, name, payload) => {
    if (!win.isDestroyed()) win.webContents.send('localagent:command', name, payload);
  };
  function bringForward(win) {
    if (!showWindows) return;
    win.show();
    win.focus();
  }
  const failed = () =>
    dialog.showErrorBox('LocalAgent', 'The app could not complete the requested action.');
  const rpc = (name, args = {}, win) => native.request(name, args, win ? String(win.id) : '');

  const remote = new RemoteControl(dataDir, rpc);

  function handleEvent(name, payload) {
    const win = windows.get(Number(payload.window))?.win;
    switch (name) {
      case 'changed':
        if (win && !win.isDestroyed()) win.webContents.send('localagent:changed');
        break;
      case 'surfaceChanged': {
        // What a settings or analytics window shows changed: { surface: "<kind>" }.
        const surface = surfaceWindows.get(payload.surface)?.win;
        if (surface && !surface.isDestroyed()) surface.webContents.send('localagent:changed');
        break;
      }
      case 'focus':
        if (win && !win.isDestroyed()) bringForward(win);
        break;
      case 'pageLayout':
      case 'pageScroll':
        if (win) command(win, name, payload);
        break;
      case 'openWindow':
        if (!quitting)
          createWindow({ anonymous: payload.anonymous === true, chatID: payload.chatID }).catch(failed);
        break;
      case 'openSurface': {
        // The menu-bar icon asks for a window the renderer draws:
        // { surface: "<kind>", tab? }.
        const kind = payload.surface;
        if (quitting || typeof kind !== 'string' || kind === 'chat') break;
        const args = typeof payload.tab === 'string' ? { tab: payload.tab } : {};
        if (surfaces.has(kind)) openSurface(kind, args).catch(failed);
        break;
      }
      case 'quit':
        app.quit();
        break;
    }
    for (const observer of observers) observer(name, payload);
  }

  async function createWindow({ anonymous = false, chatID, agent = false, tabOf, frame } = {}) {
    if (quitting) throw new Error('The app is closing.');
    const id = anonymous ? undefined : isID(chatID) ? chatID : randomUUID();
    // A restored window goes back where it was, if that can still be seen.
    const place = placeFrame(frame, screen.getAllDisplays().map((display) => display.workArea));
    const win = new BrowserWindow({
      title: anonymous ? 'Zero Retention Chat' : 'LocalAgent',
      show: false,
      width: anonymous ? 760 : 1120,
      height: 740,
      ...place,
      minWidth: 520,
      minHeight: 400,
      tabbingIdentifier: 'LocalAgentElectron',
      autoHideMenuBar: false,
      webPreferences: webPreferences(),
    });
    const key = win.id;
    const entry = {
      win,
      anonymous,
      chatID: id,
      closing: false,
      tabGroup: windows.get(tabOf?.id)?.tabGroup ?? key,
    };
    windows.set(key, entry);
    lockWindow(win.webContents);
    win.on('new-window-for-tab', () => {
      if (!quitting && !entry.closing) createWindow({ anonymous, tabOf: win }).catch(failed);
    });
    // A title derived from a conversation could end up in OS window state. Anonymous
    // windows always use a fixed title. The renderer presents the actual transcript.
    win.on('page-title-updated', (event) => event.preventDefault());
    win.on('close', (event) => {
      if (quitting) return;
      event.preventDefault();
      if (entry.closing) return;
      entry.closing = true;
      saved();
      win.hide();
      rpc('close', {}, win)
        .finally(() => {
          if (!win.isDestroyed()) win.destroy();
        })
        .catch(failed);
    });
    win.on('closed', () => {
      windows.delete(key);
      saved();
    });
    // A window moved or resized is saved then, not only at quit.
    win.on('moved', saved);
    win.on('resized', saved);
    win.webContents.on('render-process-gone', () => {
      if (!quitting && !win.isDestroyed()) win.close();
    });

    try {
      // Electron documents the Darwin handle as an NSView*. This address is never
      // accepted from a renderer or saved for reuse after the window closes.
      const handle = win.getNativeWindowHandle().readBigUInt64LE().toString(16);
      await rpc('open', { anonymous, chatID: id, agent, viewHandle: handle }, win);
      await win.loadURL(surfaces.get('chat').entry);
      if (showWindows) {
        if (tabOf && !tabOf.isDestroyed()) tabOf.addTabbedWindow(win);
        win.show();
      }
      saved();
      return win;
    } catch (error) {
      await rpc('close', {}, win).catch(() => {});
      if (!win.isDestroyed()) win.destroy();
      throw error;
    }
  }

  // Opens the single window of a kind other than chat, or brings it forward. The app is
  // told first, with what was asked for (`<kind>.open`, say with a tab): that makes the
  // surface the window draws, or on one that is open only applies what was asked. Resolves
  // with the window and the app's answer.
  function showSurface(kind, args = {}) {
    const surface = surfaces.get(kind);
    if (!surface || kind === 'chat' || quitting) return Promise.reject(new Error('No such window.'));
    const bridged = surface.bridged !== false;
    // With the window's native handle (Electron documents it as an NSView*), which only
    // this process sends: the app keeps no saved state or picture of the window.
    // A window closing at that moment rejects rather than throws.
    const tell = (win) =>
      bridged
        ? Promise.resolve().then(() =>
            rpc(kind + '.open', { ...args, viewHandle: win.getNativeWindowHandle().readBigUInt64LE().toString(16) })
          )
        : Promise.resolve();
    const open = surfaceWindows.get(kind);
    if (open) {
      return Promise.all([open.ready, tell(open.win)]).then(([win, answer]) => {
        if (showWindows && win.isMinimized()) win.restore();
        bringForward(win);
        return { win, answer };
      });
    }
    const win = new BrowserWindow({
      show: false,
      width: 640,
      height: 620,
      ...surface.window,
      webPreferences: webPreferences(),
    });
    lockWindow(win.webContents);
    win.on('page-title-updated', (event) => event.preventDefault());
    win.on('closed', () => {
      if (surfaceWindows.get(kind)?.win === win) surfaceWindows.delete(kind);
      // The surface goes with its window: its model, its drafts and any panel it opened.
      if (bridged) rpc(kind + '.close').catch(() => {});
    });
    win.webContents.on('render-process-gone', () => {
      if (!win.isDestroyed()) win.destroy();
    });
    let answer;
    const ready = tell(win)
      .then((value) => {
        answer = value;
        return win.loadURL(surface.entry);
      })
      .then(
        () => {
          if (showWindows) win.show();
          return win;
        },
        (error) => {
          if (!win.isDestroyed()) win.destroy();
          throw error;
        }
      );
    surfaceWindows.set(kind, { win, ready });
    return ready.then(() => ({ win, answer }));
  }

  const openSurface = (kind, args) => showSurface(kind, args).then(({ win }) => win);

  function kindOf(win) {
    if (windows.has(win.id)) return windows.get(win.id).closing ? undefined : 'chat';
    for (const [kind, surface] of surfaceWindows) if (surface.win === win) return kind;
  }

  // A request counts only from the main frame of a window this process opened, while
  // that frame still shows the page its kind of window loads.
  function owner(event) {
    const win = BrowserWindow.fromWebContents(event.sender);
    const kind = win && kindOf(win);
    if (
      !kind ||
      quitting ||
      event.senderFrame !== event.sender.mainFrame ||
      event.senderFrame.url !== surfaces.get(kind).entry
    ) {
      throw new Error('This window cannot request that action.');
    }
    return { win, kind };
  }

  // Electron logs rejected IPC handlers to stderr. Return a content-free error
  // envelope across this boundary, including when a window disappears mid-action.
  function handle(channel, action) {
    ipcMain.handle(channel, async (...args) => {
      try {
        return { ok: true, value: await action(...args) };
      } catch {
        return { ok: false };
      }
    });
  }
  handle('localagent:request', async (event, name, args) => {
    const { win, kind } = owner(event);
    if (!surfaceAllows(kind, name) || !args || typeof args !== 'object' || Array.isArray(args)) {
      throw new Error('Unknown window action.');
    }
    // Only Settings may send this (surfaceAllows): the text it shows, put on the clipboard
    // here as a chat's `copyText` is. The app is not asked.
    if (name === 'settings.copyText') {
      if (typeof args.text === 'string') clipboard.writeText(args.text);
      return;
    }
    if (kind !== 'chat') return rpc(name, args, win);
    if (name === 'aux.settings') {
      // Settings is a window of this process, not one the app shows. A chat asks for it,
      // perhaps on a tab, and is answered with the tab it opened on.
      return (await showSurface('settings', typeof args.tab === 'string' ? { tab: args.tab } : {})).answer;
    }
    if (name === 'changelog') return fs.promises.readFile(path.join(resources, 'CHANGELOG.md'), 'utf8');
    if (name === 'aux.analytics') {
      // A chat's chart button: the one Analytics window, drawn by the renderer.
      await openSurface('analytics');
      return true;
    }
    if (name === 'aux.tasks') {
      // The sidebar's Scheduled row: the one Tasks window, as Window > Tasks opens it.
      await openSurface('tasks');
      return true;
    }
    if (name === 'copyText') {
      if (typeof args.text === 'string') clipboard.writeText(args.text);
      return;
    }
    const result = await rpc(name === 'openLink' ? 'aux.openLink' : name, args, win);
    const entry = windows.get(win.id);
    if (
      name === 'snapshot' &&
      entry &&
      !entry.anonymous &&
      result &&
      isID(result.chatID) &&
      !result.anonymous
    ) {
      if (typeof result.title === 'string' && entry.title !== result.title) {
        entry.title = result.title;
        win.setTitle(result.title || 'LocalAgent');
      }
      if (entry.chatID !== result.chatID) {
        entry.chatID = result.chatID;
        saved();
      }
    }
    return result;
  });
  handle('localagent:drop', (event, paths, edit, expectedChatID) => {
    const { win, kind } = owner(event);
    if (kind !== 'chat') throw new Error('This window takes no files.');
    if (!Array.isArray(paths) || paths.some((file) => typeof file !== 'string' || !path.isAbsolute(file))) {
      throw new Error('Invalid dropped files.');
    }
    return rpc('attachPaths', { paths, edit, expectedChatID }, win);
  });

  app.on('window-all-closed', () => {}); // Scheduled tasks keep running with all windows closed.
  app.on('activate', () => {
    if (native && !restoring && !quitting && !windows.size) createWindow().catch(failed);
  });
  app.on('second-instance', () => {
    if (restoring || quitting) return;
    const first = windows.values().next().value;
    if (first) bringForward(first.win);
    else createWindow().catch(failed);
  });
  app.on('before-quit', (event) => {
    if (quitReady || !native) return;
    event.preventDefault();
    if (quitting) return;
    saved();
    quitting = true;
    remote.close();
    // Outstanding saves and stopping the MCP servers get three seconds.
    const finish = () => {
      if (!quitReady) {
        quitReady = true;
        app.quit();
      }
    };
    const timer = setTimeout(finish, 3000);
    const saveTabs = async () => {
      if (restoring) return;
      const groups = await rpc('windowGroups');
      const ordered = [];
      for (const group of groups) {
        for (const key of group) {
          const entry = windows.get(Number(key));
          if (entry) {
            entry.tabGroup = group[0];
            ordered.push(entry);
          }
        }
      }
      const known = new Set(ordered);
      restoration.write(
        framed([...ordered, ...Array.from(windows.values()).filter((entry) => !known.has(entry))])
      );
    };
    Promise.allSettled([saveTabs(), rpc('quit')]).then(() => {
      clearTimeout(timer);
      finish();
    });
  });

  await app.whenReady();
  app.setAboutPanelOptions({
    applicationName: 'LocalAgent',
    applicationVersion: app.getVersion(),
    version: require('../package.json').localAgentBuild,
  });
  await offlineSession(session.defaultSession);
  profile = session.fromPartition('localagent-chat', { cache: false });
  policy = await offlineSession(profile, path.join(__dirname, '..', 'renderer'));
  native = new NativeApp(resources, handleEvent);
  await rpc('boot', {
    dataDir,
    version: app.getVersion(),
    showWindows,
    ...(pasteboard ? { pasteboard } : {}),
    ...(tasksHome ? { tasksHome } : {}),
  });
  installMenu({ createWindow, openSurface, remote, command, windows });
  const groups = restoration.read();
  const firstWindows = [];
  for (const { ids, frame } of groups.length ? groups : [{ ids: [undefined] }]) {
    let host;
    for (const chatID of ids) {
      // The first of a window's tabs takes its frame; the others join it.
      const win = await createWindow({ chatID, tabOf: host, frame: host ? undefined : frame });
      firstWindows.push(win);
      host ??= win;
    }
  }
  remote.resume();
  restoring = false;
  saved();
  return {
    win: firstWindows[0],
    createWindow,
    openSurface,
    rpc,
    // How many requests the renderer session refused. Tests hold this to the ones they made.
    blockedRequests: () => policy.blockedRequests(),
    emit: handleEvent,
    onEvent(listener) {
      observers.add(listener);
      return () => observers.delete(listener);
    },
  };
}

module.exports = { start };
