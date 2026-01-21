# libsmb2 WebAssembly Build

This directory contains libsmb2 compiled to WebAssembly (WASM) for use in JavaScript/TypeScript environments.

## Contents

- `libsmb2.wasm` - The compiled WASM module
- `libsmb2.js` - Emscripten-generated JavaScript glue code
- `smb2_bindings.c` - C source for the JavaScript bindings
- `libsmb2.test.ts` - Bun test suite

## Building from Source

### Prerequisites

1. Install Emscripten SDK:
```bash
git clone https://github.com/emscripten-core/emsdk.git
cd emsdk
./emsdk install latest
./emsdk activate latest
source emsdk_env.sh
```

2. Clone libsmb2:
```bash
git clone https://github.com/sahlberg/libsmb2.git
```

### Build Steps

1. Apply the required fix to `lib/aes.h` (add `#include <stdint.h>` before `#include "compat.h"`)

2. Configure and build:
```bash
cd libsmb2
mkdir build-wasm
cd build-wasm

# Configure
emcmake cmake .. \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_EXAMPLES=OFF \
    -DENABLE_LIBKRB5=OFF \
    -DENABLE_GSSAPI=OFF

# Build static library
emmake make -j$(nproc)
```

3. Build the WASM module with JavaScript bindings:
```bash
emcc smb2_bindings.c \
    -o libsmb2.js \
    -I../include \
    -Llib -lsmb2 \
    -sEXPORTED_RUNTIME_METHODS=ccall,cwrap,UTF8ToString,stringToUTF8 \
    -sEXPORTED_FUNCTIONS=_malloc,_free \
    -sALLOW_MEMORY_GROWTH=1 \
    -sMODULARIZE=1 \
    -sEXPORT_NAME=createLibSMB2 \
    -sENVIRONMENT=node \
    -O2
```

## Usage

### JavaScript/TypeScript (Node.js or Bun)

```typescript
// Load the module
const createLibSMB2 = (await import("./libsmb2.js")).default;
const Module = await createLibSMB2();

// Get version
const version = Module.ccall("smb2_js_version", "string", [], []);
console.log("Version:", version); // "libsmb2 WASM 6.1.0"

// Create SMB2 context
const ctx = Module._smb2_js_init();
if (ctx !== 0) {
    // Set credentials
    const userPtr = Module._malloc(32);
    Module.stringToUTF8("username", userPtr, 32);
    Module._smb2_js_set_user(ctx, userPtr);
    Module._free(userPtr);

    // ... use context ...

    // Cleanup
    Module._smb2_js_destroy(ctx);
}
```

### Swift via WasmKit

The WASM module can be loaded and parsed by WasmKit:

```swift
import WasmKit

let wasmData = try Data(contentsOf: URL(fileURLWithPath: "libsmb2.wasm"))
let module = try parseWasm(bytes: Array(wasmData))

// List exported functions
for export in module.exports {
    if case .function = export.descriptor {
        print("  - \(export.name)")
    }
}
```

Note: Full instantiation requires implementing 11 WASI/Emscripten imports.

## Running Tests

```bash
bun test libsmb2.test.ts
```

## Exported Functions

- `smb2_js_init()` - Create SMB2 context
- `smb2_js_destroy(ctx)` - Destroy context
- `smb2_js_set_user(ctx, user)` - Set username
- `smb2_js_set_password(ctx, password)` - Set password
- `smb2_js_set_domain(ctx, domain)` - Set domain
- `smb2_js_set_workstation(ctx, workstation)` - Set workstation
- `smb2_js_set_security_mode(ctx, mode)` - Set security mode
- `smb2_js_set_seal(ctx, val)` - Enable/disable encryption
- `smb2_js_set_sign(ctx, val)` - Enable/disable signing
- `smb2_js_set_timeout(ctx, seconds)` - Set timeout
- `smb2_js_get_error(ctx)` - Get error string
- `smb2_js_get_fd(ctx)` - Get file descriptor
- `smb2_js_which_events(ctx)` - Get poll events
- `smb2_js_version()` - Get version string
- `smb2_js_const_signing_enabled()` - Get signing enabled constant
- `smb2_js_const_signing_required()` - Get signing required constant

## Limitations

This WASM build provides **client-side** SMB2/3 functionality. For server-side
functionality, additional bindings would need to be created for:
- `smb2_bind_and_listen()`
- `smb2_serve_port()`
- `smb2_server_request_handlers`

However, WASM has no native socket support, so server functionality would require
the host environment to handle all I/O operations.

## License

libsmb2 is licensed under LGPL-2.1. See the libsmb2 repository for full license.
