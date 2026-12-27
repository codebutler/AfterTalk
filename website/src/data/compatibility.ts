export type VintageColumnKey =
  | 'files'
  | 'print'
  | 'remote'
  | 'scripting'
  | 'webProxy'
  | 'macip'
  | 'dialIn'
  | 'time'
  | 'netboot';

export interface VintageColumn {
  key: VintageColumnKey;
  label: string;
  title: string;
}

export interface VintageRow {
  name: string;
  arch: string;
  support: Partial<Record<VintageColumnKey, string>>;
}

export interface HostRow {
  name: string;
  subtitle: string;
  desktop: { supported: boolean; label?: string; detail?: string };
  cli: { supported: boolean; label?: string; detail?: string };
  mounts: string | null;
  autoUpdate: { supported: boolean; label?: string; detail?: string };
  note: string;
}

export const vintageColumns: VintageColumn[] = [
  { key: 'files', label: 'Files', title: 'AFP file sharing' },
  { key: 'print', label: 'Print', title: 'Virtual AppleTalk & LPR printing' },
  { key: 'remote', label: 'Remote', title: 'Timbuktu Pro, Apple Network Assistant & ARD 1.x' },
  { key: 'scripting', label: 'Scripting', title: 'Program Linking & AppleScript' },
  { key: 'webProxy', label: 'Web Proxy', title: 'Retro Web Proxy & TLS Bridge' },
  { key: 'macip', label: 'MacIP', title: 'TCP/IP over AppleTalk (MacIP)' },
  { key: 'dialIn', label: 'Dial-In', title: 'ARAP & PPP Dial-In' },
  { key: 'time', label: 'Time', title: 'TimeLord & SNTP clock sync' },
  { key: 'netboot', label: 'NetBoot', title: 'NetBoot 1.0 (8.6) & 2.0 BSDP (9.x)' },
];

export const vintageRows: VintageRow[] = [
  {
    name: 'System 6.0.8',
    arch: '68k',
    support: {
      files: 'AFP 1.1',
      print: 'ImageWriter & LaserWriter',
      macip: 'MacTCP',
      time: 'TimeLord',
    },
  },
  {
    name: 'Apple IIgs',
    arch: 'GS/OS 6.0.1 · 65C816',
    support: {
      files: 'AFP 1.1 / 2.0 + ProDOS Info',
      print: 'ImageWriter & LaserWriter',
      time: 'TimeLord',
    },
  },
  {
    name: 'System 7.5–7.6.1',
    arch: '68k / PPC',
    support: {
      files: 'AFP 2.1',
      print: 'ImageWriter, LaserWriter, DeskWriter, StyleWriter',
      remote: 'Timbuktu Pro 3–5',
      scripting: 'Program Linking & AppleScript',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'MacTCP / Open Transport',
      dialIn: 'ARAP & PPP',
      time: 'TimeLord',
    },
  },
  {
    name: 'Mac OS 8.0–8.6',
    arch: '68k / PPC',
    support: {
      files: 'AFP 2.1 / 2.2 (AppleTalk & TCP/IP)',
      print: 'All virtual printers & LPR',
      remote: 'ANA 3.6–4.0 & Timbuktu Pro',
      scripting: 'Program Linking & AppleScript',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'Open Transport',
      dialIn: 'ARAP & PPP',
      time: 'TimeLord & SNTP (8.5+)',
      netboot: 'NetBoot 1.0 (Mac OS 8.6)',
    },
  },
  {
    name: 'Mac OS 9.0–9.2.2',
    arch: 'PPC',
    support: {
      files: 'AFP 2.2 (DHCAST128, AppleTalk, TCP/IP & SLP)',
      print: 'All virtual printers & LPR',
      remote: 'ANA 4.0, ARD 1.x & Timbuktu Pro',
      scripting: 'Program Linking (ADSP & eppc:// TCP 3031)',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'Open Transport',
      dialIn: 'ARAP & PPP',
      time: 'TimeLord & SNTP',
      netboot: 'NetBoot 2.0 (BSDP)',
    },
  },
  {
    name: 'Mac OS X 10.0–10.6',
    arch: 'PPC / Intel',
    support: {
      files: 'AFP 3.0–3.2 over TCP/IP (DHX2, UTF-8, >2 GB, Bonjour)',
      print: 'LPR printing',
      remote: 'Apple Remote Desktop 1.x',
    },
  },
];

