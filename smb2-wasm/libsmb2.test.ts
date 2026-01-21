/**
 * Bun test for libsmb2 WASM module
 *
 * Run with: bun test libsmb2.test.ts
 */

import { describe, test, expect, beforeAll, afterAll } from "bun:test";
import { readFileSync } from "fs";
import { join } from "path";

// We need to load the Emscripten-generated module
// The module exports a factory function

interface LibSMB2Module {
  _smb2_js_init: () => number;
  _smb2_js_destroy: (ctx: number) => void;
  _smb2_js_set_user: (ctx: number, user: number) => void;
  _smb2_js_set_password: (ctx: number, password: number) => void;
  _smb2_js_set_domain: (ctx: number, domain: number) => void;
  _smb2_js_set_workstation: (ctx: number, workstation: number) => void;
  _smb2_js_set_security_mode: (ctx: number, mode: number) => void;
  _smb2_js_set_seal: (ctx: number, val: number) => void;
  _smb2_js_set_sign: (ctx: number, val: number) => void;
  _smb2_js_set_timeout: (ctx: number, seconds: number) => void;
  _smb2_js_get_error: (ctx: number) => number;
  _smb2_js_get_fd: (ctx: number) => number;
  _smb2_js_which_events: (ctx: number) => number;
  _smb2_js_version: () => number;
  _smb2_js_const_signing_enabled: () => number;
  _smb2_js_const_signing_required: () => number;
  _malloc: (size: number) => number;
  _free: (ptr: number) => void;
  ccall: (name: string, returnType: string | null, argTypes: string[], args: any[]) => any;
  cwrap: (name: string, returnType: string | null, argTypes: string[]) => (...args: any[]) => any;
  UTF8ToString: (ptr: number) => string;
  stringToUTF8: (str: string, ptr: number, maxLength: number) => void;
}

let Module: LibSMB2Module;

// Load the Emscripten module
async function loadModule(): Promise<LibSMB2Module> {
  // Import the factory function
  const createLibSMB2 = (await import("./libsmb2.js")).default;

  // Create the module instance
  return await createLibSMB2();
}

describe("libsmb2 WASM", () => {
  beforeAll(async () => {
    Module = await loadModule();
  });

  test("module loads successfully", () => {
    expect(Module).toBeDefined();
    expect(typeof Module._smb2_js_init).toBe("function");
    expect(typeof Module._smb2_js_destroy).toBe("function");
    expect(typeof Module._smb2_js_version).toBe("function");
  });

  test("version returns correct string", () => {
    const versionPtr = Module._smb2_js_version();
    const version = Module.UTF8ToString(versionPtr);
    expect(version).toBe("libsmb2 WASM 6.1.0");
  });

  test("SMB2 constants are defined", () => {
    const signingEnabled = Module._smb2_js_const_signing_enabled();
    const signingRequired = Module._smb2_js_const_signing_required();

    expect(signingEnabled).toBeGreaterThan(0);
    expect(signingRequired).toBeGreaterThan(0);
    expect(signingRequired).toBeGreaterThan(signingEnabled);
  });

  test("can create and destroy context", () => {
    const ctx = Module._smb2_js_init();
    expect(ctx).not.toBe(0); // Non-null pointer

    // Context should be valid
    const fd = Module._smb2_js_get_fd(ctx);
    expect(fd).toBe(-1); // No connection yet

    // Destroy should not crash
    Module._smb2_js_destroy(ctx);
  });

  test("can set user credentials", () => {
    const ctx = Module._smb2_js_init();
    expect(ctx).not.toBe(0);

    // Allocate memory for strings
    const user = "testuser";
    const userPtr = Module._malloc(user.length + 1);
    Module.stringToUTF8(user, userPtr, user.length + 1);

    const password = "testpassword";
    const passwordPtr = Module._malloc(password.length + 1);
    Module.stringToUTF8(password, passwordPtr, password.length + 1);

    const domain = "WORKGROUP";
    const domainPtr = Module._malloc(domain.length + 1);
    Module.stringToUTF8(domain, domainPtr, domain.length + 1);

    // Set credentials (should not crash)
    Module._smb2_js_set_user(ctx, userPtr);
    Module._smb2_js_set_password(ctx, passwordPtr);
    Module._smb2_js_set_domain(ctx, domainPtr);

    // Free allocated memory
    Module._free(userPtr);
    Module._free(passwordPtr);
    Module._free(domainPtr);

    // Cleanup
    Module._smb2_js_destroy(ctx);
  });

  test("can configure security settings", () => {
    const ctx = Module._smb2_js_init();
    expect(ctx).not.toBe(0);

    // Set various security options (should not crash)
    Module._smb2_js_set_security_mode(ctx, 1);
    Module._smb2_js_set_seal(ctx, 1);
    Module._smb2_js_set_sign(ctx, 1);
    Module._smb2_js_set_timeout(ctx, 30);

    Module._smb2_js_destroy(ctx);
  });

  test("ccall wrapper works", () => {
    // Using ccall for convenience
    const version = Module.ccall("smb2_js_version", "string", [], []);
    expect(version).toBe("libsmb2 WASM 6.1.0");
  });

  test("cwrap wrapper works", () => {
    // Create wrapped function
    const getVersion = Module.cwrap("smb2_js_version", "string", []);
    const version = getVersion();
    expect(version).toBe("libsmb2 WASM 6.1.0");

    const init = Module.cwrap("smb2_js_init", "number", []);
    const destroy = Module.cwrap("smb2_js_destroy", null, ["number"]);

    const ctx = init();
    expect(ctx).not.toBe(0);
    destroy(ctx);
  });
});

