import { createRoot } from 'react-dom/client';
import { adoptDocumentNonce } from '@/lib/nonce';
import { setAppearance } from '@/lib/theme';
import { AccessError, Conflict, type Client } from './state';
import { Phone } from './phone';

// Only the credential lives across launches, scoped to this exact HTTPS origin.
// The browser never caches a response or persists conversation data.
const key = 'localagent-pair';
async function request<T>(body: object): Promise<T> {
  const token = localStorage.getItem(key);
  const response = await fetch('/api', {
    method: 'POST',
    cache: 'no-store',
    credentials: 'omit',
    redirect: 'error',
    headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: 'Bearer ' + token } : {}) },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(15000),
  });
  if (response.status === 401 || response.status === 403) throw new AccessError();
  if (response.status === 409 || response.status === 413) throw new Conflict();
  if (!response.ok) throw new Error();
  return response.json();
}
const client: Client = {
  async pair(code) {
    const { token } = await request<{ token: string }>({ action: 'pair', code });
    localStorage.setItem(key, token);
  },
  list: () => request({ action: 'list' }),
  read: (id, previous) =>
    request({ action: 'read', id, epoch: previous?.epoch, revision: previous?.revision, saved: previous?.saved }),
  act: request,
};

// iOS can pan the layout viewport when the keyboard opens. Keep the composer
// and its Send button together in the visible area, without restricting zoom.
const viewport = window.visualViewport;
if (viewport) {
  const fit = () => {
    if (viewport.scale !== 1) return;
    document.documentElement.style.setProperty('--phone-height', viewport.height + 'px');
    document.documentElement.style.setProperty('--phone-offset', viewport.offsetTop + 'px');
  };
  viewport.addEventListener('resize', fit);
  viewport.addEventListener('scroll', fit);
  fit();
}

adoptDocumentNonce();
setAppearance('system');
createRoot(document.getElementById('root')!).render(<Phone client={client} />);
