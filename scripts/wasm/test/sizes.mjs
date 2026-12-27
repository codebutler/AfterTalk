// Print a module's size raw and brotli-compressed (quality 11).
//   node scripts/wasm/test/sizes.mjs a.wasm [b.wasm …]
import { readFileSync } from "node:fs";
import { brotliCompressSync, constants } from "node:zlib";

for (const path of process.argv.slice(2)) {
  const bytes = readFileSync(path);
  const brotli = brotliCompressSync(bytes, { params: { [constants.BROTLI_PARAM_QUALITY]: 11, [constants.BROTLI_PARAM_SIZE_HINT]: bytes.length } });
  const mb = (n) => `${(n / 1e6).toFixed(2)} MB`;
  console.log(`${path}: raw ${mb(bytes.length)} (${bytes.length} B), brotli ${mb(brotli.length)} (${brotli.length} B)`);
}
