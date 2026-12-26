import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const siteRoot = path.resolve(__dirname, '..');
const repoRoot = path.resolve(siteRoot, '..');
const distDir = path.join(siteRoot, 'dist');
const testMatrixSrc = path.join(repoRoot, 'docs', 'test-matrix');
const testMatrixDest = path.join(distDir, 'test-matrix');

if (!fs.existsSync(distDir)) {
  console.error('[postbuild] dist/ directory does not exist.');
  process.exit(1);
}

if (!fs.existsSync(testMatrixSrc)) {
  console.error('[postbuild] docs/test-matrix/ directory not found.');
  process.exit(1);
}

// Copy docs/test-matrix/ into dist/test-matrix/ untouched
fs.rmSync(testMatrixDest, { recursive: true, force: true });
fs.cpSync(testMatrixSrc, testMatrixDest, { recursive: true });

// Ensure .nojekyll exists for GitHub Pages
fs.writeFileSync(path.join(distDir, '.nojekyll'), '');

// Validate required build outputs
const requiredFiles = [
  'index.html',
  'llms.txt',
  'llms-full.txt',
  path.join('test-matrix', 'index.html'),
  path.join('getting-started', 'overview', 'index.html'),
];

for (const rel of requiredFiles) {
  const full = path.join(distDir, rel);
  if (!fs.existsSync(full)) {
    console.error(`[postbuild] Missing required output file: dist/${rel}`);
    process.exit(1);
  }
}

const llmsSize = fs.statSync(path.join(distDir, 'llms.txt')).size;
const llmsFullSize = fs.statSync(path.join(distDir, 'llms-full.txt')).size;
console.log(
  `[postbuild] Copied docs/test-matrix -> dist/test-matrix; verified llms.txt (${llmsSize} B) & llms-full.txt (${llmsFullSize} B).`
);
