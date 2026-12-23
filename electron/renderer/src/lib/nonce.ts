import { setNonce } from 'get-nonce';

/** The nonce this document was served with, which its policy asks of every <style> element. */
export function documentNonce(): string | undefined {
  return document.querySelector<HTMLMetaElement>('meta[property="csp-nonce"]')?.nonce || undefined;
}

// The page's Content-Security-Policy admits a <style> element only with this
// document's nonce (main/policy.cjs). Radix locks scrolling behind a dialog or a menu
// with such an element, made by react-style-singleton, which asks get-nonce for it.
// A component that writes a <style> element of its own (the select's list does) is
// given the nonce where it is used.
export function adoptDocumentNonce() {
  const nonce = documentNonce();
  if (nonce) setNonce(nonce);
}
