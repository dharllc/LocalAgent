'use strict';

const { app, BrowserWindow, Menu } = require('electron');
const assert = require('node:assert/strict');
const { once } = require('node:events');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { at, one, has, click, openMenu, setText, pressEscape } = require('./page.cjs');
const { headful, windowReady, focusWindow } = require('./desktop.cjs');

const entry = 'localagent://app/tasks.html';
const agentFile = 'Library/LaunchAgents/com.dharllc.LocalAgent.screenshot-organizer.plist';

async function until(read, description, timeout = 12000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await delay(35);
  }
  throw new Error('Timed out waiting for ' + description);
}

const rejects = (promise) =>
  promise.then(
    () => false,
    () => true
  );

const tasksWindows = () =>
  BrowserWindow.getAllWindows().filter((win) => !win.isDestroyed() && win.webContents.getURL() === entry);

function menuItem(label, items = Menu.getApplicationMenu().items) {
  for (const item of items) {
    if (item.label === label) return item;
    const found = item.submenu && menuItem(label, item.submenu.items);
    if (found) return found;
  }
}

// What the page shows, read from the page.
const text = (selector) => one(selector) + '?.textContent';
const attribute = (selector, name) => one(selector) + '?.getAttribute(' + JSON.stringify(name) + ')';
const all = (selector, read) =>
  `[...document.querySelectorAll(${JSON.stringify(selector)})].map((node) => ${read})`;
const option = (testid, id) => one(at(testid, '[data-id="' + id + '"]'));
const key = (selector, name) =>
  one(selector) + '.dispatchEvent(new KeyboardEvent("keydown", { key: ' + JSON.stringify(name) + ', bubbles: true }))';
const refused = (command, args = {}) =>
  'window.localAgent.request(' + JSON.stringify(command) + ', ' + JSON.stringify(args) + ').then(() => false, () => true)';

// What the catalog lists as a model that takes images: a configuration that names a vision
// architecture the engine has, the input processor the engine builds for it, a tokenizer
// with a chat template, and a weights file. Choosing it loads nothing, and neither does a
// run over a file that is not an image.
const visionName = 'Tasks-Vision-4bit';
function visionModel(hub) {
  const folder = path.join(hub, visionName);
  const files = {
    'config.json': JSON.stringify({
      model_type: 'gemma3',
      vision_config: { model_type: 'siglip_vision_model' },
      quantization: { bits: 4, group_size: 64 },
    }),
    'preprocessor_config.json': JSON.stringify({ processor_class: 'Gemma3Processor' }),
    'tokenizer.json': '{}',
    'tokenizer_config.json': JSON.stringify({ chat_template: '{{ messages }}' }),
    'model.safetensors': Buffer.alloc(16),
  };
  fs.mkdirSync(folder, { recursive: true });
  for (const [name, contents] of Object.entries(files)) fs.writeFileSync(path.join(folder, name), contents);
}

// A file as it is on disk: whether it is there, and when it was last written.
const stamp = (file) => {
  const status = fs.statSync(file, { throwIfNoEntry: false });
  return status ? [status.size, status.mtimeMs] : null;
};
const filesUnder = (folder) =>
  fs
    .readdirSync(folder, { recursive: true, withFileTypes: true })
    .filter((file) => file.isFile())
    .map((file) => file.name);

/**
 * The Tasks window as someone uses it: opened from the menu, drawn by the renderer from
 * the app's snapshot, and worked by its own controls. Runs inside the packaged test app
 * with its real native bridge, the real command-line tool, and a disposable data folder.
 *
 * Nothing here reaches the home of the person at the Mac. The driver gives the bridge a
 * home folder of its own (`tasksHome`): the launch agent is written there, and `launchctl`
 * is answered by the bridge and never run. The tool the app starts for a run is the real
 * one. The app tells it that home (`--home`), so it reads `~` as the app does; and all the
 * same both folders are set to folders in the disposable profile, by their whole paths,
 * before anything is run, and that is checked.
 *
 * Two paths are walked. The screenshot organizer is added from the offer under New, set up in its
 * dialog, turned on and off, run by the real tool and cleared. Then a scheduled task is
 * made in the form, shown, run, paused, edited and deleted. A normal run loads no model:
 * the task uses the model a new chat starts with, so the fixture models are put aside
 * while its run is pressed, and it fails at once for want of a model.
 */
