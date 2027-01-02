// basilisk-prefs.mjs
// Generates Basilisk II prefs with EtherTalk / AppleTalk enabled in default PRAM
// and `ether js` wired into our virtual L2 learning Ethernet switch.

export function buildBasiliskPrefs(opts = {}) {
  const rom = opts.romPath ?? '/rom';
  const disk = opts.diskPath ?? '/disk0';
  const extras = opts.extraDisks ?? [];
  const w = opts.screenW ?? 640;
  const h = opts.screenH ?? 480;
  const ram = opts.ramsize ?? 16 * 1024 * 1024;
  const modelid = opts.modelid ?? null;
  const cpu = opts.cpu ?? null;
  const nosound = opts.nosound === true;
  const nocdrom = opts.nocdrom !== false;
  const appletalk = opts.appletalk !== false;
  // Omit Basilisk II ExtFS (`/Shared/` / "The Outside World") by default because Classic
  // Mac OS 7.5 File Sharing Extension cannot create its AppleShare PDS file on ExtFS volumes.
  const extfs = opts.extfs ?? null;

  return [
    `rom ${rom}`,
    `disk ${disk}`,
    ...extras.map((p) => `disk ${p}`),
    `screen win/${w}/${h}`,
    `ramsize ${ram}`,
    ...(modelid !== null ? [`modelid ${modelid}`] : []),
    ...(cpu !== null ? [`cpu ${cpu}`] : []),
    ...(extfs ? [`extfs ${extfs}`] : []),
    'ether js',
    `appletalk ${appletalk}`,
    'bootdrive 0',
    'bootdriver 0',
    'frameskip 0',
    'fpu true',
    `nocdrom ${nocdrom}`,
    `nosound ${nosound}`,
    'noclipconversion false',
    'nogui true',
    'jit false',
    'jitfpu false',
    'jitdebug false',
    'jitcachesize 8192',
    'jitlazyflush true',
    'jitinline true',
    'keyboardtype 5',
    'keycodes false',
    'mousewheelmode 1',
    'mousewheellines 3',
    'idlewait true',
    '',
  ].join('\n');
}
