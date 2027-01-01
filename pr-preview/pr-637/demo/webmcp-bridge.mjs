// webmcp-bridge.mjs
// Browser WebMCP (`navigator.modelContext`) registration and dispatch bridge for
// AfterTalk's live WASI MCP tool surface.
//
// Supports both WebMCP specification surfaces:
//   1. `navigator.modelContext.registerTool({ name, description, inputSchema, annotations, execute })`
//   2. `navigator.modelContext.provideContext({ tools: [...] })`
//
// Also exposes `window.aftertalkMCP` (`listTools()`, `callTool(name, args)`) routed
// through the exact same WASI bridge for debugging, automation, and browsers that
// have not yet shipped native `navigator.modelContext`.

function normalizeToolArgs(rawArgs) {
  if (rawArgs === undefined || rawArgs === null) return {};
  if (typeof rawArgs === 'string') {
    const trimmed = rawArgs.trim();
    if (!trimmed) return {};
    const parsed = JSON.parse(trimmed);
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      return parsed;
    }
    throw new Error('WebMCP tool arguments JSON string must decode to an object.');
  }
  if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
    return rawArgs;
  }
  throw new Error('WebMCP tool arguments must be a JSON object.');
}

function resolveWebMCPClientName(client) {
  if (!client || typeof client !== 'object') return 'WebMCP';
  const candidate =
    client.name ||
    client.clientName ||
    client.clientInfo?.name ||
    client.agentName ||
    '';
  const trimmed = String(candidate).trim();
  return trimmed || 'WebMCP';
}

/**
 * Registers AfterTalk's live WASI MCP tools with the browser's `navigator.modelContext`
 * (when present), notifies WASI of live WebMCP availability so AfterTalk's Platinum
 * MCP Activity window displays real status, and attaches `window.aftertalkMCP`.
 *
 * @param {object} options
 * @param {object} options.host - Host adapter implementing `listMCPTools()`, `callMCPTool()`, and `setWebMCPBrowserStatus()`.
 * @param {object} [options.navigatorObj] - Optional `navigator` object override (for testing).
 * @param {object} [options.targetWindow] - Optional `window` object override (for testing).
 * @param {(msg: string) => void} [options.onLog] - Optional status logger.
 */
export function installWebMCPBridge({
  host,
  navigatorObj = typeof navigator !== 'undefined' ? navigator : undefined,
  targetWindow = typeof window !== 'undefined' ? window : undefined,
  onLog,
}) {
  if (!host || typeof host.listMCPTools !== 'function' || typeof host.callMCPTool !== 'function') {
    throw new Error('installWebMCPBridge requires a host with listMCPTools() and callMCPTool().');
  }

  const tools = host.listMCPTools() || [];
  const disposers = [];
  const registeredToolNames = [];

  async function invokeTool(name, rawArgs = {}, options = {}) {
    let args;
    try {
      args = normalizeToolArgs(rawArgs);
    } catch (err) {
      return {
        content: [{ type: 'text', text: JSON.stringify({ error: String(err?.message || err) }) }],
        isError: true,
      };
    }
    const clientName = options.clientName || 'WebMCP';
    return host.callMCPTool(name, args, {
      clientName,
      timeoutMs: options.timeoutMs,
    });
  }

  const webMCPToolSpecs = tools.map((tool) => {
    const spec = {
      name: tool.name,
      description: tool.description,
      inputSchema: tool.inputSchema || { type: 'object', properties: {} },
      async execute(args, client) {
        return invokeTool(tool.name, args, {
          clientName: resolveWebMCPClientName(client),
        });
      },
    };
    if (tool.annotations && typeof tool.annotations === 'object') {
      spec.annotations = tool.annotations;
    }
    return spec;
  });

  const modelContext = navigatorObj && typeof navigatorObj === 'object'
    ? navigatorObj.modelContext
    : null;

  let isWebMCPActive = false;
  let apiVariant = '';

  if (modelContext && typeof modelContext === 'object') {
    if (typeof modelContext.registerTool === 'function') {
      apiVariant = 'registerTool';
      for (const spec of webMCPToolSpecs) {
        try {
          const handle = modelContext.registerTool(spec);
          registeredToolNames.push(spec.name);
          if (typeof handle === 'function') {
            disposers.push(handle);
          } else if (handle && typeof handle.unregister === 'function') {
            disposers.push(() => handle.unregister());
          } else if (handle && typeof handle.dispose === 'function') {
            disposers.push(() => handle.dispose());
          } else if (typeof modelContext.unregisterTool === 'function') {
            disposers.push(() => modelContext.unregisterTool(spec.name));
          }
        } catch (err) {
          onLog?.(`Failed to register WebMCP tool '${spec.name}': ${err?.message || err}`);
        }
      }
      isWebMCPActive = registeredToolNames.length > 0;
    } else if (typeof modelContext.provideContext === 'function') {
      apiVariant = 'provideContext';
      try {
        const handle = modelContext.provideContext({ tools: webMCPToolSpecs });
        for (const spec of webMCPToolSpecs) {
          registeredToolNames.push(spec.name);
        }
        if (typeof handle === 'function') {
          disposers.push(handle);
        } else if (handle && typeof handle.dispose === 'function') {
          disposers.push(() => handle.dispose());
        } else if (typeof modelContext.clearContext === 'function') {
          disposers.push(() => modelContext.clearContext());
        }
        isWebMCPActive = registeredToolNames.length > 0;
      } catch (err) {
        onLog?.(`Failed to provide WebMCP context: ${err?.message || err}`);
      }
    }
  }

  host.setWebMCPBrowserStatus?.({
    available: isWebMCPActive,
    registeredCount: isWebMCPActive ? registeredToolNames.length : tools.length,
    apiVariant,
  });

  if (isWebMCPActive) {
    onLog?.(`WebMCP active (${registeredToolNames.length} tools registered via navigator.modelContext.${apiVariant})`);
  } else {
    onLog?.(`WebMCP ready (${tools.length} tools available via window.aftertalkMCP; awaiting navigator.modelContext)`);
  }

  const publicBridge = {
    isWebMCPActive,
    apiVariant,
    registeredTools: [...registeredToolNames],
    listTools() {
      return host.listMCPTools() || [];
    },
    callTool(name, args = {}, options = {}) {
      return invokeTool(name, args, {
        clientName: options?.clientName || 'aftertalkMCP',
        timeoutMs: options?.timeoutMs,
      });
    },
    status() {
      return {
        isWebMCPActive,
        apiVariant,
        totalTools: tools.length,
        registeredCount: registeredToolNames.length,
      };
    },
    dispose() {
      while (disposers.length > 0) {
        const fn = disposers.pop();
        try { fn?.(); } catch {}
      }
    },
  };

  if (targetWindow && typeof targetWindow === 'object') {
    targetWindow.aftertalkMCP = publicBridge;
  }

  return publicBridge;
}
