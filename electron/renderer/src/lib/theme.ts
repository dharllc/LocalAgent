export type Appearance = 'system' | 'light' | 'dark';

// The app's appearance preference decides the theme; "system" follows macOS as it
// changes. An anonymous chat window is always dark, with its own tint.
let appearance: Appearance = 'system';
let anonymous = false;
const system = typeof matchMedia === 'function' ? matchMedia('(prefers-color-scheme: dark)') : undefined;

function paint() {
  const root = document.documentElement;
  const dark = anonymous || appearance === 'dark' || (appearance === 'system' && Boolean(system?.matches));
  root.classList.toggle('dark', dark);
  root.classList.toggle('anonymous', anonymous);
  root.dataset.appearance = anonymous ? 'dark' : appearance;
}

system?.addEventListener('change', paint);

export function setAppearance(next: Appearance | undefined, isAnonymous = false) {
  appearance = next === 'light' || next === 'dark' ? next : 'system';
  anonymous = isAnonymous;
  paint();
}
