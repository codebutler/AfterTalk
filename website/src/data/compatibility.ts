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

export type SupportStatus = 'full' | 'partial' | 'none';

export interface CellSupport {
  status: SupportStatus;
  detail?: string;
}

export interface VintageColumn {
  key: VintageColumnKey;
  label: string;
  href: string;
  description: string;
}

export interface HostColumn {
  key: 'desktop' | 'cli' | 'mounts' | 'autoUpdate';
  label: string;
  href: string;
  icon: string;
  description: string;
}

export interface VintageRow {
  name: string;
  arch: string;
  support: Partial<Record<VintageColumnKey, string>>;
}

export interface HostRow {
  name: string;
  subtitle: string;
  desktop: CellSupport;
  cli: CellSupport;
  mounts: CellSupport;
  autoUpdate: CellSupport;
}

export const vintageColumns: VintageColumn[] = [
  { key: 'files', label: 'Files', href: 'docs/file-sharing/', description: 'AFP file sharing' },
  { key: 'print', label: 'Print', href: 'docs/printing/', description: 'Virtual AppleTalk & LPR printing' },
  { key: 'remote', label: 'Remote', href: 'docs/remote/', description: 'Apple Network Assistant, ARD 1.x & Timbuktu Pro' },
  { key: 'scripting', label: 'Scripting', href: 'docs/linking/', description: 'Program Linking & AppleScript' },
  { key: 'webProxy', label: 'Web Proxy', href: 'docs/retro-proxy/', description: 'Retro Web Proxy & TLS Bridge' },
  { key: 'macip', label: 'MacIP', href: 'docs/dial-in/#macip', description: 'TCP/IP over AppleTalk (MacIP)' },
  { key: 'dialIn', label: 'Dial-In', href: 'docs/dial-in/', description: 'ARAP & PPP Dial-In' },
  { key: 'time', label: 'Time', href: 'docs/time/', description: 'TimeLord & SNTP clock sync' },
  { key: 'netboot', label: 'NetBoot', href: 'docs/netboot/', description: 'PowerPC NetBoot 1.0/2.0 BSDP & Apple IIgs/IIe a2boot' },
];

export const hostColumns: HostColumn[] = [
  { key: 'desktop', label: 'Desktop App', href: 'docs/install/', icon: 'aftertalk_32.png', description: 'AfterTalk desktop app' },
  { key: 'cli', label: 'CLI', href: 'docs/cli/', icon: 'tools_32.png', description: 'aft command-line tool' },
  { key: 'mounts', label: 'Mounts', href: 'docs/file-sharing/#mounting-shared-disks', icon: 'volume_32.png', description: 'Native OS disk mounting' },
  { key: 'autoUpdate', label: 'Auto-Update', href: 'docs/install/', icon: 'application_32.png', description: 'Built-in and package repository updates' },
];

export const vintageRows: VintageRow[] = [
  {
    name: 'System 6.0.8',
    arch: '68k',
    support: {
      files: 'AFP 1.1 over AppleTalk',
      print: 'ImageWriter II & LaserWriter',
      macip: 'MacTCP over AppleTalk',
      time: 'TimeLord over AppleTalk',
    },
  },
  {
    name: 'Apple IIgs',
    arch: 'ROM 01/03, ProDOS 8 & GS/OS, 65C816',
    support: {
      files: 'AFP 1.1 / 2.0 + ProDOS Info & HasConfigInfo (verified live over LToUDP in headless GSport)',
      print: 'ImageWriter II & LaserWriter (PAP & AirPrint / IPP Everywhere bridge)',
      time: 'TimeLord over AppleTalk',
      netboot: 'Diskless a2boot Stage 0–2 + AFP 2.0 ProDOS startup (verified live in headless GSport ROM 03)',
    },
  },
  {
    name: 'A/UX 3.1.1',
    arch: '68030 / 68040, EtherTalk Phase 2',
    support: {
      files: 'Bidirectional AFP 2.0 / 2.1 over AppleTalk ASP — A/UX client & AppleShare Pro 1.1 server (Guest, Cleartext, Randnum, 2-Way Randnum, FPChangePassword, FPGetSrvrMsg, DTDB; 2 GiB cap — verified live in headless Snow)',
      print: 'LaserWriter PAP (atprint / Chooser) & LPR (PAP verified live in headless Snow)',
      macip: 'Native BSD TCP/IP & A/UX MacTCP bridge (verified live); MacIP (IPGATEWAY) wire-loopback verified',
    },
  },
  {
    name: 'System 7.5–7.6.1',
    arch: '68k / PPC',
    support: {
      files: 'AFP 2.1 (AppleTalk; TCP/IP with AppleShare Client 3.7+)',
      print: 'ImageWriter II/LQ, LaserWriter, DeskWriter, StyleWriter',
      remote: 'Timbuktu Pro 3–5',
      scripting: 'Program Linking (ADSP) & AppleScript',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'MacTCP / Open Transport',
      dialIn: 'ARAP 1.0/2.0 & PPP',
      time: 'TimeLord over AppleTalk',
    },
  },
  {
    name: 'Mac OS 8.0–8.6',
    arch: '68k / PPC',
    support: {
      files: 'AFP 2.1 / 2.2 (AppleTalk, TCP/IP & SLP on 8.5+)',
      print: 'All virtual AppleTalk printers & LPR',
      remote: 'Apple Network Assistant 3.6–4.0 & Timbuktu Pro',
      scripting: 'Program Linking (ADSP) & AppleScript',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'Open Transport',
      dialIn: 'ARAP 1.0/2.0 & PPP',
      time: 'TimeLord & SNTP (8.5+)',
      netboot: 'NetBoot 1.0 (Mac OS 8.6)',
    },
  },
  {
    name: 'Mac OS 9.0–9.2.2',
    arch: 'PPC',
    support: {
      files: 'AFP 2.2 (DHCAST128, AppleTalk, TCP/IP & SLP)',
      print: 'All virtual AppleTalk printers & LPR',
      remote: 'Apple Network Assistant 4.0, ARD 1.x & Timbuktu Pro',
      scripting: 'Program Linking (ADSP & eppc:// TCP 3031)',
      webProxy: 'Retro Proxy & TLS Bridge',
      macip: 'Open Transport',
      dialIn: 'ARAP 1.0/2.0 & PPP',
      time: 'TimeLord & SNTP',
      netboot: 'NetBoot 2.0 (BSDP)',
    },
  },
  {
    name: 'Mac OS X 10.0–10.7',
    arch: 'PPC / Intel',
    support: {
      files: 'AFP 3.0–3.2 over TCP/IP (DHX2, UTF-8, >2 GB, Bonjour, Time Machine _adisk._tcp, and zero-mount AppleTalk-to-TCP RemoteAFPProxyVolume bridging for 10.6+)',
      print: 'LPR & AirPrint / IPP 2.0 / IPP Everywhere bridge',
      remote: 'Apple Remote Desktop 1.0–1.2',
    },
  },
];