export const hostRows: HostRow[] = [
  {
    name: 'macOS 26+',
    subtitle: 'Apple Silicon & Intel',
    desktop: { supported: true, detail: 'Universal signed & notarized .dmg app' },
    cli: { supported: true, detail: 'Bundled aft CLI' },
    mounts: 'Finder (FSKit)',
    autoUpdate: { supported: true, label: 'Sparkle 2', detail: 'In-app Sparkle 2 updates' },
    note: 'Universal signed .dmg & EtherTalk Helper',
  },
  {
    name: 'macOS 15+ (source)',
    subtitle: 'Swift 6.2+',
    desktop: { supported: true, detail: 'SwiftPM desktop app build' },
    cli: { supported: true, detail: 'Built from source with swift build' },
    mounts: null,
    autoUpdate: { supported: false },
    note: 'Build from source, no Finder FSKit',
  },
  {
    name: 'Linux (x86_64 & arm64)',
    subtitle: 'glibc 2.36+',
    desktop: { supported: true, detail: 'Native Wayland & X11' },
    cli: { supported: true, detail: 'aft CLI included in packages' },
    mounts: 'FUSE 3',
    autoUpdate: { supported: true, label: 'APT / Pacman', detail: 'Channel-aware updates via self-hosted APT, Pacman, or AppImage zsync' },
    note: 'Wayland & X11, .deb / Arch / AppImage',
  },
  {
    name: 'Raspberry Pi (64-bit)',
    subtitle: 'Pi 3, 4, 5, Zero 2 W',
    desktop: { supported: true, label: 'Pi 4 / 5', detail: 'Desktop app with automatic OpenGL ES 3.0 fallback on Pi 4 / 5' },
    cli: { supported: true, detail: 'Zero-GUI aftertalk-cli .deb' },
    mounts: 'FUSE 3',
    autoUpdate: { supported: true, label: 'APT', detail: 'Updates via APT / .deb' },
    note: 'Headless CLI .deb, GLES 3.0 on Pi 4/5',
  },
  {
    name: 'WebAssembly',
    subtitle: 'WASI reactor',
    desktop: { supported: false, label: 'Browser module', detail: 'Embeddable browser module' },
    cli: { supported: true, label: 'Node 22+', detail: 'Runs in Node.js 22+' },
    mounts: 'Host API',
    autoUpdate: { supported: false },
    note: 'Pure-Swift AfterTalkEmbed.wasm',
  },
];

export function renderVintageMarkdownTable(): string {
  const header = ['System', 'Arch', ...vintageColumns.map((c) => c.label)];
  const sep = header.map(() => '---');
  const rows = vintageRows.map((row) => [
    `**${row.name}**`,
    row.arch,
    ...vintageColumns.map((col) => {
      const detail = row.support[col.key];
      return detail ? `Yes (${detail})` : '—';
    }),
  ]);
  return [
    `| ${header.join(' | ')} |`,
    `| ${sep.join(' | ')} |`,
    ...rows.map((r) => `| ${r.join(' | ')} |`),
  ].join('\n');
}

export function renderHostMarkdownTable(): string {
  const header = ['Host platform', 'Desktop App', 'CLI (`aft`)', 'Native Mounts', 'Auto-Update', 'Notes'];
  const sep = header.map(() => '---');
  const rows = hostRows.map((row) => [
    `**${row.name}** (${row.subtitle})`,
    row.desktop.supported ? (row.desktop.label ? `Yes (${row.desktop.label})` : 'Yes') : (row.desktop.label ?? '—'),
    row.cli.supported ? (row.cli.label ? `Yes (${row.cli.label})` : 'Yes') : '—',
    row.mounts ?? '—',
    row.autoUpdate.supported ? (row.autoUpdate.label ? `Yes (${row.autoUpdate.label})` : 'Yes') : '—',
    row.note,
  ]);
  return [
    `| ${header.join(' | ')} |`,
    `| ${sep.join(' | ')} |`,
    ...rows.map((r) => `| ${r.join(' | ')} |`),
  ].join('\n');
}
