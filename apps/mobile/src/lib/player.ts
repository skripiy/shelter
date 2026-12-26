// Запам'ятовуємо, яким гравцем є цей клієнт у конкретній кімнаті.
// id гравця публічний, а secret знає лише цей клієнт: сервер приймає дії
// (голос, розкриття картки, старт, боти) тільки з ним.
// На web використовуємо localStorage; на нативі (поки що) — лише в пам'яті.
const mem = new Map<string, string>();

function key(code: string, kind: 'player' | 'secret') {
  return `shelter:${kind}:${code.toUpperCase()}`;
}

function put(k: string, v: string) {
  mem.set(k, v);
  try {
    globalThis.localStorage?.setItem(k, v);
  } catch {
    /* ignore (native / private mode) */
  }
}

function get(k: string): string | null {
  try {
    const v = globalThis.localStorage?.getItem(k);
    if (v) return v;
  } catch {
    /* ignore */
  }
  return mem.get(k) ?? null;
}

export function setPlayer(code: string, id: string, secret: string): void {
  put(key(code, 'player'), id);
  put(key(code, 'secret'), secret);
}

export function getPlayerId(code: string): string | null {
  return get(key(code, 'player'));
}

export function getPlayerSecret(code: string): string | null {
  return get(key(code, 'secret'));
}
