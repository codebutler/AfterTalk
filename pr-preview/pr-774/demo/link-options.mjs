// link-options.mjs
// Which settings in the page address count. Anyone can make a link to the demo, so a link may only make
// it do less. Those that name other servers or an identity are for tests on this computer.

import { resolveWispBootConfig } from './vnet/wisp.mjs';

export function isLoopbackHost(hostname) {
  return hostname === 'localhost' || hostname === '127.0.0.1' || hostname === '[::1]';
}

/**
 * The query parameters that the demo may follow.
 *
 * Unless the page itself is served from this computer, these are left out:
 * - `nostrRelays`, which chooses the relays and lowers the proof of work
 * - `p2pSeed`, which gives the page an identity that the author of the link knows
 * - `wisp` and `nowisp`, unless they turn the internet relay off. It carries the traffic of the Macs.
 *
 * @param {{ search: string, hostname: string }} [page]
 * @returns {URLSearchParams}
 */
export function resolveLinkOptions({ search, hostname } = globalThis.location) {
  const params = new URLSearchParams(search);
  if (isLoopbackHost(hostname)) return params;
  const ignored = ['nostrRelays', 'p2pSeed'].filter((name) => params.has(name));
  if (resolveWispBootConfig(params).enabled) {
    ignored.push(...['wisp', 'nowisp', 'wispVersion'].filter((name) => params.has(name)));
  }
  for (const name of ignored) params.delete(name);
  if (ignored.length > 0) console.warn(`[demo] Ignored in the link: ${ignored.join(', ')}.`);
  return params;
}
