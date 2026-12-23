'use strict';

const { randomBytes } = require('node:crypto');
const fs = require('node:fs/promises');
const path = require('node:path');
const origin = 'localagent://app';
// Vite writes this into each built page (vite.config.mts, html.cspNonce). The protocol
// handler replaces it with a fresh value for every document it serves.
const noncePlaceholder = '__LOCALAGENT_CSP_NONCE__';

// The renderer can issue UI intents. Creating windows, supplying native pointers,
// booting the engine, and resolving dropped filesystem paths belong to the main process.
const chatCommands = new Set([
  'snapshot',
  'markdown',
  'draft',
  'send',
  'stop',
  'selectModel',
  'pickerOpen',
  'pickerClose',
  'refreshModels',
  'search',
  'selectChat',
  'newChat',
  'deleteChat',
  'sessionType',
  'chooseFolder',
  'revealFolder',
  'setServer',
  'resetServerGrants',
  'serverSettings',
  'permissionMode',
  'answerPermission',
  'confirmAlways',
  'cancelAlways',
  'confirmMemory',
  'cancelMemory',
  'confirmRerun',
  'cancelRerun',
  'regenerate',
  'retry',
  'continueTurn',
  'copy',
  'thinking',
  'beginEdit',
  'editDraft',
  'commitEdit',
  'cancelEdit',
  'chooseAttachments',
  'pasteFiles',
  'removeAttachment',
  'dismissAttachment',
  'cancelReading',
  'attachmentPreview',
  'removeQueued',
  'moveQueued',
  'resumeQueue',
  'dismissStorage',
  // Skills, the inspector, this chat's generation settings and generated images and
  // videos, all drawn by the renderer from the snapshot. `setWorkingFolder` and
  // `offeredTools` are the main process's alone: a page must not name a folder for the
  // tools to work in. A video is hidden and shown again by `setImageHidden`, with its id.
  'skillSettings',
  'setInspector',
  'revealChangedFile',
  'chatSettings',
  'setChatSetting',
  'setSystemPrompt',
  'resetChatSettings',
  'toolImage',
  'copyImage',
  'saveImage',
  'setImageHidden',
  'toolVideo',
  'saveVideo',
  // Copy Trace names a saved chat by id. Swift reads it, builds the trace and puts it on
  // the pasteboard; the page never sees the trace.
  'copyTrace',
  'dismissTrace',
  'aux.settings',
  'aux.analytics',
  'aux.tasks',
  'aux.pages',
  'openLink',
  'copyText',
  'changelog',
]);

// What the Settings window may ask for: its state, and one command for each control.
// Opening and closing the surface (`settings.open`, `settings.close`) is the main
// process's, with the window. So is anything that takes a filesystem path or text the
// window did not type: `settings.models.addFolderPath`, `settings.skills.addFolderPath`
// and `settings.servers.import.begin` are for tests, which must not use the chooser or
// the clipboard of the person at the Mac. `settings.copyText` puts text the window shows
// (a code block of a skill) on the clipboard; the main process does that, as it does a
// chat's `copyText`, and the app never sees it.
const settingsCommands = new Set(
  [
    'snapshot',
    'copyText',
    'selectTab',
    'general.setAppearance',
    'general.setDefaultSessionType',
    'general.setShowMenuBarIcon',
    'general.setShowStatsLine',
    'general.setDisplayThinking',
    'general.setRenderHTML',
    'models.addFolder',
    'models.removeFolder',
    'models.resetFolders',
    'models.setIdleUnload',
    'models.setResponsesAtOnce',
    'models.setEnabled',
    'models.setAlias',
    'models.setImageModel',
    'models.setVideoModel',
    'generation.setScope',
    'generation.setValue',
    'generation.setEnabled',
    'generation.reset',
    'generation.resetAll',
    'generation.setSystemPrompt',
    'generation.setSystemPromptOff',
    'generation.resetSystemPrompt',
    'agent.setTool',
    'agent.setImageTool',
    'agent.setVideoTool',
    'agent.resetTools',
    'agent.revoke',
    'agent.setStepLimit',
    'agent.resetStepLimit',
    'servers.select',
    'servers.setEnabled',
    'servers.tryAgain',
    'servers.copyDetails',
    'servers.paste',
    'servers.copyAgentPrompt',
    'servers.add',
    'servers.revealFile',
    'servers.copyPath',
    'servers.test',
    'servers.edit',
    'servers.remove',
    'servers.confirmRemoval',
    'servers.cancelRemoval',
    'servers.setToolOffered',
    'servers.setToolPermission',
    'servers.editor.setName',
    'servers.editor.setCommand',
    'servers.editor.addArgument',
    'servers.editor.setArgument',
    'servers.editor.removeArgument',
    'servers.editor.addVariable',
    'servers.editor.setVariable',
    'servers.editor.removeVariable',
    'servers.editor.save',
    'servers.editor.cancel',
    'servers.import.setText',
    'servers.import.add',
    'servers.import.done',
    'skills.select',
    'skills.setOn',
    'skills.setAgentSaves',
    'skills.new',
    'skills.paste',
    'skills.addFolder',
    'skills.edit',
    'skills.reveal',
    'skills.copyFolderPath',
    'skills.remove',
    'skills.confirmRemoval',
    'skills.cancelRemoval',
    'skills.confirmReplacement',
    'skills.cancelReplacement',
    'skills.editor.setText',
    'skills.editor.save',
    'skills.editor.cancel',
    'privacy.request',
    'privacy.confirm',
    'privacy.cancel',
  ].map((name) => 'settings.' + name)
);

