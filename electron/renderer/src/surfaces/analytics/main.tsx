import '@/styles/globals.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { bridge } from '@/lib/bridge';
import { adoptDocumentNonce } from '@/lib/nonce';
import { setAppearance } from '@/lib/theme';
import { App } from './app';
import { createAnalyticsStore } from './store';

adoptDocumentNonce();
setAppearance('system');
createRoot(document.getElementById('root') as HTMLElement).render(
  <StrictMode>
    <App store={createAnalyticsStore(bridge())} />
  </StrictMode>
);
