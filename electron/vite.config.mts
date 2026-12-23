import { createRequire } from 'node:module';
import path from 'node:path';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';
import { defineConfig } from 'vitest/config';

const here = import.meta.dirname;
const root = path.join(here, 'renderer');
// The protocol handler in main/policy.cjs swaps this placeholder for a fresh nonce
// on every document it serves, and names the nonce in that document's CSP.
const { noncePlaceholder, contentSecurityPolicy } = createRequire(import.meta.url)('./main/policy.cjs');

// The policy is also written into every page, so it holds however the page is served.
// (frame-ancestors only means something in a header; the protocol handler sends it.)
const policyInPage = {
  name: 'localagent-content-security-policy',
  transformIndexHtml: () => [
    {
      tag: 'meta',
      attrs: {
        'http-equiv': 'Content-Security-Policy',
        content: contentSecurityPolicy(noncePlaceholder).replace("; frame-ancestors 'none'", ''),
      },
      injectTo: 'head-prepend' as const,
    },
  ],
};

// One Vite project with one HTML entry per kind of window. A new surface adds its
// page here, its code under renderer/src/surfaces/, and its kind to main/policy.cjs.
const surfaces = {
  chat: path.join(root, 'index.html'),
  settings: path.join(root, 'settings.html'),
  analytics: path.join(root, 'analytics.html'),
  tasks: path.join(root, 'tasks.html'),
};

// The mobile site is a separate build, never an asset in the offline desktop session.
// The gallery builds it with the offline policy and a fixture entry instead of the client.
export default defineConfig(({ mode }) => {
  const phone = mode === 'phone' || mode === 'phone-gallery';
  const directory = phone ? path.join(here, 'phone') : root;
  return {
    root: directory,
    base: './',
    cacheDir: path.join(here, 'node_modules/.vite'),
    plugins: [react(), tailwindcss(), mode !== 'phone' && policyInPage],
    resolve: { alias: { '@': path.join(root, 'src') } },
    html: { cspNonce: noncePlaceholder },
    build: {
      // Git-ignored, and the only renderer directory scripts/package.mjs packages.
      outDir: path.join(here, 'build', phone ? mode : 'renderer'),
      emptyOutDir: true,
      sourcemap: false,
      assetsInlineLimit: 0,
      modulePreload: { polyfill: false },
      // Read from the app's own bundle, never fetched: a script's size costs no round trip.
      chunkSizeWarningLimit: 1024,
      rolldownOptions: {
        input: phone ? path.join(directory, mode === 'phone-gallery' ? 'gallery.html' : 'index.html') : surfaces,
      },
    },
    test: {
      dir: path.join(here, 'tests/renderer'),
      environment: 'jsdom',
      setupFiles: [path.join(here, 'tests/renderer/setup.ts')],
      restoreMocks: true,
    },
  };
});