async function verifyTasksWindow({ rpc: chat, win, onEvent, openSurface, root, dataDir, tasksHome }) {
  assert.equal(path.dirname(dataDir), root);
  assert.equal(path.dirname(tasksHome), root, 'the tasks’ home folder is in the disposable profile');
  const rpc = (name, args = {}) => chat(name, args, null);
  const snapshot = () => rpc('tasks.snapshot');
  const plist = path.join(tasksHome, agentFile);
  const realPlist = path.join(os.homedir(), agentFile);
  const realPlistBefore = stamp(realPlist);
  const watched = path.join(root, 'tasks-watched');
  const filed = path.join(root, 'tasks-filed');
  for (const folder of [tasksHome, watched, filed]) fs.mkdirSync(folder, { recursive: true });
  // The models the packaged tests see are fixtures in a folder of their own (parity.cjs),
  // unless the run is one that loads real weights. Only that folder is ever written to.
  const cache = process.env.HF_HUB_CACHE;
  const hub = cache && path.dirname(cache) === root ? cache : null;
  // "The model a new chat starts with" falls back to an installed model, and the fixtures
  // of the other checks are installed, so a task's run would try to load one. Its run is
  // pressed only with those models put aside (`hideModels`), so that none can be loaded.
  // Where the models are real (not the fixtures' folder) it is not pressed at all.
  const aside = path.join(root, 'tasks-models-aside');
  const modelCount = async () => (await chat('snapshot', {}, win)).models.length;
  let hidden = false;
  async function hideModels() {
    fs.mkdirSync(aside, { recursive: true });
    for (const entry of fs.readdirSync(hub)) fs.renameSync(path.join(hub, entry), path.join(aside, entry));
    hidden = true;
    await until(async () => (await modelCount()) === 0, 'the models to be put aside', 20000);
  }
  let modelsBefore = 0;
  async function restoreModels() {
    if (!hidden) return;
    for (const entry of fs.readdirSync(aside)) fs.renameSync(path.join(aside, entry), path.join(hub, entry));
    hidden = false;
    await until(async () => (await modelCount()) === modelsBefore, 'the models to be back', 20000);
  }

  // Every refusal under the content security policy is reported to the console. Counted
  // from before the window exists, so one made while the page loads is not missed.
  let violations = 0;
  const watch = (_event, contents) =>
    contents.on('console-message', (event) => {
      if (/Content Security Policy/i.test(event.message)) violations += 1;
    });
  app.on('web-contents-created', watch);
  let announced = 0;
  const stopListening = onEvent((event, payload) => {
    if (event === 'surfaceChanged' && payload.surface === 'tasks') announced += 1;
  });

  try {
    assert.deepEqual(tasksWindows(), []);
    assert.ok(await rejects(snapshot()), 'no window, so no task is held');
    assert.equal(fs.existsSync(plist), false);

    // Window > Tasks opens it, and asking again brings the same window forward.
    const item = menuItem('Tasks');
    assert.equal(item.accelerator, 'Command+Shift+T');
    item.click();
    const tasks = await until(() => tasksWindows().find(windowReady), 'the Tasks window');
    const page = (code) => tasks.webContents.executeJavaScript(code);
    assert.equal(tasks.getTitle(), 'Tasks');
    assert.equal(tasks.isResizable(), true);
    assert.deepEqual(tasks.getMinimumSize(), [760, 480]);
    assert.notEqual(tasks.id, win.id);
    assert.equal(await openSurface('tasks'), tasks);
    assert.deepEqual(tasksWindows(), [tasks]);
    // The chat sidebar brings the window forward. With no focus to observe,
    // check the same control by opening Tasks after closing it below.
    const openFromSidebar = () => win.webContents.executeJavaScript(click(at('sidebar-scheduled')));
    if (headful) {
      focusWindow(win);
      await openFromSidebar();
      await until(
        () => tasks.isFocused() || BrowserWindow.getFocusedWindow() === tasks,
        'the Scheduled row to bring the Tasks window forward'
      );
      assert.deepEqual(tasksWindows(), [tasks]);
    }
    await until(() => page(has(at('tasks'))), 'the window to be drawn');
    await page(`window.policyEvents = 0;
      document.addEventListener('securitypolicyviolation', () => { window.policyEvents += 1; }); undefined`);
    const visible = (testid) => page(has(at(testid)));
    const settings = async () => (await snapshot()).organizer;
    const gone = async (testid) => !(await visible(testid));

    // As first found: no task, so the whole window is the invitation, in the app's words.
    const first = await snapshot();
    assert.equal(first.surface, 'tasks');
    assert.deepEqual(first.tasks, []);
    assert.equal(first.selected, undefined);
    assert.equal(first.detail, undefined);
    assert.equal(first.form, undefined);
    assert.equal(first.organizer, undefined);
    assert.equal(first.problem, undefined);
    assert.ok(first.organizerOffer, 'the organizer is offered');
    assert.ok((await page(text(at('tasks-empty')))).includes(first.empty.title));
    assert.ok((await page(text(at('tasks-empty')))).includes(first.empty.detail));
    assert.equal(await page(text(at('tasks-while-open'))), first.whileOpen);
    assert.equal(await page(text(at('tasks-empty-organizer'))), first.organizerOffer);
    assert.equal(await visible('tasks-empty-new'), true);
    assert.equal(await visible('tasks-list'), false);

    // It is a window of its own kind: nothing of a chat's, of another window's, or of the
    // app's, and it can never name a folder by its path.
    assert.equal(await page('typeof require'), 'undefined');
    for (const [command, args] of [
      ['snapshot'],
      ['send'],
      ['newChat'],
      ['settings.snapshot'],
      ['analytics.snapshot'],
      ['tasks.open'],
      ['tasks.close'],
      ['tasks.setEnabled', { on: true }],
      ['tasks.setWatchedFolderPath', { path: watched }],
      ['tasks.setDestinationFolderPath', { path: filed }],
      ['tasks.setDraftFolderPath', { path: watched }],
      ['boot'],
      ['quit'],
    ])
      assert.equal(await page(refused(command, args)), true, command + ' is not the Tasks window’s to send');
    assert.deepEqual((await snapshot()).tasks, [], 'a refused path changed nothing');

    // --- The screenshot organizer ---------------------------------------------------

    // Added from the offer: it is listed, selected, and off.
    await page(click(at('tasks-empty-organizer')));
    const added = await until(async () => {
      const state = await snapshot();
      return state.tasks.length === 1 && state.detail && state;
    }, 'the organizer to be added');
    assert.equal(added.selected, 'screenshot-organizer');
    assert.equal(added.detail.kind, 'screenshots');
    assert.equal(added.detail.active, false);
    assert.equal(added.detail.running, false);
    assert.equal(added.detail.canRun, true);
    assert.equal(added.detail.canEdit, true);
    assert.equal(added.detail.status.tone, 'off');
    assert.deepEqual(added.detail.runs, []);
    assert.equal(added.problem, undefined);
    assert.equal(added.organizer, undefined, 'its settings are shown only when asked for');
    assert.equal(added.organizerOffer, undefined, 'it is not offered twice');
    assert.equal(await gone('tasks-add-organizer'), true, 'nor is it offered in the list');
    await until(() => page(has(at('tasks-list'))), 'the list');
    assert.deepEqual(await page(all(at('tasks-row'), 'node.dataset.id')), ['screenshot-organizer']);
    assert.equal(await page(attribute(at('tasks-row'), 'aria-current')), 'true');
    assert.equal(await page(text(at('tasks-title'))), added.detail.name);
    assert.equal(await page(text(at('tasks-summary'))), added.detail.summary);
    assert.equal(await page(text(at('tasks-status'))), added.detail.status.text);
    assert.equal(await page(attribute(at('tasks-status'), 'data-tone')), 'off');
    assert.equal(await page(attribute(at('tasks-active'), 'aria-checked')), 'false');
    assert.equal(await page(has(at('tasks-problem'))), false);
    assert.equal(await page(has(at('tasks-run'))), false);
    assert.equal(await page(text(at('tasks-no-runs'))), added.detail.noRuns);
    assert.equal(await visible('tasks-clear-runs'), false);
    assert.equal(await page(one(at('tasks-run-now')) + '.disabled'), false);
    assert.equal(await page(one(at('tasks-organize-existing')) + '.disabled'), false);

    // Its settings are in a dialog, opened by Edit and closed by Done.
    const openSettings = async () => {
      await page(click(at('tasks-edit')));
      await until(() => page(has(at('tasks-organizer'))), 'the settings dialog');
      return until(settings, 'the settings in the snapshot');
    };
    const closeSettings = async () => {
      await page(click(at('tasks-organizer-done')));
      await until(async () => !(await settings()), 'the settings to be closed');
      await until(() => gone('tasks-organizer'), 'the dialog to go');
    };
    const first_ = await openSettings();
    assert.equal(await page(text(at('tasks-organizer-title'))), first_.title);
    assert.equal(first_.watchedFolder, '~/Desktop');
    assert.equal(first_.destinationFolder, '~/Desktop/Screenshots');
    assert.equal(await page(text(at('tasks-watched'))), '~/Desktop');
    assert.equal(await page(text(at('tasks-destination'))), '~/Desktop/Screenshots');
    assert.equal(await page(text(at('tasks-confidence-label'))), first_.confidenceLabel);
    assert.equal(await page(one(at('tasks-model')) + '.disabled'), first_.models.length === 0);
    // The switch and the status are on the page, not in the dialog.
    assert.equal(await page(has(at('tasks-organizer') + ' ' + at('tasks-active'))), false);

    // Both folders go into the disposable profile, by their whole paths. Only the main
    // process can name a folder; the window is told it changed and draws what the app kept.
    const before = announced;
    await rpc('tasks.setWatchedFolderPath', { path: watched });
    await rpc('tasks.setDestinationFolderPath', { path: filed });
    const folders = await until(async () => {
      const kept = await settings();
      return kept && kept.watchedFolder !== '~/Desktop' && kept.destinationFolder !== '~/Desktop/Screenshots' && kept;
    }, 'both folders to be kept');
    for (const [kept, wanted] of [
      [folders.watchedFolder, watched],
      [folders.destinationFolder, filed],
    ]) {
      assert.ok(path.isAbsolute(kept), 'a folder outside the tasks’ home is kept by its whole path');
      assert.equal(fs.realpathSync(kept), fs.realpathSync(wanted));
    }
    await until(async () => (await page(text(at('tasks-watched')))) === folders.watchedFolder, 'the watched folder on the page');
    await until(
      async () => (await page(text(at('tasks-destination')))) === folders.destinationFolder,
      'the destination on the page'
    );
    assert.ok(announced > before, 'the app says when the task changed');

    // Each setting is changed by its own control, and comes back in the next snapshot.
    const choose = async (testid, id) => {
      await page(openMenu(at(testid)));
      await until(() => page(has(at(testid + '-option'))), 'the options of ' + testid);
      await page(option(testid + '-option', id) + '.click()');
    };
    assert.deepEqual(
      first_.triggers.map((each) => each.id),
      ['save', '5', '15', '60', '1440']
    );
    await page(openMenu(at('tasks-trigger')));
    await until(() => page(has(at('tasks-trigger-option'))), 'the trigger menu');
    assert.deepEqual(
      await page(all(at('tasks-trigger-option'), '[node.dataset.id, node.textContent]')),
      first_.triggers.map((each) => [each.id, each.label])
    );
    await page(option('tasks-trigger-option', '60') + '.click()');
    await until(async () => (await settings()).trigger === '60', 'the trigger to be kept');
    const hourly = first_.triggers.find((each) => each.id === '60').label;
    await until(async () => (await page(text(at('tasks-trigger')))) === hourly, 'the trigger on the page');

    assert.equal(first_.uncertain, 'review');
    await choose('tasks-uncertain', 'leave');
    await until(async () => (await settings()).uncertain === 'leave', 'the uncertain rule to be kept');
    const leave = first_.uncertainOptions.find((each) => each.id === 'leave').label;
    await until(async () => (await page(text(at('tasks-uncertain')))) === leave, 'the uncertain rule on the page');

    assert.equal(first_.acceptsAnyImageName, false);
    await page(click(at('tasks-any-name')));
    await until(async () => (await settings()).acceptsAnyImageName === true, 'every image to be taken');
    await until(async () => (await page(attribute(at('tasks-any-name'), 'aria-checked'))) === 'true', 'the switch on the page');
    await page(click(at('tasks-any-name')));
    await until(async () => (await settings()).acceptsAnyImageName === false, 'only screenshots to be taken');

    const slider = at('tasks-confidence') + ' [role="slider"]';
    const confidence = first_.minimumConfidence;
    await page(one(slider) + '.focus()');
    await page(key(slider, confidence >= 1 ? 'ArrowLeft' : 'ArrowRight'));
    const moved = await until(async () => {
      const current = await settings();
      return current.minimumConfidence !== confidence && current;
    }, 'the slider to move the setting');
    assert.ok(Math.abs(Math.abs(moved.minimumConfidence - confidence) - 0.05) < 1e-9);
    assert.notEqual(moved.confidenceLabel, first_.confidenceLabel);
    await until(
      async () => (await page(text(at('tasks-confidence-label')))) === moved.confidenceLabel,
      'the app’s label beside the slider'
    );

    const instructions = 'File receipts by shop.';
    await page(setText(at('tasks-instructions'), instructions));
    await until(async () => (await settings()).instructions === instructions, 'the instructions to be kept');
    assert.equal(await page(one(at('tasks-instructions')) + '.value'), instructions);
    await page(one(at('tasks-instructions')) + '.blur()');

    // Turning it on. Back to running as each screenshot is saved first.
    await choose('tasks-trigger', 'save');
    await until(async () => (await settings()).trigger === 'save', 'the trigger to be put back');
    let { models } = await settings();
    await closeSettings();
    const paths = [];
    if (models.length === 0) {
      // No installed model takes images: the task stays off, and the window says why.
      await page(click(at('tasks-active')));
      await until(() => page(has(at('tasks-problem'))), 'the problem to be said');
      const refusedState = await snapshot();
      assert.equal(refusedState.detail.active, false);
      assert.equal(await page(text(at('tasks-problem'))), refusedState.problem);
      await until(async () => (await page(attribute(at('tasks-active'), 'aria-checked'))) === 'false', 'the switch to stay off');
      assert.equal(fs.existsSync(plist), false);
      await page(click(at('tasks-problem-dismiss')));
      await until(() => gone('tasks-problem'), 'the problem to be dismissed');
      assert.equal((await snapshot()).problem, undefined);
      paths.push('no model to turn it on with');

      // The dialog says so under the model menu.
      const bare = await openSettings();
      assert.equal(await page(text(at('tasks-model-note'))), bare.modelNote);

      // A model that takes images is installed while the window is open, and is offered.
      if (hub) {
        visionModel(hub);
        models = await until(
          async () => {
            const offered = (await settings()).models;
            return offered.length > 0 && offered;
          },
          'the model that takes images to be offered',
          20000
        );
        assert.deepEqual(
          models.map((each) => each.label),
          [visionName]
        );
        await until(async () => !(await page(one(at('tasks-model')) + '.disabled')), 'the model menu to open for business');
        await until(() => gone('tasks-model-note'), 'the note under the model to go');
      }
      await closeSettings();
    }
    if (models.length) {
      // The first model the app offers, chosen in the dialog.
      await openSettings();
      await page(openMenu(at('tasks-model')));
      await until(() => page(has(at('tasks-model-option'))), 'the model menu');
      assert.deepEqual(
        await page(all(at('tasks-model-option'), '[node.dataset.id, node.textContent]')),
        models.map((each) => [each.id, each.label])
      );
      await page(one(at('tasks-model-option')) + '.click()');
      await until(async () => (await settings()).model === models[0].id, 'the model to be kept');
      await until(() => gone('tasks-model-option'), 'the model menu to close');
      await closeSettings();

      await page(click(at('tasks-active')));
      const on = await until(async () => {
        const state = await snapshot();
        return state.detail.active && state;
      }, 'the task to be turned on');
      assert.equal(on.problem, undefined);
      assert.equal(on.detail.status.tone, 'ok');
      await until(async () => (await page(attribute(at('tasks-status'), 'data-tone'))) === 'ok', 'the status on the page');
      assert.equal(await page(text(at('tasks-status'))), on.detail.status.text);
      assert.equal(await page(attribute(at('tasks-active'), 'aria-checked')), 'true');
      assert.equal(await page(attribute(at('tasks-row'), 'data-tone')), 'ok');
      assert.equal(await page(has(at('tasks-problem'))), false);

      // The launch agent is written under the tasks' own home, and names the tool, what it
      // is to do, that home and the disposable data folder.
      const watcher = fs.readFileSync(plist, 'utf8');
      for (const word of ['localagent-cli', 'organize-screenshot', '--home', '--data-folder'])
        assert.ok(watcher.includes(word), 'the launch agent names ' + word);
      assert.ok(
        watcher.includes(tasksHome) || watcher.includes(fs.realpathSync(tasksHome)),
        'the launch agent names the tasks’ own home'
      );
      assert.ok(
        watcher.includes(dataDir) || watcher.includes(fs.realpathSync(dataDir)),
        'the launch agent names the disposable data folder'
      );
      assert.equal(watcher.includes('StartInterval'), false, 'a watcher has no interval');

      // On a schedule it is written again, with its interval.
      await openSettings();
      await choose('tasks-trigger', '15');
      await until(() => fs.readFileSync(plist, 'utf8').includes('StartInterval'), 'the launch agent to be rewritten');
      assert.equal((await settings()).trigger, '15');
      await closeSettings();
      const scheduled = await snapshot();
      assert.equal(scheduled.detail.active, true);
      assert.equal(scheduled.detail.status.tone, 'ok');
      await until(async () => (await page(text(at('tasks-status')))) === scheduled.detail.status.text, 'the schedule in the status');

      // Off again, and the launch agent is gone.
      await page(click(at('tasks-active')));
      await until(async () => !(await snapshot()).detail.active, 'the task to be turned off');
      await until(() => !fs.existsSync(plist), 'the launch agent to be removed');
      await until(async () => (await page(attribute(at('tasks-status'), 'data-tone'))) === 'off', 'the status to say off');
      assert.equal(await page(attribute(at('tasks-active'), 'aria-checked')), 'false');
      paths.push('the launch agent in a home of its own');
    }

    // A run, by the real tool. It is told the tasks' home, and must never be started on
    // the home of the person at the Mac whatever it is told, so before it is started:
    // both folders are whole paths inside the disposable profile.
    const ready = await openSettings();
    for (const folder of [ready.watchedFolder, ready.destinationFolder]) {
      assert.ok(path.isAbsolute(folder) && !folder.startsWith('~'), 'a run must not be started in a home folder');
      assert.ok(fs.realpathSync(folder).startsWith(fs.realpathSync(root) + path.sep), 'a run stays in the profile');
    }
    await closeSettings();
    assert.equal((await snapshot()).detail.active, false);
    const screenshot = path.join(watched, 'Screenshot test.png');
    fs.writeFileSync(screenshot, 'not an image');
    const written = stamp(screenshot);

    // One click, and no question asked first.
    await page(click(at('tasks-organize-existing')));
    assert.equal(await page(has('[role="alertdialog"], [role="dialog"]')), false);
    await until(() => page(has(at('tasks-run'))), 'the run to be listed', 60000);
    const ended = await until(
      async () => {
        const state = await snapshot();
        const runs = state.detail?.runs ?? [];
        return !state.detail.running && runs.length === 1 && runs[0].tone !== 'running' && state;
      },
      'the run to end',
      60000
    );
    await until(async () => !(await page(one(at('tasks-run-now')) + '.disabled')), 'the run buttons to come back');
    assert.equal(ended.problem, undefined, 'the tool ran');

    // What is not an image is left exactly where and as it was, and nothing was filed.
    assert.deepEqual(stamp(screenshot), written);
    assert.equal(fs.readFileSync(screenshot, 'utf8'), 'not an image');
    assert.deepEqual(fs.readdirSync(watched), ['Screenshot test.png']);
    assert.deepEqual(filesUnder(filed), []);

    // The run is drawn as the app wrote it.
    const [run] = ended.detail.runs;
    assert.equal(run.tone, 'error');
    assert.equal(run.canOpen, false, 'a run of the organizer is not a chat');
    assert.deepEqual(await page(all(at('tasks-run'), 'node.dataset.id')), [run.id]);
    assert.equal(await page(attribute(at('tasks-run'), 'data-tone')), 'error');
    assert.equal(await page(text(at('tasks-run-title'))), run.title);
    assert.equal(await page(text(at('tasks-run-detail'))), run.detail);
    assert.equal(await visible('tasks-clear-runs'), true);
    if (run.items.length) {
      // With a model to ask, the screenshot was taken up and could not be opened. Opening
      // the run shows it.
      assert.equal(run.items.length, 1);
      assert.equal(run.items[0].source, 'Screenshot test.png');
      assert.equal(run.items[0].tone, 'error');
      assert.equal(run.items[0].canReveal, false);
      assert.equal(await page(attribute(at('tasks-run'), 'aria-expanded')), 'false');
      assert.equal(await page(has(at('tasks-run-item'))), false);
      await page(click(at('tasks-run')));
      await until(async () => (await page(attribute(at('tasks-run'), 'aria-expanded'))) === 'true', 'the run to open');
      assert.equal((await snapshot()).detail.runs[0].expanded, true);
      assert.deepEqual(await page(all(at('tasks-run-item'), 'node.dataset.tone')), ['error']);
      assert.equal(await page(text(at('tasks-item-source'))), 'Screenshot test.png');
      assert.equal(await page(text(at('tasks-item-result'))), run.items[0].result);
      assert.equal(await page(has(at('tasks-item-reveal'))), false);
      await page(click(at('tasks-run')));
      await until(async () => (await page(attribute(at('tasks-run'), 'aria-expanded'))) === 'false', 'the run to shut');
    } else {
      // With no model to ask, the run could not start, and says so: there is nothing to open.
      assert.equal(models.length, 0);
      assert.equal(run.title.length > 0, true);
      assert.equal(await page(attribute(at('tasks-run'), 'aria-expanded')), null);
    }

    // Pictures of the real window, for development only (see screenshots.cjs).
    const shots = process.env.LOCALAGENT_SMOKE_SHOTS && path.resolve(process.env.LOCALAGENT_SMOKE_SHOTS);
    if (shots) {
      fs.mkdirSync(shots, { recursive: true });
      if (run.items.length) await page(click(at('tasks-run')));
      await delay(400);
      fs.writeFileSync(path.join(shots, 'tasks-window.png'), (await tasks.webContents.capturePage()).toPNG());
      if (run.items.length) await page(click(at('tasks-run')));
    }

    // Clear removes the run, and the page says there is none.
    await page(click(at('tasks-clear-runs')));
    await until(() => page(has(at('tasks-no-runs'))), 'the empty history');
    assert.deepEqual((await snapshot()).detail.runs, []);
    assert.equal(await page(has(at('tasks-run'))), false);
    assert.equal(await visible('tasks-clear-runs'), false);
    // The screenshot is no run's to remove.
    assert.deepEqual(stamp(screenshot), written);

    // Deleting it asks first, with the app's words, and takes everything of it away.
    await page(click(at('tasks-delete')));
    await until(() => page(has(at('tasks-delete-dialog'))), 'the question');
    assert.equal(await page(has(at('tasks-delete-dialog-title'))), true);
    assert.ok((await page(text(at('tasks-delete-dialog')))).includes((await snapshot()).detail.deleteMessage));
    await page(click(at('tasks-delete-cancel')));
    await until(() => gone('tasks-delete-dialog'), 'the question to close');
    assert.equal((await snapshot()).tasks.length, 1, 'cancelling deleted nothing');
    await page(click(at('tasks-delete')));
    await until(() => page(has(at('tasks-delete-dialog'))), 'the question again');
    await page(click(at('tasks-delete-confirm')));
    await until(async () => (await snapshot()).tasks.length === 0, 'the organizer to be deleted');
    await until(() => page(has(at('tasks-empty'))), 'the invitation to be back');
    assert.equal(fs.existsSync(plist), false);
    assert.deepEqual(stamp(screenshot), written, 'deleting the task leaves the screenshots alone');
    paths.push('a run by the real tool, clearing and deleting');

    // --- A scheduled task -----------------------------------------------------------

    // The form opens from the invitation, blank, and cannot be saved yet.
    await page(click(at('tasks-empty-new')));
    const blank = await until(async () => (await snapshot()).form, 'the form');
    await until(() => page(has(at('tasks-form'))), 'the form dialog');
    assert.equal(blank.title, 'New scheduled task');
    assert.equal(blank.canSubmit, false);
    assert.ok(blank.hint);
    assert.equal(blank.model, 'default', 'the default model: none is chosen here');
    assert.equal(await page(text(at('tasks-form-title'))), blank.title);
    assert.equal(await page(one(at('tasks-form-submit')) + '.disabled'), true);
    assert.equal(await page(text(at('tasks-form-hint'))), blank.hint);
    assert.equal(await page(one(at('tasks-form-name')) + '.placeholder'), blank.namePlaceholder);
    // A new task is an agent, in a folder of its own.
    assert.equal(blank.mode, 'agent');
    assert.deepEqual(blank.modes.map((each) => each.id), ['agent', 'chat']);
    assert.equal(blank.folder, 'A folder of its own');
    assert.equal(blank.canClearFolder, false);
    assert.equal(await page(attribute(at('tasks-form-mode-option', '[data-id="agent"]'), 'aria-checked')), 'true');
    assert.equal(await page(text(at('tasks-form-folder'))), blank.folder);
    assert.equal(await visible('tasks-form-clear-folder'), false);
    assert.equal(await page(text(at('tasks-form-folder-note'))), blank.folderNote);
    assert.equal(await page(text(at('tasks-form-schedule-note'))), blank.scheduleNote);

    // Escape closes it with nothing saved, and it can be opened again.
    await page(pressEscape);
    await until(async () => !(await snapshot()).form, 'the form to be cancelled');
    await until(() => gone('tasks-form'), 'the dialog to go');
    assert.deepEqual((await snapshot()).tasks, []);
    await page(click(at('tasks-empty-new')));
    await until(() => page(has(at('tasks-form'))), 'the form again');

    const name = 'Packaged test digest';
    const body = 'Say hello and nothing else.';
    await page(setText(at('tasks-form-name'), name));
    await page(setText(at('tasks-form-instructions'), body));
    const filled = await until(async () => {
      const { form } = await snapshot();
      return form?.name === name && form.instructions === body && form;
    }, 'the draft to be kept');
    assert.equal(filled.canSubmit, true);
    assert.equal(filled.hint, undefined);
    await until(async () => !(await page(one(at('tasks-form-submit')) + '.disabled')), 'Create to be allowed');
    // The cadence is chosen in the page, and the time and day follow it.
    await choose('tasks-form-cadence', 'weekly');
    const weekly = await until(async () => {
      const { form } = await snapshot();
      return form.cadence === 'weekly' && form;
    }, 'the cadence to be kept');
    assert.ok(weekly.time && weekly.day);
    await until(() => page(has(at('tasks-form-day'))), 'the day menu');
    assert.equal(await page(one(at('tasks-form-time')) + '.value'), weekly.time);
    await page(setText(at('tasks-form-time'), '07:45'));
    await until(async () => (await snapshot()).form.time === '07:45', 'the time to be kept');
    await choose('tasks-form-cadence', 'daily');
    await until(async () => (await snapshot()).form.day === undefined, 'the day to go');
    await until(() => gone('tasks-form-day'), 'the day menu to go');
    assert.equal(await page(text(at('tasks-form-schedule-note'))), (await snapshot()).form.scheduleNote);

    await page(click(at('tasks-form-submit')));
    const made = await until(async () => {
      const state = await snapshot();
      return !state.form && state.tasks.length === 1 && state.detail && state;
    }, 'the task to be created');
    await until(() => gone('tasks-form'), 'the form to close');
    const id = made.selected;
    assert.equal(made.detail.kind, 'instructions');
    assert.equal(made.detail.name, name);
    assert.ok(made.detail.facts.some((fact) => fact.label === 'Runs as'));
    assert.equal(made.detail.facts.find((fact) => fact.label === 'Folder')?.value, 'A folder of its own');
    assert.equal(made.detail.instructions, body);
    assert.equal(made.detail.active, true);
    assert.equal(made.problem, undefined);
    // Its file is where the app keeps tasks, with the name and the instructions.
    const file = path.join(dataDir, 'tasks', id, 'TASK.md');
    const written_ = fs.readFileSync(file, 'utf8');
    assert.ok(written_.includes(name), 'TASK.md names the task');
    assert.ok(written_.includes(body), 'TASK.md holds the instructions');
    assert.ok(/^mode: agent$/m.test(written_), 'a new task is an agent');
    assert.ok(!/^folder:/m.test(written_), 'with no folder named: it has its own');
    // It is in the list with its page.
    assert.deepEqual(await page(all(at('tasks-row'), 'node.dataset.id')), [id]);
    assert.equal(await page(attribute(at('tasks-row'), 'aria-current')), 'true');
    assert.ok((await page(text(at('tasks-row')))).includes(name));
    assert.equal(await page(text(at('tasks-title'))), name);
    assert.equal(await page(text(at('tasks-detail-instructions'))), body);
    assert.equal(await page(text(at('tasks-status'))), made.detail.status.text);
    assert.equal(await page(attribute(at('tasks-active'), 'aria-checked')), 'true');
    assert.equal(await visible('tasks-organize-existing'), false);
    assert.ok((await page(text(at('tasks-facts')))).includes('Schedule'));

    // Editing the task through each way to run and to schedule, against the real bridge.
    // It ends as an agent in a folder of its own, daily, for what follows.
    const taskFile = () => fs.readFileSync(file, 'utf8');
    const editForm = async () => {
      await page(click(at('tasks-edit')));
      await until(async () => (await snapshot()).form, 'the edit form');
      await until(() => page(has(at('tasks-form'))), 'the form dialog');
    };
    const saveForm = async () => {
      await page(click(at('tasks-form-submit')));
      await until(async () => !(await snapshot()).form, 'the form to be saved');
      await until(() => gone('tasks-form'), 'the form to close');
    };
    const draft = async () => (await snapshot()).form;

    // A plain chat has no folder: the row goes, the file says so, and so do the facts.
    await editForm();
    await page(click(at('tasks-form-mode-option', '[data-id="chat"]')));
    const asChat = await until(async () => (await draft()).mode === 'chat' && (await draft()), 'the mode to be kept');
    assert.equal(asChat.folder, undefined);
    await until(() => gone('tasks-form-folder'), 'the folder row to go');
    assert.equal(await visible('tasks-form-choose-folder'), false);
    assert.equal(await page(text(at('tasks-form-folder-note'))), asChat.folderNote);
    await saveForm();
    assert.ok(/^mode: chat$/m.test(taskFile()), 'TASK.md says chat');
    assert.equal((await snapshot()).detail.facts.some((fact) => fact.label === 'Folder'), false);
    assert.equal((await snapshot()).detail.facts.find((fact) => fact.label === 'Runs as')?.value.startsWith('A plain chat'), true);

    // Every few minutes.
    await editForm();
    await choose('tasks-form-cadence', 'minutes');
    const minutes = await until(async () => (await draft()).cadence === 'minutes' && (await draft()), 'every few minutes');
    assert.equal(typeof minutes.interval, 'number');
    await until(() => page(has(at('tasks-form-interval'))), 'the interval field');
    assert.equal(await gone('tasks-form-time'), true);
    await page(setText(at('tasks-form-interval'), '20'));
    await until(async () => (await draft()).interval === 20, 'the interval to be kept');
    await until(
      async () => (await page(text(at('tasks-form-schedule-note')))) === (await draft()).scheduleNote,
      'the note to follow the interval'
    );
    await saveForm();
    assert.ok(/^every: 20$/m.test(taskFile()), 'TASK.md says every: 20');

    // Hourly at a minute.
    await editForm();
    await choose('tasks-form-cadence', 'hourly');
    await until(() => page(has(at('tasks-form-minute'))), 'the minute field');
    await page(setText(at('tasks-form-minute'), '7'));
    await until(async () => (await draft()).minute === 7, 'the minute to be kept');
    await saveForm();
    assert.ok(/^minute: 7$/m.test(taskFile()), 'TASK.md says minute: 7');

    // Custom: a bad schedule is said, in place of the note, and cannot be saved.
    await editForm();
    await choose('tasks-form-cadence', 'custom');
    const custom = await until(async () => (await draft()).cadence === 'custom' && (await draft()), 'a custom schedule');
    await until(() => page(has(at('tasks-form-cron'))), 'the cron field');
    assert.equal(await page(one(at('tasks-form-cron')) + '.placeholder'), custom.cronPlaceholder);
    await page(setText(at('tasks-form-cron'), '*/5 * *'));
    const bad = await until(async () => (await draft()).scheduleProblem && (await draft()), 'the problem');
    assert.equal(bad.canSubmit, false);
    await until(() => page(has(at('tasks-form-schedule-problem'))), 'the problem on the page');
    assert.equal(await page(text(at('tasks-form-schedule-problem'))), bad.scheduleProblem);
    assert.equal(await page(attribute(at('tasks-form-cron'), 'aria-invalid')), 'true');
    assert.equal(await visible('tasks-form-schedule-note'), false);
    assert.equal(await page(one(at('tasks-form-submit')) + '.disabled'), true);
    await page(setText(at('tasks-form-cron'), '*/5 9-17 * * 1-5'));
    await until(async () => !(await draft()).scheduleProblem, 'the problem to go');
    await until(() => gone('tasks-form-schedule-problem'), 'the problem to leave the page');
    await until(async () => !(await page(one(at('tasks-form-submit')) + '.disabled')), 'Create to be allowed');
    await saveForm();
    assert.ok(/^cron: .*\*\/5 9-17 \* \* 1-5/m.test(taskFile()), 'TASK.md says cron');

    // Back to a daily agent in a folder of its own.
    await editForm();
    await page(click(at('tasks-form-mode-option', '[data-id="agent"]')));
    await choose('tasks-form-cadence', 'daily');
    await until(async () => {
      const form = await draft();
      return form.mode === 'agent' && form.cadence === 'daily' && form.folder === 'A folder of its own' && form;
    }, 'an agent, daily, in its own folder');
    await saveForm();
    assert.ok(/^mode: agent$/m.test(taskFile()) && !/^folder:/m.test(taskFile()));
    assert.equal((await snapshot()).detail.facts.find((fact) => fact.label === 'Folder')?.value, 'A folder of its own');

    // Run now. The task uses the model a new chat starts with, and with none installed there is none, so
    // nothing is loaded: the run fails at once and says there is no model to use.
    if (!hub && process.env.LOCALAGENT_MODEL_TESTS === '1') {
      // A run that loads real weights: the task is given an installed model, its run
      // completes, and the run's chat opens from the history with the model's answer.
      await page(click(at('tasks-edit')));
      const choosing = await until(async () => (await snapshot()).form, 'the form, to choose a model');
      const desired = process.env.LOCALAGENT_ELECTRON_MODEL;
      const option = choosing.models.find(
        (each) => each.id !== 'default' && (!desired || each.id.includes(desired) || each.label.includes(desired))
      );
      assert.ok(option, 'an installed chat model for the task');
      await rpc('tasks.setDraftModel', { id: option.id });
      await until(async () => (await snapshot()).form?.model === option.id, 'the model to be kept');
      await page(click(at('tasks-form-submit')));
      await until(async () => !(await snapshot()).form, 'the task to be saved with its model');
      assert.ok(fs.readFileSync(file, 'utf8').includes('model:'), 'TASK.md names the model');
      assert.ok(/^mode: agent$/m.test(fs.readFileSync(file, 'utf8')), 'the task is still an agent');
      const before = new Set(BrowserWindow.getAllWindows().map((window) => window.id));
      await page(click(at('tasks-run-now')));
      await until(async () => (await snapshot()).detail.running, 'the run to start');
      const ran = await until(
        async () => {
          const state = await snapshot();
          const runs = state.detail?.runs ?? [];
          return !state.detail.running && runs.length === 1 && runs[0].tone !== 'running' && state;
        },
        'the real run to end',
        240000
      );
      const [real] = ran.detail.runs;
      assert.equal(real.tone, 'ok', 'the run completed: ' + real.title);
      assert.equal(real.canOpen, true, 'a completed run has a chat to open');
      assert.ok(
        fs.statSync(path.join(dataDir, 'tasks', id, 'files')).isDirectory(),
        'the agent worked in the task’s own folder'
      );
      // Its chat is a saved chat like any other, titled with the task's name.
      const listed = (await chat('snapshot', {}, win)).groups.flatMap((group) => group.chats);
      assert.ok(listed.some((each) => each.title === name), 'the run is in the sidebar under the task’s name');
      // A click on the run opens that chat in a window: the instructions, then an answer.
      await until(() => page(has('button' + at('tasks-run'))), 'the run to be openable');
      await page(click('button' + at('tasks-run')));
      const opened = await until(
        // The Swift transcript can be ready before navigation starts. Wait for the
        // chat page to load in either mode so closing it cannot abort navigation.
        () => BrowserWindow.getAllWindows().find((window) =>
          !before.has(window.id) && !window.isDestroyed() &&
          window.webContents.getURL() === win.webContents.getURL() && windowReady(window)
        ),
        'the run’s chat window',
        20000
      );
      const transcript = await until(
        async () => {
          const state = await chat('snapshot', {}, opened).catch(() => null);
          return state?.messages?.length >= 2 && state;
        },
        'the run’s conversation',
        20000
      );
      assert.equal(transcript.title, name);
      assert.equal(transcript.messages[0].role, 'user');
      assert.equal(transcript.messages[0].text, body);
      const answer = transcript.messages.find((row) => row.role === 'assistant');
      assert.ok(answer && (answer.text || answer.thinking || answer.content), 'the model answered in the run’s chat');
      if (shots) {
        await delay(400);
        fs.writeFileSync(path.join(shots, 'tasks-window-scheduled.png'), (await tasks.webContents.capturePage()).toPNG());
        fs.writeFileSync(path.join(shots, 'tasks-run-chat.png'), (await opened.webContents.capturePage()).toPNG());
      }
      const closed = once(opened, 'closed');
      opened.close();
      await closed;
      if (headful) tasks.show();
      paths.push('a scheduled task and a real run of it, opened from the history');
    } else if (!hub) {
      paths.push('a scheduled task (its run not pressed: the models are real)');
    } else {
      modelsBefore = await modelCount();
      await hideModels();
      await page(click(at('tasks-run-now')));
      const failed = await until(
        async () => {
          const state = await snapshot();
          const runs = state.detail?.runs ?? [];
          return !state.detail.running && runs.length === 1 && runs[0].tone !== 'running' && state;
        },
        'the run to end',
        30000
      );
      const [attempt] = failed.detail.runs;
      assert.equal(attempt.tone, 'error');
      assert.ok(/no model to use/i.test(attempt.title), 'the run says there is no model to use: ' + attempt.title);
      assert.equal(attempt.canOpen, false, 'a run that never started has no chat to open');
      assert.deepEqual(attempt.items, []);
      await until(async () => (await page(text(at('tasks-run-title')))) === attempt.title, 'the run on the page');
      assert.equal(await page(attribute(at('tasks-run'), 'data-tone')), 'error');
      assert.equal(await page(has('button' + at('tasks-run'))), false);
      assert.equal(await page(one(at('tasks-run-now')) + '.disabled'), false);
      if (shots) {
        await delay(400);
        fs.writeFileSync(path.join(shots, 'tasks-window-scheduled.png'), (await tasks.webContents.capturePage()).toPNG());
      }
      await restoreModels();
      paths.push('a scheduled task and its run');
    }

    // Pause: the switch goes off, the row says so, and the task is still there.
    await page(click(at('tasks-active')));
    const paused = await until(async () => {
      const state = await snapshot();
      return !state.detail.active && state;
    }, 'the task to be paused');
    assert.equal(paused.detail.status.tone, 'off');
    assert.equal(paused.tasks[0].tone, 'off');
    await until(async () => (await page(attribute(at('tasks-active'), 'aria-checked'))) === 'false', 'the switch to go off');
    await until(async () => (await page(attribute(at('tasks-row'), 'data-tone'))) === 'off', 'the row to say paused');
    assert.equal(await page(text(at('tasks-status'))), paused.detail.status.text);
    // Resume it.
    await page(click(at('tasks-active')));
    await until(async () => (await snapshot()).detail.active, 'the task to be resumed');

    // Edit: the form opens on the task, and saves what was changed.
    await page(click(at('tasks-edit')));
    const editing = await until(async () => (await snapshot()).form, 'the edit form');
    assert.equal(editing.title, 'Edit scheduled task');
    assert.equal(editing.submitTitle, 'Save');
    assert.equal(editing.name, name);
    assert.equal(editing.instructions, body);
    await until(() => page(has(at('tasks-form'))), 'the form dialog');
    assert.equal(await page(one(at('tasks-form-name')) + '.value'), name);
    assert.equal(await page(one(at('tasks-form-instructions')) + '.value'), body);
    assert.equal(await page(text(at('tasks-form-submit'))), 'Save');
    const renamed = 'Packaged test digest, edited';
    await page(setText(at('tasks-form-name'), renamed));
    await until(async () => (await snapshot()).form.name === renamed, 'the new name to be kept');
    await page(click(at('tasks-form-submit')));
    await until(async () => {
      const state = await snapshot();
      return !state.form && state.detail?.name === renamed;
    }, 'the edit to be saved');
    await until(async () => (await page(text(at('tasks-title')))) === renamed, 'the new name on the page');
    assert.ok(fs.readFileSync(path.join(dataDir, 'tasks', (await snapshot()).selected, 'TASK.md'), 'utf8').includes(renamed));

    // Delete: asked first, and then it and its runs are gone.
    const doomed = (await snapshot()).selected;
    await page(click(at('tasks-delete')));
    await until(() => page(has(at('tasks-delete-dialog'))), 'the question');
    assert.ok((await page(text(at('tasks-delete-dialog')))).includes((await snapshot()).detail.deleteMessage));
    await page(click(at('tasks-delete-confirm')));
    await until(async () => (await snapshot()).tasks.length === 0, 'the task to be deleted');
    await until(() => page(has(at('tasks-empty'))), 'the invitation to be back');
    assert.equal(fs.existsSync(path.join(dataDir, 'tasks', doomed)), false, 'its folder is removed');

    // Nothing the window did was refused by its content security policy, menus included.
    assert.equal(violations, 0, 'the Tasks window broke its content security policy');
    assert.equal(await page('window.policyEvents'), 0);

    // Closing the window lets go of the task.
    async function closeTasks(window) {
      const closed = once(window, 'closed');
      window.close();
      await closed;
      await until(() => rejects(snapshot()), 'the app to let go of the task');
      assert.deepEqual(tasksWindows(), []);
    }
    await closeTasks(tasks);
    if (!headful) {
      await openFromSidebar();
      const reopened = await until(() => tasksWindows().find(windowReady), 'the Scheduled row to reopen Tasks');
      await closeTasks(reopened);
    }

    // Nothing was written to, or taken from, the home of the person at the Mac.
    assert.equal(fs.existsSync(plist), false);
    assert.deepEqual(stamp(realPlist), realPlistBefore, 'the real launch agent is as it was found');
    process.stdout.write('The Tasks window passed: ' + paths.join(', ') + ', and a scheduled task paused, edited and deleted.\n');
  } finally {
    app.off('web-contents-created', watch);
    stopListening();
    await restoreModels();
    for (const window of tasksWindows()) window.destroy();
    fs.rmSync(path.join(watched, 'Screenshot test.png'), { force: true });
    // The model goes again, and the checks that follow find the models they expect.
    if (hub && fs.existsSync(path.join(hub, visionName))) {
      fs.rmSync(path.join(hub, visionName), { recursive: true, force: true });
      await until(
        async () => !(await chat('snapshot', {}, win)).models.some((model) => model.name === visionName || model.repoID === visionName),
        'the model that takes images to be gone',
        20000
      );
    }
    focusWindow(win);
  }
}

module.exports = { verifyTasksWindow };
