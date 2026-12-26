import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const siteRoot = path.resolve(__dirname, '..');
const repoRoot = path.resolve(siteRoot, '..');
const mediaOut = path.join(siteRoot, 'public', 'media');
const assetsOut = path.join(siteRoot, 'src', 'assets');

/**
 * Curated manifest of real AfterTalkGUI and Classic Mac OS screenshots synced
 * from their canonical repo locations (zero duplicate PNGs in git).
 * Fails fast if any referenced screenshot is missing.
 */
const ASSET_MANIFEST = {
  // App icons & classic Platinum icons
  'icon-64.png': 'Apps/AfterTalkGUI/Resources/Assets.xcassets/AppIcon.appiconset/icon_32x32@2x.png',
  'icon-128.png': 'Apps/AfterTalkGUI/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png',
  'ico-appletalk.png': 'Apps/AfterTalkGUI/Resources/Icons/appleTalk_32.png',
  'ico-appleshare.png': 'Apps/AfterTalkGUI/Resources/Icons/appleShare_32.png',
  'ico-laserwriter.png': 'Apps/AfterTalkGUI/Resources/Icons/laserWriter_32.png',
  'ico-router.png': 'Apps/AfterTalkGUI/Resources/Icons/router_32.png',
  'ico-filesharing.png': 'Apps/AfterTalkGUI/Resources/Icons/fileSharing_32.png',
  'ico-monitor.png': 'Apps/AfterTalkGUI/Resources/Icons/monitor_32.png',
  'ico-extension.png': 'Apps/AfterTalkGUI/Resources/Icons/extension_32.png',
  'ico-macip.png': 'Apps/AfterTalkGUI/Resources/Icons/macip_32.png',
  'ico-proxy.png': 'Apps/AfterTalkGUI/Resources/Icons/proxy_32.png',
  'ico-modem.png': 'Apps/AfterTalkGUI/Resources/Icons/modem_32.png',
  'ico-time.png': 'Apps/AfterTalkGUI/Resources/Icons/time_32.png',
  'ico-mcp.png': 'Apps/AfterTalkGUI/Resources/Icons/mcp_32.png',
  'ico-tools.png': 'Apps/AfterTalkGUI/Resources/Icons/tools_32.png',
  'ico-devices.png': 'Apps/AfterTalkGUI/Resources/Icons/devices_32.png',

  // Hero & cross-platform AfterTalkGUI captures (Light & Dark Platinum pairs; Linux is native Wayland only)
  'aftertalk-action.png': 'docs/screenshots/aftertalk-action.png',
  'aftertalk-action-dark.png': 'docs/screenshots/aftertalk-action-dark.png',
  'aftertalk-linux-wayland-light.png': 'docs/screenshots/aftertalk-linux.png',
  'aftertalk-linux-wayland-dark.png': 'docs/screenshots/aftertalk-linux-dark.png',

  // AfterTalkGUI Platinum windows (Light & Dark pairs)
  'gui-setup-assistant-light.png': 'docs/screenshots/ui/setup-assistant-light.png',
  'gui-setup-assistant-dark.png': 'docs/screenshots/ui/setup-assistant-dark.png',
  'gui-chooser-light.png': 'docs/screenshots/ui/chooser-light.png',
  'gui-chooser-dark.png': 'docs/screenshots/ui/chooser-dark.png',
  'gui-finder-light.png': 'docs/screenshots/ui/finder-light.png',
  'gui-finder-dark.png': 'docs/screenshots/ui/finder-dark.png',
  'gui-resource-browser-light.png': 'docs/screenshots/ui/resource-browser-light.png',
  'gui-resource-browser-dark.png': 'docs/screenshots/ui/resource-browser-dark.png',
  'gui-appleshare-activity-light.png': 'docs/screenshots/ui/appleshare-activity-light.png',
  'gui-appleshare-activity-dark.png': 'docs/screenshots/ui/appleshare-activity-dark.png',
  'gui-printing-activity-light.png': 'docs/screenshots/ui/printing-activity-light.png',
  'gui-printing-activity-dark.png': 'docs/screenshots/ui/printing-activity-dark.png',
  'gui-proxy-activity-light.png': 'docs/screenshots/ui/proxy-activity-light.png',
  'gui-proxy-activity-dark.png': 'docs/screenshots/ui/proxy-activity-dark.png',
  'gui-arap-activity-light.png': 'docs/screenshots/ui/arap-activity-light.png',
  'gui-arap-activity-dark.png': 'docs/screenshots/ui/arap-activity-dark.png',
  'gui-packet-monitor-light.png': 'docs/screenshots/ui/packet-monitor-light.png',
  'gui-packet-monitor-dark.png': 'docs/screenshots/ui/packet-monitor-dark.png',
  'gui-mcp-activity-light.png': 'docs/test-matrix/artifacts/20261226-m68k-zero-sudo/qa/mcp-activity-light.png',
  'gui-mcp-activity-dark.png': 'docs/test-matrix/artifacts/20261226-m68k-zero-sudo/qa/mcp-activity-dark.png',

  // Classic Mac OS — File Sharing & Chooser (System 7.5.5, 7.6.1, Mac OS 8.1, Mac OS 9.2.2)
  'classic-macos922-chooser-afp.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/02-macos922-chooser-afpserver.png',
  'classic-macos922-afp-login.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/03-macos922-afp-login-dialog.png',
  'classic-macos922-afp-mounted.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/05-macos922-afp-mounted-finder.png',
  'classic-macos922-network-browser-slp.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/at007-network-browser-slp.png',
  'classic-macos81-afp-mounted.png': 'docs/test-matrix/artifacts/20261226-phase1-fixes-live/04-macos81-afp-mounted-desktop.png',
  'classic-macos81-broadcast.png': 'docs/test-matrix/artifacts/20261226-phase1-fixes-live/05-macos81-afp-broadcast-alert.png',
  'classic-macos81-dualfork.png': 'docs/test-matrix/artifacts/20261226-phase1-fixes-live/08-macos81-afp-dualfork-authentic-icon.png',
  'classic-sys755-chooser.png': 'docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-chooser-sys755.png',
  'classic-sys761-sharing-setup.png': 'docs/test-matrix/artifacts/20261226-m68k-zero-sudo/05-sys761-sharing-setup.png',

  // Classic Mac OS — Vintage Printing
  'classic-macos922-chooser-lw8.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/07-macos922-chooser-laserwriter8.png',
  'classic-macos922-lw8-print.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/09-macos922-lw8-pap-print-dialog.png',
  'classic-macos922-chooser-iw.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/prt002-chooser-imagewriter.png',
  'classic-imagewriter-greenbar.png': 'docs/test-matrix/artifacts/20261226-wave5b/prt002-imagewriter-greenbar-clean.png',
  'classic-deskwriter-rendered.png': 'docs/test-matrix/artifacts/20261226-wave5b/prt004-deskwriter-rendered-clean.png',
  'classic-macos81-lpr-verified.png': 'docs/test-matrix/artifacts/20261226-phase1-fixes-live/11-macos81-lpr-verified.png',
  'classic-macos922-chooser-stylewriter.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/prt005-chooser-stylewriter.png',

  // Classic Mac OS — Remote Control (ANA / ARD) & Program Linking
  'classic-ana-ddp-fullscreen.png': 'docs/test-matrix/artifacts/20261226-wave5b/ana003-after-ddp-fullscreen.png',
  'classic-ana-udp-fullscreen.png': 'docs/test-matrix/artifacts/20261226-wave5b/ana003-after-udp-fullscreen.png',
  'classic-ana-curtain.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/ana002-curtain-macos922.png',
  'classic-ana-message.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/ana002-message-macos922.png',
  'classic-ppc-empty-trash.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/06-macos922-ppc-adsp-empty-trash.png',

  // Classic Mac OS — Modern Web (Retro HTTP Proxy) & MacIP
  'classic-macos922-ie5-hn.png': 'docs/test-matrix/artifacts/20261226-ppc-macos922-netboot/13-macos922-ie5-hn-https.png',
  'classic-macos81-ie4-hn.png': 'docs/test-matrix/artifacts/20261226-phase1-fixes-live/14-macos81-ie4-hn-https-clean-svg.png',
  'classic-macos81-ie-proxy-settings.png': 'docs/test-matrix/artifacts/20261226-m68k-zero-sudo/23-macos81-ie-proxy-configured.png',
  'classic-macos922-macip-tcpip.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/mip002-tcpip-macip-lease.png',
  'classic-macos922-ie5-macip.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/mip003-ie5-example-macip.png',

  // Classic Mac OS — Routing, Zones, InterPoll & ARAP Dial-In
  'classic-macos81-multizone.png': 'docs/test-matrix/artifacts/20261226-m68k-rootless-l2/rtr-chooser-multizone-macos81.png',
  'classic-sys761-arap-setup.png': 'docs/test-matrix/artifacts/20261226-m68k-arap-live/01-sys761-remote-access-setup-usr.png',
  'classic-sys761-arap-connected.png': 'docs/test-matrix/artifacts/20261226-m68k-arap-live/03-sys761-hayes-connected.png',
  'classic-sys761-arap-zones.png': 'docs/test-matrix/artifacts/20261226-m68k-arap-live/04-sys761-chooser-two-zones-over-arap.png',
  'classic-macos922-interpoll.png': 'docs/test-matrix/artifacts/20261226-macos922-completion/at005-interpoll-macos922.png',

  // Classic Mac OS — NetBoot 2.0 & TimeLord
  'classic-netboot-bsdp.png': 'docs/test-matrix/artifacts/20261226-socket-vmnet-netboot/03-netboot-openbios-bsdp-loaded.png',
  'classic-netboot-starting-up.png': 'docs/test-matrix/artifacts/20261226-socket-vmnet-netboot/04-netboot-macos9-starting-up.png',
  'classic-netboot-desktop.png': 'docs/test-matrix/artifacts/20261226-socket-vmnet-netboot/05-netboot-macos9-desktop.png',
  'classic-tardis-macos81.png': 'docs/test-matrix/artifacts/20261226-m68k-completion/tim001-tardis-macos81.png',
};

fs.mkdirSync(mediaOut, { recursive: true });
fs.mkdirSync(assetsOut, { recursive: true });

// Remove stale files in public/media not in manifest
const expected = new Set(Object.keys(ASSET_MANIFEST));
for (const entry of fs.readdirSync(mediaOut)) {
  if (!expected.has(entry)) {
    fs.rmSync(path.join(mediaOut, entry), { force: true });
  }
}

let copied = 0;
for (const [destName, relSrc] of Object.entries(ASSET_MANIFEST)) {
  const absSrc = path.join(repoRoot, relSrc);
  if (!fs.existsSync(absSrc)) {
    console.error(`[prepare-assets] Missing required asset: ${relSrc}`);
    process.exit(1);
  }
  const absDest = path.join(mediaOut, destName);
  fs.copyFileSync(absSrc, absDest);
  copied++;
}

// Starlight logo asset
fs.copyFileSync(
  path.join(repoRoot, 'Apps/AfterTalkGUI/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png'),
  path.join(assetsOut, 'logo.png')
);

console.log(`[prepare-assets] Synced ${copied} screenshots/icons into public/media/`);