// Each kind of window loads one page and may send one set of commands. A chat window is
// one of many; every other kind is a single window, and its commands carry its name
// (`settings.snapshot`), so no kind can send another's.
//
// A kind other than chat is a surface of the app: the main process opens it there before
// its window loads (`<kind>.open`, with what was asked for, such as a tab) and closes it
// there when the window has gone (`<kind>.close`). `bridged: false` is for a window that
// has no such surface behind it.
const surfaces = new Map([
  ['chat', { entry: origin + '/index.html', commands: chatCommands }],
  [
    'settings',
    {
      entry: origin + '/settings.html',
      commands: settingsCommands,
      window: { title: 'Settings', width: 860, height: 660, minWidth: 700, minHeight: 440, fullscreenable: false },
    },
  ],
]);

// The Analytics window: the dashboard's filters, its table and its two exports. The
// main process opens and closes the app's side of it (`open`, `close`) as the window
// comes and goes. `analytics.exportTo` takes a path, so it is not a renderer's to send:
// an export from the window goes through the app's own save panel.
surfaces.set('analytics', {
  entry: origin + '/analytics.html',
  commands: new Set([
    'analytics.snapshot',
    'analytics.setRange',
    'analytics.setCustomRange',
    'analytics.setModel',
    'analytics.setOrigin',
    'analytics.resetFilters',
    'analytics.sort',
    'analytics.selectModel',
    'analytics.export',
  ]),
  window: { title: 'Analytics', width: 940, height: 780, minWidth: 800, minHeight: 460 },
});
// The Tasks window: the scheduled tasks in a list, the selected one's page with its runs,
// the form a task is made and edited in, and the screenshot organizer's settings. Folders
// are chosen in the app's own folder chooser (`chooseDraftFolder`, `chooseWatchedFolder`,
// `chooseDestinationFolder`). `tasks.setDraftFolderPath`, `tasks.setWatchedFolderPath` and
// `tasks.setDestinationFolderPath` take a path, so they are not a renderer's to send: they
// are for tests, which must not use the chooser of the person at the Mac.
surfaces.set('tasks', {
  entry: origin + '/tasks.html',
  commands: new Set([
    'tasks.snapshot',
    'tasks.select',
    'tasks.dismissProblem',
    'tasks.new',
    'tasks.addOrganizer',
    'tasks.edit',
    'tasks.cancelEdit',
    'tasks.submit',
    'tasks.setDraftName',
    'tasks.setDraftInstructions',
    'tasks.setDraftModel',
    'tasks.setDraftMode',
    'tasks.setDraftCadence',
    'tasks.setDraftMinute',
    'tasks.setDraftInterval',
    'tasks.setDraftCron',
    'tasks.setDraftTime',
    'tasks.setDraftDay',
    'tasks.chooseDraftFolder',
    'tasks.clearDraftFolder',
    'tasks.setActive',
    'tasks.runNow',
    'tasks.organizeExisting',
    'tasks.delete',
    'tasks.clearRuns',
    'tasks.openRun',
    'tasks.toggleRun',
    'tasks.revealItem',
    'tasks.revealDestination',
    'tasks.chooseWatchedFolder',
    'tasks.chooseDestinationFolder',
    'tasks.setModel',
    'tasks.setTrigger',
    'tasks.setMinimumConfidence',
    'tasks.setUncertain',
    'tasks.setAcceptsAnyImageName',
    'tasks.setInstructions',
  ]),
  window: { title: 'Tasks', width: 960, height: 720, minWidth: 760, minHeight: 480 },
});
const entryURL = surfaces.get('chat').entry;

function surfaceAllows(kind, command) {
  const surface = surfaces.get(kind);
  if (!surface || typeof command !== 'string' || !surface.commands.has(command)) return false;
  return kind === 'chat' || command.startsWith(kind + '.');
}

