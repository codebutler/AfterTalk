// verified-program.mjs
// Loads the emulators and Ghostscript, which live on a public file host instead of in the repository.
// They run in this site's origin, next to the visitor's keys, so their contents must be the ones named here.

/**
 * The SHA-256 of each Emscripten loader and of the WebAssembly program beside it, by the loader's file name.
 * After uploading another build, change its two sums here (`sha256sum <file>`).
 */
export const PROGRAMS = {
  'snow.mjs': {
    sha256: '140f9d56799d70215788627b5e5dc3c418956ad9b2aa758236082674acbcf07e',
    wasm: 'snow.wasm',
    wasmSHA256: '42a00cf31050e0f89833e1e17494e509da41a7607a36e070ca8c9953e2436bc4',
  },
  'BasiliskII.mjs': {
    sha256: '4fd750e202686a7b7c3bd0055dbe33d21dd6b3ce2639da8da814ef1036d1c66b',
    wasm: 'BasiliskII.wasm',
    wasmSHA256: '569e9e2a445398ecac70b4c849ede6224b14b4c2dee65fc5a0ed90561ebed07c',
  },
  'SheepShaver.mjs': {
    sha256: 'a412c42efd66c2ba45c015d6ee7bd6293bf4c469ff7d3382259e79db04bdb594',
    wasm: 'SheepShaver.wasm',
    wasmSHA256: '98c892bb031126a8a1667182ea76e1a1a5c5370b215c099945f64cedd398ee73',
  },
  'gs.js': {
    sha256: '5e7e3b3dfc7afc5e60de8dd6dab66145c75afb74f7d671f711f390b3bb69c6d0',
    wasm: 'gs.wasm',
    wasmSHA256: 'e8aaf3af75da65fe0af8d49b30fa717e4ff13eedbbdc0cdd5700f54fb8f667e6',
  },
};

async function sha256Hex(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

/** Downloads a file and returns its contents, but only if they have this SHA-256. */
export async function fetchVerified(url, sha256) {
  // The host lets browsers keep files for a year, so an older copy than the one named here may come
  // from the browser's cache. The second try asks the host.
  for (const cache of ['default', 'reload']) {
    const res = await fetch(url, { mode: 'cors', credentials: 'omit', cache });
    if (!res.ok) throw new Error(`HTTP ${res.status} fetching ${url}`);
    const bytes = await res.arrayBuffer();
    if (await sha256Hex(bytes) === sha256) return bytes;
  }
  throw new Error(`${url} is not the expected version, so it was not started.`);
}

/**
 * Loads an Emscripten program of `PROGRAMS`.
 *
 * @param {string} loaderURL - Address of the loader. The WebAssembly program is in the same folder.
 * @returns {Promise<(module: object) => Promise<object>>} Starts the program with these Emscripten options.
 */
export async function loadProgram(loaderURL) {
  const name = new URL(loaderURL).pathname.split('/').pop();
  if (!Object.hasOwn(PROGRAMS, name)) throw new Error(`Unknown program ${name}`);
  const { sha256, wasm, wasmSHA256 } = PROGRAMS[name];
  const [loader, compiled] = await Promise.all([
    fetchVerified(loaderURL, sha256),
    fetchVerified(new URL(wasm, loaderURL).href, wasmSHA256).then((bytes) => WebAssembly.compile(bytes)),
  ]);

  // From the checked bytes, since an import of the address could get something else.
  const blobURL = URL.createObjectURL(new Blob([loader], { type: 'text/javascript' }));
  let factory;
  try {
    factory = (await import(blobURL)).default;
  } finally {
    URL.revokeObjectURL(blobURL);
  }
  if (typeof factory !== 'function') throw new Error(`${name} has no module factory.`);

  return (module) => new Promise((resolve, reject) => {
    // Without this option the loader would download the WebAssembly program again, unchecked.
    module.instantiateWasm = (imports, receiveInstance) => {
      WebAssembly.instantiate(compiled, imports)
        .then((instance) => receiveInstance(instance, compiled))
        .catch(reject);
      return {};
    };
    factory(module).then(resolve, reject);
  });
}
