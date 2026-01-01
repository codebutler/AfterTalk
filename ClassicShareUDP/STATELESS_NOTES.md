# Stateless UDP Wrapping (Notes)

These notes capture a possible future direction for a *fully stateless* AppleTalk-over-UDP transport. This is not implemented today; the current tunnel uses a small amount of UDP-side state for node assignment and routing.

## Motivation
- Avoid any UDP-level session, authentication, or peer tracking.
- Let AppleTalk manage all higher-level state.
- Simpler tunnel logic for debugging and interoperability.

## What "Stateless" Would Mean
- **No ENQ/auth handshake**: The tunnel does not assign node IDs.
- **No peer map**: All UDP traffic is forwarded without remembering endpoints.
- **No keepalive**: No periodic tunnel maintenance traffic.
- **Fixed destination**: Each peer sends to a configured UDP bus address/port.
- **Broadcast fan-out**: Each peer re-broadcasts inbound UDP to the bus (or a configured broadcast/multicast group).

## Consequences
- **Manual node configuration**: Client must choose a node ID (no AARP on UDP).
- **Potential node conflicts**: Without a server-managed allocator, collisions are possible.
- **More UDP broadcast**: Without node-map, every DDP packet can become UDP broadcast.
- **No implicit peer discovery**: The tunnel won’t learn where to send replies unless the bus is broadcast/multicast.

## Possible Implementation Sketch
- Peer:
  - Use a fixed AppleTalk node in the local config.
  - Wrap and send every DDP packet to a configured UDP bus endpoint.
  - Accept any UDP datagram and inject into LAP/MPP.
  - Always re-broadcast AppleTalk frames to the configured UDP group.
- Optional:
  - Use IP multicast (e.g., 239.x.x.x) as the UDP "bus."
  - Allow manual override of the node ID and DDP network.

## Open Questions
- How to expose node selection in the control panel without AARP?
- Should the "stateless" mode disable LocalTalk/EtherTalk bridging to avoid loops?
- Is IP multicast viable on target OS versions and VM networking?
