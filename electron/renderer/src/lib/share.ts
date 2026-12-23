/**
 * The parts of `next` that are equal to `previous` are returned as `previous` holds
 * them. A chart whose points did not change is then given the same array again and
 * neither redraws nor animates when a filter elsewhere was touched; a list's row that did
 * not change is not drawn again because another one did.
 */
export function share<T>(previous: unknown, next: T): T {
  if (previous === next || typeof next !== 'object' || next === null) return next;
  if (typeof previous !== 'object' || previous === null || Array.isArray(previous) !== Array.isArray(next))
    return next;
  const before = previous as Record<string, unknown>;
  const after = next as Record<string, unknown>;
  const keys = Object.keys(after);
  let same = Object.keys(before).length === keys.length;
  const shared: Record<string, unknown> | unknown[] = Array.isArray(next) ? [] : {};
  for (const key of keys) {
    const value = share(before[key], after[key]);
    (shared as Record<string, unknown>)[key] = value;
    if (value !== before[key]) same = false;
  }
  return (same ? previous : shared) as T;
}
