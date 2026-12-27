export const DEFAULT_BASE = '/AfterTalk/';

/**
 * Normalize a site base path so it always has both a leading and trailing slash.
 */
export function normalizeBase(value) {
  const raw = (value || DEFAULT_BASE).trim();
  const withLeading = raw.startsWith('/') ? raw : '/' + raw;
  return withLeading.endsWith('/') ? withLeading : withLeading + '/';
}

/**
 * Resolve the configured base path from `SITE_BASE` (or `ASTRO_BASE`),
 * defaulting to `/AfterTalk/`.
 */
export function getSiteBase(env = process.env) {
  return normalizeBase(env.SITE_BASE || env.ASTRO_BASE || DEFAULT_BASE);
}

/**
 * Rewrite root-relative `/AfterTalk/...` URLs to `base` when building under a
 * non-default base path (such as a PR preview at `/AfterTalk/pr-preview/pr-123/`).
 * Idempotent: URLs already prefixed with `base` are left unchanged.
 */
export function rewriteSiteBaseUrl(url, base) {
  if (typeof url !== 'string' || base === DEFAULT_BASE) return url;
  if (url.startsWith(base)) return url;
  if (url.startsWith(DEFAULT_BASE)) {
    return base + url.slice(DEFAULT_BASE.length);
  }
  const bareDefault = DEFAULT_BASE.slice(0, -1);
  if (
    url === bareDefault ||
    url.startsWith(bareDefault + '#') ||
    url.startsWith(bareDefault + '?')
  ) {
    return base + url.slice(bareDefault.length);
  }
  return url;
}
