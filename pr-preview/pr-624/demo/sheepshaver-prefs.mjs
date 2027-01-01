// sheepshaver-prefs.mjs
// Generates SheepShaver prefs for PowerPC Mac OS 9.0.4 with EtherTalk / AppleTalk
// enabled via `ether js` wired directly into the virtual L2 learning Ethernet switch.

export function buildSheepShaverPrefs(opts = {}) {
  const rom = opts.romPath ?? '/rom';
  const disk = opts.diskPath ?? '/disk0';
  const extras = opts.extraDisks ?? [];
  const w = opts.screenW ?? 640;
  const h = opts.screenH ?? 480;
  const ram = opts.ramsize ?? 64 * 1024 * 1024;
  const nosound = opts.nosound === true;
  const nocdrom = opts.nocdrom !== false;
  const appletalk = opts.appletalk !== false;
  const extfs = opts.extfs ?? null;

  return [
    `rom ${rom}`,
    `disk ${disk}`,
    ...extras.map((p) => `disk ${p}`),
    `screen win/${w}/${h}`,
    `ramsize ${ram}`,
    // Point extfs at a non-existent path when omitted so SheepShaver's default
    // `extfs /` does not mount "The Outside World" (ExtFS breaks Classic Mac OS 9
    // File Sharing Extension when it tries to create AppleShare PDS on ExtFS).
    `extfs ${extfs || '/nonexistent'}`,
    'windowmodes 0',
    'screenmodes 0',
    'seriala',
    'serialb',
    'ether js',
    'nonet false',
    `appletalk ${appletalk}`,
    'bootdrive 0',
    'bootdriver 0',
    'frameskip 0',
    'gfxaccel false',
    `nocdrom ${nocdrom}`,
    `nosound ${nosound}`,
    'nogui true',
    'noclipconversion false',
    'ignoresegv true',
    'ignoreillegal false',
    'jit false',
    'jit68k false',
    'keyboardtype 5',
    'hardcursor false',
    'hotkey 0',
    'scale_nearest false',
    'scale_integer false',
    'cpuclock 0',
    'yearofs 0',
    'dayofs 0',
    'mag_rate 0',
    'swap_opt_cmd false',
    'sound_buffer 0',
    'name_encoding 0',
    'keycodes false',
    'mousewheelmode 1',
    'mousewheellines 3',
    'idlewait true',
    '',
  ].join('\n');
}
