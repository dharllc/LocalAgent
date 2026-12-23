'use strict';

// Keep the production archive intact. Launch the packaged binary with its real Swift
// module and Metal bundles under an isolated entry point and bundle identifier.
// The test entry point and its ability to inspect windows are never shipped.
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { execFileSync, spawnSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { headful } = require('../tests/desktop.cjs');

async function main() {
  const built = path.resolve('build/LocalAgent-darwin-arm64/LocalAgent.app');
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'localagent-electron-test-'));
  const clone = path.join(temp, 'LocalAgent.app');
  const bundleID = 'com.dharllc.LocalAgent.Electron.Test.' + randomUUID();
  const defaultsFile = path.join(os.homedir(), 'Library/Preferences', bundleID + '.plist');
  try {
    execFileSync('cp', ['-cR', built, clone]);
    // AppKit stores its own open-panel preferences under the main bundle identifier.
    execFileSync('/usr/bin/plutil', [
      '-replace', 'CFBundleIdentifier', '-string', bundleID, path.join(clone, 'Contents/Info.plist'),
    ]);
    // Keep both launches out of the Dock from the start, before the driver runs.
    if (!headful) {
      execFileSync('/usr/bin/plutil', [
        '-replace', 'LSUIElement', '-bool', 'YES', path.join(clone, 'Contents/Info.plist'),
      ]);
    }
    const resources = path.join(clone, 'Contents/Resources');
    fs.renameSync(path.join(resources, 'app.asar'), path.join(resources, 'production.asar'));
    const harness = path.join(resources, 'app');
    fs.mkdirSync(harness);
    fs.writeFileSync(
      path.join(harness, 'package.json'),
      JSON.stringify({
        name: 'localagent-electron-test',
        version: execFileSync('../scripts/version.sh').toString().trim(),
        main: 'driver.cjs',
      })
    );
    fs.copyFileSync('tests/driver.cjs', path.join(harness, 'driver.cjs'));
    fs.copyFileSync('tests/desktop.cjs', path.join(harness, 'desktop.cjs'));
    fs.copyFileSync('tests/page.cjs', path.join(harness, 'page.cjs'));
    fs.copyFileSync('tests/renderer-controls.cjs', path.join(harness, 'renderer-controls.cjs'));
    fs.copyFileSync('tests/chats.cjs', path.join(harness, 'chats.cjs'));
    fs.copyFileSync('tests/auxiliary.cjs', path.join(harness, 'auxiliary.cjs'));
    fs.copyFileSync('tests/parity.cjs', path.join(harness, 'parity.cjs'));
    fs.copyFileSync('tests/chat-parity-ui.cjs', path.join(harness, 'chat-parity-ui.cjs'));
    fs.copyFileSync('tests/surfaces.cjs', path.join(harness, 'surfaces.cjs'));
    fs.copyFileSync('tests/analytics-window.cjs', path.join(harness, 'analytics-window.cjs'));
    fs.copyFileSync('tests/tasks-window.cjs', path.join(harness, 'tasks-window.cjs'));
    fs.copyFileSync('tests/settings-window.cjs', path.join(harness, 'settings-window.cjs'));
    fs.copyFileSync('tests/screenshots.cjs', path.join(harness, 'screenshots.cjs'));
    fs.copyFileSync('tests/remote.cjs', path.join(harness, 'remote.cjs'));
    fs.copyFileSync('tests/trace-export.cjs', path.join(harness, 'trace-export.cjs'));
    // Load the window observer before launch finishes and avoid compiling any
    // helpers while the headful suite has the desktop.
    for (const name of ['open-panel', 'native-windows', 'surface-helper']) {
      execFileSync('xcrun', [
        'clang', '-arch', 'arm64', '-bundle', '-undefined', 'dynamic_lookup', '-framework', 'AppKit',
        '-I', 'node_modules/node-api-headers/include', 'tests/' + name + '.m',
        '-o', path.join(harness, name + '.node'),
      ]);
    }
    fs.copyFileSync(
      '../core/Tests/MCPClientTests/Fixtures/fixture-server.sh',
      path.join(temp, 'fixture-server.sh')
    );
    // The generated video the parity checks seed a chat with (tests/parity.cjs).
    fs.copyFileSync('tests/fixtures/kite.mp4', path.join(temp, 'kite.mp4'));
    execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', clone], { stdio: 'ignore' });
    const agentCheckpoint = process.env.LOCALAGENT_ELECTRON_AGENT_MODEL;
    // UserDefaults' argument domain belongs only to this disposable process. The MLX
    // checkpoint can only propose write_file and each turn is capped at one model step.
    const testArguments = agentCheckpoint
      ? [
          '-disabledTools',
          '(list_files, read_file, search, edit_file, run_command)',
          '-toolStepLimits',
          '<plist version="1.0"><dict><key>agent</key><integer>1</integer></dict></plist>',
        ]
      : [];
    if (process.env.LOCALAGENT_MODEL_TESTS === '1') {
      fs.copyFileSync(
        '../core/Tests/InferenceTests/Fixtures/Inkling2/released/shapes.png',
        path.join(temp, 'shapes.png')
      );
      if (!agentCheckpoint)
        testArguments.push('-defaultGenerationSettings', '{"temperature":0,"maxTokens":64}');
    }
    const dataDir = path.join(temp, 'data');
    const shots = process.env.LOCALAGENT_SMOKE_SHOTS && path.resolve(process.env.LOCALAGENT_SMOKE_SHOTS);
    const marker = 'private-electron-test-' + randomUUID();
    process.stdout.write(headful
      ? 'Headful run. The test app will show windows and take focus.\n'
      : 'Hidden run. Use make test-headful for native panels, window focus and macOS tabs.\n');
    for (const [phase, markerFile] of [
      ['first', 'finished'],
      ['relaunch', 'restored'],
    ]) {
      const result = spawnSync(path.join(clone, 'Contents/MacOS/LocalAgent'), testArguments, {
        env: {
          ...process.env,
          LOCALAGENT_SMOKE_ROOT: temp,
          LOCALAGENT_SMOKE_DATA: dataDir,
          LOCALAGENT_SMOKE_MARKER: marker,
          LOCALAGENT_SMOKE_RELAUNCH: phase === 'relaunch' ? '1' : '0',
          // Pictures of the real windows, for development only (tests/screenshots.cjs).
          ...(shots ? { LOCALAGENT_SMOKE_SHOTS: shots } : {}),
        },
        stdio: 'inherit',
        timeout:
          (agentCheckpoint ? 420000 : process.env.LOCALAGENT_MODEL_TESTS === '1' ? 300000 : 90000) +
          (shots ? 180000 : 0),
      });
      if (result.error || result.status !== 0 || !fs.existsSync(path.join(temp, markerFile))) {
        throw result.error || new Error('The packaged Electron ' + phase + ' check failed.');
      }
    }
    function containsPrivateText(file) {
      if (!fs.existsSync(file)) return false;
      const bytes = fs.readFileSync(file);
      return ['utf8', 'utf16le'].some((encoding) => bytes.includes(Buffer.from(marker, encoding)));
    }
    for (const file of fs.readdirSync(dataDir, { recursive: true, withFileTypes: true })) {
      if (file.isFile() && containsPrivateText(path.join(file.parentPath, file.name))) {
        throw new Error('Anonymous text was found in the Electron profile.');
      }
    }
    if (containsPrivateText(defaultsFile)) throw new Error('Anonymous text was found in preferences.');
    process.stdout.write(
      'Packaged Electron checks passed, including window restoration and the anonymous profile disk check.\n'
    );
  } finally {
    // `defaults delete` empties the domain and leaves its file, so every run used to add
    // one to ~/Library/Preferences. The file goes too, and so does the folder WebKit made
    // for this bundle identifier.
    spawnSync('/usr/bin/defaults', ['delete', bundleID], { stdio: 'ignore' });
    fs.rmSync(defaultsFile, { force: true });
    fs.rmSync(path.join(os.homedir(), 'Library/WebKit', bundleID), { recursive: true, force: true });
    fs.rmSync(temp, { recursive: true, force: true });
  }
}

main().catch((error) => {
  process.stderr.write(error.message + '\n');
  process.exitCode = 1;
});