// Styles come from the bundled stylesheet. The few <style> elements the component
// library creates at run time (scroll locking behind a dialog) carry the document's nonce.
// A generated video plays from an object URL the page made of the bytes the app sent it
// (`blob:` of the page's own origin, which is the only kind a page can make): never from
// a file, an address, or a data URL written into the page. Chromium reads a `blob:` URL
// from the page's own memory, so it never reaches the session's request filter.
function contentSecurityPolicy(nonce) {
  return [
    "default-src 'none'",
    "script-src 'self'",
    nonce ? "style-src 'self' 'nonce-" + nonce + "'" : "style-src 'self'",
    "img-src 'self' data:",
    'media-src blob:',
    "font-src 'none'",
    "connect-src 'none'",
    "frame-src 'none'",
    "object-src 'none'",
    "form-action 'none'",
    "base-uri 'none'",
    "frame-ancestors 'none'",
  ].join('; ');
}

const contentTypes = { '.html': 'text/html', '.css': 'text/css', '.js': 'application/javascript' };

// The built renderer, read once. A URL is served only if it is a key of this map, so
// no request can name a path: there is nothing to resolve.
async function rendererAssets(directory) {
  const assets = new Map();
  async function collect(folder) {
    for (const file of await fs.readdir(path.join(directory, folder), { withFileTypes: true })) {
      if (!/^[\w-][\w.-]*$/.test(file.name)) continue;
      const name = folder ? folder + '/' + file.name : file.name;
      const contentType = contentTypes[path.extname(file.name)];
      if (file.isDirectory()) await collect(name);
      else if (file.isFile() && contentType)
        assets.set(origin + '/' + name, {
          contentType,
          body: await fs.readFile(path.join(directory, name)),
        });
    }
  }
  await collect('');
  return assets;
}

function serve(asset) {
  const page = asset.contentType === 'text/html';
  const nonce = page ? randomBytes(18).toString('base64') : undefined;
  const body = page ? asset.body.toString('utf8').replaceAll(noncePlaceholder, nonce) : asset.body;
  return new Response(body, {
    headers: {
      'Content-Type': asset.contentType + '; charset=utf-8',
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      'Content-Security-Policy': contentSecurityPolicy(nonce),
    },
  });
}

function configureChromium(app, protocol) {
  app.enableSandbox();
  for (const flag of [
    'disable-background-networking',
    'disable-component-update',
    'disable-domain-reliability',
    'disable-sync',
    'disable-breakpad',
    'disable-gpu-shader-disk-cache',
    'no-pings',
    'dns-prefetch-disable',
  ]) {
    app.commandLine.appendSwitch(flag);
  }
  app.commandLine.appendSwitch('host-resolver-rules', 'MAP * ~NOTFOUND');
  protocol.registerSchemesAsPrivileged([
    {
      scheme: 'localagent',
      privileges: { standard: true, secure: true, supportFetchAPI: true, corsEnabled: true },
    },
  ]);
}

async function offlineSession(profile, rendererDirectory) {
  // Files built into the renderer are the entire resource namespace. Packaged source
  // is trusted; model output is text.
  const assets = rendererDirectory ? await rendererAssets(rendererDirectory) : new Map();
  let blocked = 0;
  if (rendererDirectory) {
    profile.protocol.handle('localagent', (request) => {
      const asset = assets.get(request.url);
      if (!asset || request.method !== 'GET') return new Response(null, { status: 404 });
      return serve(asset);
    });
  }
  // Every request the session makes passes here. A generated video's `blob:` URL does not:
  // Chromium reads it from the page's own memory, and asks the network for nothing.
  profile.webRequest.onBeforeRequest((details, respond) => {
    const inlineImage = details.resourceType === 'image' && details.url.startsWith('data:image/');
    const cancel = !assets.has(details.url) && !inlineImage;
    // A count only: what was asked for is never kept.
    if (cancel) blocked += 1;
    respond({ cancel });
  });
  profile.setPermissionRequestHandler((_contents, _permission, respond) => respond(false));
  profile.setPermissionCheckHandler(() => false);
  profile.setDevicePermissionHandler(() => false);
  profile.setDisplayMediaRequestHandler((_request, respond) => respond({}));
  profile.setSpellCheckerEnabled(false);
  profile.on('will-download', (event) => event.preventDefault());
  return { blockedRequests: () => blocked, assets: () => [...assets.keys()] };
}

function lockWindow(contents) {
  contents.setWindowOpenHandler(() => ({ action: 'deny' }));
  contents.on('will-navigate', (event) => event.preventDefault());
  contents.on('will-frame-navigate', (event) => event.preventDefault());
  contents.on('will-redirect', (event) => event.preventDefault());
  contents.on('will-attach-webview', (event) => event.preventDefault());
}

module.exports = {
  origin,
  entryURL,
  noncePlaceholder,
  surfaces,
  surfaceAllows,
  contentSecurityPolicy,
  rendererAssets,
  serve,
  configureChromium,
  offlineSession,
  lockWindow,
  rendererCommands: chatCommands,
};