export const hostRows: HostRow[] = [
  {
    name: 'macOS 26+',
    subtitle: 'Apple Silicon & Intel',
    desktop: { status: 'full', detail: 'Universal signed & notarized .dmg app with AfterTalk Helper for EtherTalk' },
    cli: { status: 'full', detail: 'Bundled aft CLI inside AfterTalk.app' },
    mounts: { status: 'full', detail: 'Finder (FSKit) native filesystem extension' },
    autoUpdate: { status: 'full', detail: 'Sparkle 2 in-app updates' },
  },
  {
    name: 'macOS 15+ (source)',
    subtitle: 'Swift 6.2+',
    desktop: { status: 'full', detail: 'SwiftPM desktop app built from source (no Finder FSKit)' },
    cli: { status: 'full', detail: 'Built from source with swift build' },
    mounts: { status: 'none', detail: 'Finder FSKit mounting requires macOS 26+' },
    autoUpdate: { status: 'none', detail: 'Update from git and rebuild with Swift' },
  },
  {
    name: 'Linux (x86_64 & arm64)',
    subtitle: 'glibc 2.36+',
    desktop: { status: 'full', detail: 'Native Wayland & X11 desktop app (OpenGL 3.3 Core; .deb, Arch Pacman, AppImage)' },
    cli: { status: 'full', detail: 'aft CLI included in .deb, Pacman, and tarball releases' },
    mounts: { status: 'full', detail: 'FUSE 3 native filesystem mounts' },
    autoUpdate: { status: 'full', detail: 'APT / Pacman repositories or AppImage zsync' },
  },
  {
    name: 'Raspberry Pi (64-bit)',
    subtitle: 'Pi 3, 4, 5, Zero 2 W',
    desktop: {
      status: 'full',
      detail: 'Full Platinum desktop GUI on Raspberry Pi 4 & 5 (OpenGL ES 3.0 / Wayland & X11); headless aftertalk-cli package for Pi 3 & Zero 2 W',
    },
    cli: { status: 'full', detail: 'Zero-GUI aftertalk-cli .deb package' },
    mounts: { status: 'full', detail: 'FUSE 3 native filesystem mounts' },
    autoUpdate: { status: 'full', detail: 'Self-hosted APT repository (.deb)' },
  },
  {
    name: 'WebAssembly',
    subtitle: 'WASI reactor',
    desktop: { status: 'partial', detail: 'Pure-Swift AfterTalkEmbed.wasm browser module (no standalone desktop app)' },
    cli: { status: 'partial', detail: 'Node.js 22+ host harness (no native aft CLI binary)' },
    mounts: { status: 'full', detail: 'Host API — virtual volume callbacks supplied by host page' },
    autoUpdate: { status: 'none', detail: 'Distributed as AfterTalkEmbed.wasm on GitHub Releases' },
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

function formatHostCell(cell: CellSupport): string {
  if (cell.status === 'full') return cell.detail ? `Yes (${cell.detail})` : 'Yes';
  if (cell.status === 'partial') return cell.detail ? `Partial (${cell.detail})` : 'Partial';
  return '—';
}

export function renderHostMarkdownTable(): string {
  const header = ['Host platform', 'Desktop App', 'CLI (`aft`)', 'Mounts', 'Auto-Update'];
  const sep = header.map(() => '---');
  const rows = hostRows.map((row) => [
    `**${row.name}** (${row.subtitle})`,
    formatHostCell(row.desktop),
    formatHostCell(row.cli),
    formatHostCell(row.mounts),
    formatHostCell(row.autoUpdate),
  ]);
  return [
    `| ${header.join(' | ')} |`,
    `| ${sep.join(' | ')} |`,
    ...rows.map((r) => `| ${r.join(' | ')} |`),
  ].join('\n');
}
