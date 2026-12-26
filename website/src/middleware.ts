import { defineMiddleware } from 'astro:middleware';

// Vite serves public files by name. Pages resolves the directory index itself.
export const onRequest = defineMiddleware(({ url, redirect }, next) => {
  if (import.meta.env.DEV && url.pathname === '/AfterTalk/test-matrix/') {
    return redirect('./index.html', 302);
  }
  return next();
});
