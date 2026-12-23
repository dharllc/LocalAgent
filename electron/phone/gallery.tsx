import { createRoot } from 'react-dom/client';
import { adoptDocumentNonce } from '@/lib/nonce';
import { bridge } from '@/lib/bridge';
import { setAppearance, type Appearance } from '@/lib/theme';
import { Phone } from './phone';
import { AccessError, type Chat, type Library } from './state';

adoptDocumentNonce();
const fixture = await bridge().request<{ appearance: Appearance; library: Library; chat: Chat; pair: boolean }>(
  'snapshot'
);
setAppearance(fixture.appearance);
createRoot(document.getElementById('root')!).render(
  <Phone
    client={{
      pair: async () => {},
      list: async () => {
        if (fixture.pair) throw new AccessError();
        return fixture.library;
      },
      act: async () => ({ id: fixture.chat.id }),
      read: async () => fixture.chat,
    }}
  />
);
