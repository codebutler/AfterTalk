// webmcp-bridge.test.mjs
// Unit tests for the AfterTalk browser WebMCP (`document.modelContext` / legacy `navigator.modelContext`) bridge.
//
// Run with:
//   node --test scripts/wasm/demo/webmcp-bridge.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { installWebMCPBridge } from './webmcp-bridge.mjs';

const SAMPLE_TOOLS = [
  {
    name: 'talk_discover',
    description: 'Discover Classic Macs on the virtual AppleTalk LAN',
    inputSchema: {
      type: 'object',
      properties: {
        nbp_type: { type: 'string' },
      },
    },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  },
  {
    name: 'afp_ls',
    description: 'List files on a Classic Mac AFP volume',
    inputSchema: {
      type: 'object',
      properties: {
        session_id: { type: 'string' },
        path: { type: 'string' },
      },
    },
  },
  {
    name: 'ana_screenshot',
    description: 'Capture a live PNG screenshot over Apple Network Assistant',
    inputSchema: { type: 'object', properties: { target: { type: 'string' } } },
  },
];

function makeMockHost(responder) {
  const calls = [];
  let browserStatus = null;
  return {
    calls,
    get browserStatus() {
      return browserStatus;
    },
    listMCPTools() {
      return SAMPLE_TOOLS;
    },
    setWebMCPBrowserStatus(status) {
      browserStatus = status;
    },
    async callMCPTool(name, args, opts) {
      calls.push({ name, args, opts });
      if (responder) return responder(name, args, opts);
      return {
        content: [{ type: 'text', text: JSON.stringify({ tool: name, args }) }],
        isError: false,
      };
    },
  };
}

test('registers all tools via document.modelContext.registerTool with AbortSignal and forwards execute()', async () => {
  const host = makeMockHost(async (name, args) => {
    if (name === 'ana_screenshot') {
      return {
        content: [
          { type: 'text', text: JSON.stringify({ width: 640, height: 480 }) },
          { type: 'image', data: 'iVBORw0KGgo=', mimeType: 'image/png' },
        ],
        isError: false,
      };
    }
    return {
      content: [{ type: 'text', text: JSON.stringify({ ok: true, name, args }) }],
      isError: false,
    };
  });

  const registered = new Map();
  const unregistered = [];
  const documentObj = {
    modelContext: {
      registerTool(tool, options) {
        registered.set(tool.name, tool);
        assert.ok(options && options.signal instanceof AbortSignal);
        options.signal.addEventListener('abort', () => {
          unregistered.push(tool.name);
        }, { once: true });
      },
    },
  };
  const bridge = installWebMCPBridge({ host, documentObj, navigatorObj: {} });

  assert.equal(bridge.isWebMCPActive, true);
  assert.equal(bridge.contextHost, 'document.modelContext');
  assert.equal(bridge.apiVariant, 'registerTool');
  assert.deepEqual(bridge.registeredTools, ['talk_discover', 'afp_ls', 'ana_screenshot']);
  assert.deepEqual(host.browserStatus, {
    available: true,
    registeredCount: 3,
    apiVariant: 'registerTool',
  });
  assert.equal('callTool' in bridge, false);

  // Execute via captured registerTool callback with client metadata
  const discoverRes = await registered.get('talk_discover').execute(
    { nbp_type: 'AFPServer' },
    { name: 'Chrome WebMCP Agent' },
  );
  assert.equal(discoverRes.isError, false);
  assert.deepEqual(JSON.parse(discoverRes.content[0].text), {
    ok: true,
    name: 'talk_discover',
    args: { nbp_type: 'AFPServer' },
  });
  assert.equal(host.calls[0].opts.clientName, 'Chrome WebMCP Agent');
  assert.equal(host.calls[0].opts.fromAgent, true);

  // Invalid non-object arguments return structured MCP error instead of throwing
  const badRes = await registered.get('talk_discover').execute('[1,2,3]');
  assert.equal(badRes.isError, true);
  assert.match(badRes.content[0].text, /object/i);

  // Execute image-returning tool (ANA screenshot)
  const shotRes = await registered.get('ana_screenshot').execute({ target: 'Mac OS 8.1' });
  assert.equal(shotRes.content.length, 2);
  assert.equal(shotRes.content[1].type, 'image');
  assert.equal(shotRes.content[1].mimeType, 'image/png');
  assert.equal(shotRes.content[1].data, 'iVBORw0KGgo=');

  // Clean disposal aborts the shared signal and unregisters every tool
  bridge.dispose();
  assert.deepEqual(unregistered.sort(), ['afp_ls', 'ana_screenshot', 'talk_discover']);
});

