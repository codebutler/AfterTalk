import { cpSync, rmSync } from 'node:fs';

// Serve the same dashboard and evidence files in development and on Pages.
const dest = 'public/test-matrix';
rmSync(dest, { recursive: true, force: true });
cpSync('../docs/test-matrix', dest, { recursive: true });