// High-level wrapper class for easier use
class SMB2Context {
  private module: LibSMB2Module;
  private ctx: number;

  constructor(module: LibSMB2Module) {
    this.module = module;
    this.ctx = module._smb2_js_init();
    if (this.ctx === 0) {
      throw new Error("Failed to create SMB2 context");
    }
  }

  setUser(user: string): void {
    const ptr = this.module._malloc(user.length + 1);
    this.module.stringToUTF8(user, ptr, user.length + 1);
    this.module._smb2_js_set_user(this.ctx, ptr);
    this.module._free(ptr);
  }

  setPassword(password: string): void {
    const ptr = this.module._malloc(password.length + 1);
    this.module.stringToUTF8(password, ptr, password.length + 1);
    this.module._smb2_js_set_password(this.ctx, ptr);
    this.module._free(ptr);
  }

  setDomain(domain: string): void {
    const ptr = this.module._malloc(domain.length + 1);
    this.module.stringToUTF8(domain, ptr, domain.length + 1);
    this.module._smb2_js_set_domain(this.ctx, ptr);
    this.module._free(ptr);
  }

  setTimeout(seconds: number): void {
    this.module._smb2_js_set_timeout(this.ctx, seconds);
  }

  setSign(enable: boolean): void {
    this.module._smb2_js_set_sign(this.ctx, enable ? 1 : 0);
  }

  setSeal(enable: boolean): void {
    this.module._smb2_js_set_seal(this.ctx, enable ? 1 : 0);
  }

  getError(): string {
    const ptr = this.module._smb2_js_get_error(this.ctx);
    return this.module.UTF8ToString(ptr);
  }

  getFd(): number {
    return this.module._smb2_js_get_fd(this.ctx);
  }

  destroy(): void {
    if (this.ctx !== 0) {
      this.module._smb2_js_destroy(this.ctx);
      this.ctx = 0;
    }
  }

  static version(module: LibSMB2Module): string {
    const ptr = module._smb2_js_version();
    return module.UTF8ToString(ptr);
  }
}

describe("SMB2Context wrapper class", () => {
  test("wrapper class works correctly", () => {
    const ctx = new SMB2Context(Module);

    ctx.setUser("admin");
    ctx.setPassword("secret");
    ctx.setDomain("CORP");
    ctx.setTimeout(60);
    ctx.setSign(true);
    ctx.setSeal(true);

    expect(ctx.getFd()).toBe(-1);
    expect(ctx.getError()).toBeDefined();

    ctx.destroy();
  });

  test("static version method works", () => {
    const version = SMB2Context.version(Module);
    expect(version).toBe("libsmb2 WASM 6.1.0");
  });
});
