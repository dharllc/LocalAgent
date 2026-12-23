import { packager } from '@electron/packager';
import fs from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';

const root = process.cwd();
const read = (...args) => execFileSync(...args, { encoding: 'utf8' }).trim();
const { version, changelog } = JSON.parse(read('../scripts/version.sh', ['bundle']));
const stamp = (mode) => read('../scripts/build-stamp.sh', [mode]);
const build = stamp('label');
const manifest = JSON.parse(await fs.readFile('package.json', 'utf8'));
const stage = path.resolve('build/package');
const products = path.resolve('build/DerivedData/Build/Products/Release');
const bundles = (await fs.readdir(products)).filter((name) => name.endsWith('.bundle'));
if (!bundles.includes('mlx-swift_Cmlx.bundle')) throw new Error('Missing the MLX Metal resource bundle');
await fs.access(path.join(products, 'mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib'));
await fs.rm(stage, { recursive: true, force: true });
await fs.mkdir(stage, { recursive: true });
await fs.cp('main', path.join(stage, 'main'), { recursive: true });
// The built pages, scripts and styles. The renderer's source is not in the app.
await fs.access('build/renderer/index.html');
await fs.cp('build/renderer', path.join(stage, 'renderer'), { recursive: true });
await fs.cp('build/phone', path.join(stage, 'phone'), { recursive: true });
await fs.copyFile('assets/AppIcon.appiconset/icon_512.png', path.join(stage, 'phone/icon.png'));
await fs.writeFile(
  path.join(stage, 'package.json'),
  JSON.stringify({
    name: manifest.name,
    productName: manifest.productName,
    version,
    main: manifest.main,
    private: true,
    localAgentBuild: build,
  })
);
await fs.writeFile('build/resources/CHANGELOG.md', changelog);
const [output] = await packager({
  dir: stage,
  name: manifest.productName,
  out: path.resolve('build'),
  // The packager empties its working directory when it starts. Its default is one
  // directory for the whole Mac, so two checkouts packaging at once break each other.
  tmpdir: path.resolve('build/packager'),
  platform: 'darwin',
  arch: 'arm64',
  electronVersion: manifest.devDependencies.electron,
  appVersion: version,
  appBundleId: 'com.dharllc.LocalAgent.Electron',
  overwrite: true,
  prune: false,
  asar: true,
  icon: path.join(root, 'build/LocalAgent.icns'),
  extendInfo: {
    LSMinimumSystemVersion: '27.0',
    LSApplicationCategoryType: 'public.app-category.productivity',
    LocalAgentBuild: build,
    LocalAgentSourceHash: stamp('hash'),
  },
  extraResource: [
    path.resolve('build/resources/CHANGELOG.md'),
    path.resolve('build/resources/LocalAgent.node'),
    ...bundles.map((name) => path.join(products, name)),
  ],
});
const built = path.join(output, manifest.productName + '.app');
// The command-line tool goes beside the app's executable, so that its main bundle is the
// app and it finds the Metal shaders and resource bundles in Contents/Resources. It cannot
// be named localagent there: the app's executable is LocalAgent, the same name on a
// file system that ignores case.
await fs.copyFile(path.join(products, 'localagent-cli'), path.join(built, 'Contents/MacOS/localagent-cli'));
// Sign ad hoc, after adding the native module and resources. That is enough to run the app on
// the Mac that built it. Giving the built app to others would need a Developer ID and
// notarization.
execFileSync('/usr/bin/codesign', ['--force', '--deep', '--sign', '-', built], { stdio: 'inherit' });
console.log('Built ' + built);