test('becomes unavailable when the browser refuses the tools afterwards', async () => {
  const host = makeMockHost();
  const documentObj = {
    modelContext: { registerTool: () => Promise.reject(new Error('NotAllowedError')) },
  };
  const bridge = installWebMCPBridge({ host, documentObj, navigatorObj: {} });
  await new Promise((resolve) => { setTimeout(resolve, 0); });
  assert.equal(bridge.isWebMCPActive, false);
  assert.deepEqual(bridge.registeredTools, []);
  assert.equal(host.browserStatus.available, false);
  assert.equal(host.browserStatus.registeredCount, 0);
});

test('prefers document.modelContext over legacy navigator.modelContext when both exist', () => {
  const host = makeMockHost();
  const docRegistered = [];
  const navRegistered = [];
  const documentObj = {
    modelContext: {
      registerTool(tool) {
        docRegistered.push(tool.name);
      },
    },
  };
  const navigatorObj = {
    modelContext: {
      registerTool(tool) {
        navRegistered.push(tool.name);
      },
    },
  };

  const bridge = installWebMCPBridge({ host, documentObj, navigatorObj });
  assert.equal(bridge.isWebMCPActive, true);
  assert.equal(bridge.contextHost, 'document.modelContext');
  assert.deepEqual(docRegistered, ['talk_discover', 'afp_ls', 'ana_screenshot']);
  assert.deepEqual(navRegistered, []);
});

test('falls back to legacy navigator.modelContext.registerTool when document.modelContext is absent', async () => {
  const host = makeMockHost();
  const registered = new Map();
  const unregistered = [];
  const navigatorObj = {
    modelContext: {
      registerTool(tool) {
        registered.set(tool.name, tool);
        return { unregister: () => unregistered.push(tool.name) };
      },
    },
  };

  const bridge = installWebMCPBridge({ host, documentObj: {}, navigatorObj });

  assert.equal(bridge.isWebMCPActive, true);
  assert.equal(bridge.contextHost, 'navigator.modelContext');
  assert.equal(bridge.apiVariant, 'registerTool');
  assert.deepEqual(bridge.registeredTools, ['talk_discover', 'afp_ls', 'ana_screenshot']);

  bridge.dispose();
  assert.deepEqual(unregistered.sort(), ['afp_ls', 'ana_screenshot', 'talk_discover']);
});

test('supports navigator.modelContext.provideContext({ tools }) fallback surface', async () => {
  const host = makeMockHost();
  let provided = null;
  let cleared = false;
  const navigatorObj = {
    modelContext: {
      provideContext(ctx) {
        provided = ctx;
      },
      clearContext() {
        cleared = true;
      },
    },
  };

  const bridge = installWebMCPBridge({ host, documentObj: {}, navigatorObj });

  assert.equal(bridge.isWebMCPActive, true);
  assert.equal(bridge.contextHost, 'navigator.modelContext');
  assert.equal(bridge.apiVariant, 'provideContext');
  assert.equal(provided.tools.length, 3);
  assert.deepEqual(host.browserStatus, {
    available: true,
    registeredCount: 3,
    apiVariant: 'provideContext',
  });

  // Execute tool with JSON string arguments
  const res = await provided.tools[1].execute('{"session_id":"afp-1","path":"/"}');
  assert.equal(res.isError, false);
  assert.deepEqual(host.calls[0].args, { session_id: 'afp-1', path: '/' });
  assert.equal(host.calls[0].opts.clientName, 'WebMCP');

  bridge.dispose();
  assert.equal(cleared, true);
});

test('stays unavailable and installs no custom global when modelContext is absent', () => {
  const host = makeMockHost();
  const bridge = installWebMCPBridge({ host, documentObj: {}, navigatorObj: {} });

  assert.equal(bridge.isWebMCPActive, false);
  assert.equal(bridge.contextHost, '');
  assert.equal(bridge.apiVariant, '');
  assert.deepEqual(bridge.registeredTools, []);
  assert.deepEqual(host.browserStatus, {
    available: false,
    registeredCount: 0,
    apiVariant: '',
  });
  assert.equal('callTool' in bridge, false);
  assert.equal('aftertalkMCP' in globalThis, false);
});
