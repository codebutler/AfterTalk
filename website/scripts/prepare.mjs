import { cpSync, rmSync } from 'node:fs';

// Serve the same dashboard and evidence files in development and on Pages.
const dest = 'public/test-matrix';
rmSync(dest, { recursive: true, force: true });
cpSync('../docs/test-matrix', dest, { recursive: true });

// Keep the native Retina composites and Wayland captures byte-for-byte intact.
for (const theme of ['light', 'dark']) {
  for (const name of ['action', 'linux']) {
    const suffix = theme === 'dark' ? '-dark' : '';
    cpSync(
      `../docs/screenshots/aftertalk-${name}${suffix}.png`,
      `public/gui/${theme}/aftertalk-${name}.png`,
    );
  }
}
