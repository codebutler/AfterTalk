// webmcp-bridge.mjs
// Browser WebMCP (`document.modelContext`, with legacy `navigator.modelContext` fallback)
// registration and dispatch bridge for AfterTalk's live WASI MCP tool surface.
//
// Supports WebMCP specification surfaces:
//   1. `document.modelContext.registerTool(tool, { signal })` (current W3C / Chrome 150+ API)
//   2. `navigator.modelContext.registerTool(...)` / `provideContext({ tools })` (legacy fallback)
//
// When the host browser does not expose `modelContext`, WebMCP stays unavailable
// (no custom global shim is installed).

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
 * Registers AfterTalk's live WASI MCP tools with the browser's `document.modelContext`
 * (or legacy `navigator.modelContext` when present) and notifies WASI of live WebMCP
 * availability so AfterTalk's Platinum UI reflects real browser support.
 *
 * When the browser does not expose `modelContext`, no custom global bridge is created
 * and WebMCP remains unavailable.
 *
 * @param {object} options
 * @param {object} options.host - Host adapter implementing `listMCPTools()`, `callMCPTool()`, and `setWebMCPBrowserStatus()`.
 * @param {object} [options.documentObj] - Optional `document` object override (for testing).
 * @param {object} [options.navigatorObj] - Optional `navigator` object override (for testing).
 * @param {(msg: string) => void} [options.onLog] - Optional status logger.
 */
export function installWebMCPBridge({
  host,
  documentObj = typeof document !== 'undefined' ? document : undefined,
  navigatorObj = typeof navigator !== 'undefined' ? navigator : undefined,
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
      fromAgent: true,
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

  const docModelContext = documentObj && typeof documentObj === 'object'
    ? documentObj.modelContext
    : null;
  const navModelContext = navigatorObj && typeof navigatorObj === 'object'
    ? navigatorObj.modelContext
    : null;
  const modelContext = (docModelContext && typeof docModelContext === 'object')
    ? docModelContext
    : (navModelContext && typeof navModelContext === 'object' ? navModelContext : null);
  const contextHost = (docModelContext && typeof docModelContext === 'object')
    ? 'document.modelContext'
    : (modelContext ? 'navigator.modelContext' : '');

  let apiVariant = '';
  const isActive = () => registeredToolNames.length > 0;
  const reportStatus = () => host.setWebMCPBrowserStatus?.({
    available: isActive(),
    registeredCount: registeredToolNames.length,
    apiVariant,
  });

  if (modelContext && typeof modelContext === 'object') {
    if (typeof modelContext.registerTool === 'function') {
      apiVariant = 'registerTool';
      const abortController = typeof AbortController === 'function' ? new AbortController() : null;
      if (abortController) {
        disposers.push(() => abortController.abort());
      }
      const registerOptions = abortController ? { signal: abortController.signal } : undefined;
      for (const spec of webMCPToolSpecs) {
        try {
          const handle = registerOptions
            ? modelContext.registerTool(spec, registerOptions)
            : modelContext.registerTool(spec);
          if (handle && typeof handle.then === 'function') {
            // The browser can refuse later, for example where a page in a frame may not offer tools.
            handle.catch((err) => {
              onLog?.(`Failed to register WebMCP tool '${spec.name}': ${err?.message || err}`);
              const index = registeredToolNames.indexOf(spec.name);
              if (index >= 0) registeredToolNames.splice(index, 1);
              reportStatus();
            });
          }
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
    } else if (typeof modelContext.provideContext === 'function') {
      apiVariant = 'provideContext';
      try {
        const handle = modelContext.provideContext({ tools: webMCPToolSpecs });
        if (handle && typeof handle.then === 'function') {
          handle.catch((err) => {
            onLog?.(`Failed to provide WebMCP context: ${err?.message || err}`);
            registeredToolNames.length = 0;
            reportStatus();
          });
        }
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
      } catch (err) {
        onLog?.(`Failed to provide WebMCP context: ${err?.message || err}`);
      }
    }
  }

  reportStatus();

  if (isActive()) {
    onLog?.(`WebMCP active (${registeredToolNames.length} tools registered via ${contextHost}.${apiVariant})`);
  } else {
    onLog?.('WebMCP unavailable (browser does not expose modelContext)');
  }

  return {
    get isWebMCPActive() { return isActive(); },
    contextHost,
    apiVariant,
    get registeredTools() { return [...registeredToolNames]; },
    status() {
      return {
        isWebMCPActive: isActive(),
        contextHost,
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
}
