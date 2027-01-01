// ui/desktop-layout.mjs
// Pure, zero-DOM desktop layout and auto-boot planner for the AfterTalk browser
// virtual AppleTalk LAN demo.
//
// Guarantees zero pairwise overlap between:
//   - AfterTalk main window (top-left)
//   - System 7.5.5 / Quadra 650 (top-right, strictly left of desktop icon rail)
//   - System 6.0.8 / Macintosh SE/30 (bottom-left, directly below AfterTalk)
//   - Right-hand Classic Mac desktop icon column
// across all common desktop viewports (1280x800 through 1920x1080 and beyond).

export const DESKTOP_LAYOUT_CONSTANTS = Object.freeze({
  TASKBAR_HEIGHT: 36,
  ICON_RAIL_WIDTH: 96,
  ICON_RAIL_RIGHT: 12,
  ICON_RAIL_TOP: 16,
  ICON_RAIL_BOTTOM: 12,
  ICON_RAIL_OCCUPIED: 108, // ICON_RAIL_WIDTH + ICON_RAIL_RIGHT
  MACHINE_CHROME_W: 4,     // 1px outer border + 1px inner bevel per side
  MACHINE_CHROME_H: 44,    // 1px top border + 22px titlebar + 20px status strip + 1px bottom border
  AFTERTALK_DEFAULT_X: 18,
  AFTERTALK_DEFAULT_Y: 18,
  AFTERTALK_DEFAULT_W: 660,
  AFTERTALK_DEFAULT_H: 464,
  AFTERTALK_MIN_W: 580,
  AFTERTALK_MIN_H: 404,
  MIN_AUTOBOOT_STAGE_W: 960,
  MIN_AUTOBOOT_STAGE_H: 560,
  MIN_TILED_BODY_W: 200,
  MIN_TILED_BODY_H: 140,
  RESIZE_SNAP: 0.03,       // snap distance (in scale units) around 1x, 2x, ... while resizing
});

const DEFAULTS_WIDTH_KEY = 'AfterTalkGUI.MainWindowExpandedWidth.v1';
const DEFAULTS_HEIGHT_KEY = 'AfterTalkGUI.MainWindowExpandedHeight.v1';

function clamp(val, min, max) {
  return Math.max(min, Math.min(max, val));
}

/**
 * Returns true iff two axis-aligned rectangles `{ x, y, w, h }` have positive
 * overlapping area (touching edges do not count as overlap).
 */
export function rectsOverlap(a, b) {
  if (!a || !b || a.w <= 0 || a.h <= 0 || b.w <= 0 || b.h <= 0) return false;
  return (
    a.x < b.x + b.w
    && a.x + a.w > b.x
    && a.y < b.y + b.h
    && a.y + a.h > b.y
  );
}

/**
 * Returns true iff `rect` sits completely inside `[0, 0, stageW, stageH]`.
 */
export function rectWithinStage(rect, stageW, stageH) {
  if (!rect || rect.w <= 0 || rect.h <= 0) return false;
  return (
    rect.x >= 0
    && rect.y >= 0
    && rect.x + rect.w <= stageW
    && rect.y + rect.h <= stageH
  );
}

/**
 * Bounding box of the right-hand Classic Mac desktop icon rail inside `#desktop-stage`.
 */
export function getDesktopIconRailRect(stageW, stageH) {
  const {
    ICON_RAIL_OCCUPIED,
    ICON_RAIL_WIDTH,
    ICON_RAIL_TOP,
    ICON_RAIL_BOTTOM,
  } = DESKTOP_LAYOUT_CONSTANTS;
  return {
    x: Math.max(0, Math.round(stageW - ICON_RAIL_OCCUPIED)),
    y: ICON_RAIL_TOP,
    w: ICON_RAIL_WIDTH,
    h: Math.max(0, Math.round(stageH - ICON_RAIL_TOP - ICON_RAIL_BOTTOM)),
  };
}

/**
 * Responsive inter-window gaps and margins scaled gently to the stage dimensions.
 */
export function getLayoutSpacing(stageW, stageH) {
  return {
    iconRailGap: stageW >= 1360 ? 12 : 10,
    gapX: stageW >= 1500 ? 16 : (stageW >= 1360 ? 14 : 12),
    gapY: stageH >= 920 ? 16 : (stageH >= 840 ? 14 : 12),
    bottomMargin: stageH >= 920 ? 16 : (stageH >= 840 ? 14 : 10),
  };
}

/**
 * Fits a Classic Mac framebuffer (`nativeW × nativeH`) plus Platinum window chrome
 * inside `(maxOuterW × maxOuterH)` while preserving exact aspect ratio.
 * Keeps `scale === 1` (1:1 native pixels) whenever the native window fits.
 */
export function fitAspectBox(
  nativeW,
  nativeH,
  maxOuterW,
  maxOuterH,
  {
    chromeW = DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_W,
    chromeH = DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_H,
  } = {},
) {
  const maxBodyW = Math.max(1, Math.floor(maxOuterW - chromeW));
  const maxBodyH = Math.max(1, Math.floor(maxOuterH - chromeH));

  if (nativeW <= maxBodyW && nativeH <= maxBodyH) {
    return {
      bodyW: nativeW,
      bodyH: nativeH,
      outerW: nativeW + chromeW,
      outerH: nativeH + chromeH,
      scale: 1,
    };
  }

  const scale = Math.min(maxBodyW / nativeW, maxBodyH / nativeH);
  const bodyW = Math.min(maxBodyW, Math.max(1, Math.floor(nativeW * scale)));
  const bodyH = Math.min(maxBodyH, Math.max(1, Math.floor(nativeH * scale)));
  return {
    bodyW,
    bodyH,
    outerW: bodyW + chromeW,
    outerH: bodyH + chromeH,
    scale,
  };
}

/**
 * Computes the aspect-locked box for a Classic Mac window whose grow box was dragged
 * to `(outerW × outerH)`. The pointer is projected onto the framebuffer's diagonal so
 * dragging right, down, or diagonally all resize smoothly. Scales within
 * `RESIZE_SNAP` of a whole multiple snap to it, keeping 1x/2x/... pixels sharp.
 *
 * The box never exceeds `(maxOuterW × maxOuterH)` unless that is smaller than the
 * minimum usable size.
 */
export function computeResizedMachineBox({
  nativeW,
  nativeH,
  outerW,
  outerH,
  maxOuterW,
  maxOuterH,
}) {
  const C = DESKTOP_LAYOUT_CONSTANTS;
  const bodyW = outerW - C.MACHINE_CHROME_W;
  const bodyH = outerH - C.MACHINE_CHROME_H;
  const minScale = Math.min(1, Math.max(C.MIN_TILED_BODY_W / nativeW, C.MIN_TILED_BODY_H / nativeH));
  const maxScale = Math.max(minScale, Math.min(
    (maxOuterW - C.MACHINE_CHROME_W) / nativeW,
    (maxOuterH - C.MACHINE_CHROME_H) / nativeH,
  ));

  let scale = (bodyW * nativeW + bodyH * nativeH) / (nativeW ** 2 + nativeH ** 2);
  const whole = Math.max(1, Math.round(scale));
  if (Math.abs(scale - whole) <= C.RESIZE_SNAP) scale = whole;
  scale = clamp(scale, minScale, maxScale);

  const w = Math.round(nativeW * scale);
  const h = Math.round(nativeH * scale);
  return {
    bodyW: w,
    bodyH: h,
    outerW: w + C.MACHINE_CHROME_W,
    outerH: h + C.MACHINE_CHROME_H,
    scale,
  };
}

/**
 * Computes the ideal initial expanded AfterTalk window size `(w, h)` for a fresh
 * browser session so AfterTalk, System 7.5.5, and System 6.0.8 tile cleanly with
 * maximum 1:1 native sharpness and zero overlap.
 */
export function computeInitialAfterTalkSize(stageW, stageH, { sys7Spec = null, sys6Spec = null } = {}) {
  const C = DESKTOP_LAYOUT_CONSTANTS;
  const { iconRailGap, gapX, gapY, bottomMargin } = getLayoutSpacing(stageW, stageH);
  const usableRight = stageW - C.ICON_RAIL_OCCUPIED - iconRailGap;
  const sys7NativeOuterW = (sys7Spec?.screenWidth || 640) + C.MACHINE_CHROME_W;
  const sys6NativeOuterH = (sys6Spec?.screenHeight || 342) + C.MACHINE_CHROME_H;

  const idealW = usableRight - C.AFTERTALK_DEFAULT_X - gapX - sys7NativeOuterW;
  const idealH = stageH - bottomMargin - C.AFTERTALK_DEFAULT_Y - gapY - sys6NativeOuterH;

  return {
    w: Math.round(clamp(idealW, C.AFTERTALK_MIN_W, C.AFTERTALK_DEFAULT_W)),
    h: Math.round(clamp(idealH, C.AFTERTALK_MIN_H, C.AFTERTALK_DEFAULT_H)),
  };
}

/**
 * Serializes initial AfterTalk main window dimensions into a minimal Apple XML
 * Property List for `WASIUserDefaultsPersistence` (used only when no saved
 * `user_defaults_wasi.plist` exists yet).
 */
export function buildInitialAfterTalkDefaultsPlist({ w, h }) {
  const C = DESKTOP_LAYOUT_CONSTANTS;
  const safeW = Math.round(clamp(Number(w) || C.AFTERTALK_DEFAULT_W, C.AFTERTALK_MIN_W, C.AFTERTALK_DEFAULT_W));
  const safeH = Math.round(clamp(Number(h) || C.AFTERTALK_DEFAULT_H, C.AFTERTALK_MIN_H, C.AFTERTALK_DEFAULT_H));
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    '<dict>',
    `\t<key>${DEFAULTS_WIDTH_KEY}</key>`,
    `\t<real>${safeW}</real>`,
    `\t<key>${DEFAULTS_HEIGHT_KEY}</key>`,
    `\t<real>${safeH}</real>`,
    '</dict>',
    '</plist>',
    '',
  ].join('\n');
}

/**
 * Picks the main AfterTalk window bounding rect from `aftertalkHost.getWindowRects()`.
 */
export function selectMainAfterTalkRect(windowRects) {
  if (!Array.isArray(windowRects) || windowRects.length === 0) return null;
  const valid = windowRects.filter(
    (r) => r && Number.isFinite(r.x) && Number.isFinite(r.y) && r.w > 0 && r.h > 0,
  );
  if (valid.length === 0) return null;
  const primary = valid.find((r) => r.w >= 560 && r.y <= 140);
  if (primary) {
    return {
      x: Math.round(primary.x),
      y: Math.round(primary.y),
      w: Math.round(primary.w),
      h: Math.round(primary.h),
    };
  }
  const widest = valid.reduce((best, r) => (r.w > best.w ? r : best), valid[0]);
  return {
    x: Math.round(widest.x),
    y: Math.round(widest.y),
    w: Math.round(widest.w),
    h: Math.round(widest.h),
  };
}

function findMachineSpec(manifest, id) {
  return manifest?.machines?.find((m) => m.id === id) || null;
}

/**
 * Computes the complete non-overlapping 3-window desktop layout for:
 *   - AfterTalk (top-left)
 *   - System 7.5.5 (top-right, left of icon rail)
 *   - System 6.0.8 (bottom-left, directly below AfterTalk)
 *
 * Uses the live `afterTalkRect` if supplied (so returning users with custom
 * persisted AfterTalk sizes still get zero overlap), otherwise derives the
 * responsive initial AfterTalk rect from `(stageW, stageH)`.
 */
export function computeAutoBootDesktopLayout({
  stageW,
  stageH,
  afterTalkRect = null,
  sys7Spec = null,
  sys6Spec = null,
  manifest = null,
}) {
  const C = DESKTOP_LAYOUT_CONSTANTS;
  const resolvedSys7 = sys7Spec || findMachineSpec(manifest, 'system-7.5.5');
  const resolvedSys6 = sys6Spec || findMachineSpec(manifest, 'system-6.0.8');

  const iconRail = getDesktopIconRailRect(stageW, stageH);
  const { iconRailGap, gapX, gapY, bottomMargin } = getLayoutSpacing(stageW, stageH);
  const usableRight = Math.max(C.AFTERTALK_DEFAULT_X + 240, iconRail.x - iconRailGap);

  const initialAtSize = computeInitialAfterTalkSize(stageW, stageH, {
    sys7Spec: resolvedSys7,
    sys6Spec: resolvedSys6,
  });
  const aftertalk = (
    afterTalkRect
    && Number.isFinite(afterTalkRect.x)
    && Number.isFinite(afterTalkRect.y)
    && afterTalkRect.w > 0
    && afterTalkRect.h > 0
  )
    ? {
        x: Math.round(afterTalkRect.x),
        y: Math.round(afterTalkRect.y),
        w: Math.round(afterTalkRect.w),
        h: Math.round(afterTalkRect.h),
      }
    : {
        x: C.AFTERTALK_DEFAULT_X,
        y: C.AFTERTALK_DEFAULT_Y,
        w: initialAtSize.w,
        h: initialAtSize.h,
      };

  // Top-right slot: System 7.5.5 (Quadra 650) beside AfterTalk, strictly left of icon rail.
  const sys7NativeW = resolvedSys7?.screenWidth || 640;
  const sys7NativeH = resolvedSys7?.screenHeight || 480;
  const sys7SlotX = aftertalk.x + aftertalk.w + gapX;
  const sys7SlotY = aftertalk.y;
  const sys7AvailW = usableRight - sys7SlotX;
  const sys7AvailH = stageH - bottomMargin - sys7SlotY;

  let sys7Placement;
  if (
    sys7AvailW >= C.MIN_TILED_BODY_W + C.MACHINE_CHROME_W
    && sys7AvailH >= C.MIN_TILED_BODY_H + C.MACHINE_CHROME_H
  ) {
    const box = fitAspectBox(sys7NativeW, sys7NativeH, sys7AvailW, sys7AvailH);
    sys7Placement = {
      x: sys7SlotX,
      y: sys7SlotY,
      w: box.outerW,
      h: box.outerH,
      ...box,
      slot: 'top-right',
    };
  } else {
    const fallbackBox = fitAspectBox(
      sys7NativeW,
      sys7NativeH,
      Math.max(C.MIN_TILED_BODY_W + C.MACHINE_CHROME_W, usableRight - C.AFTERTALK_DEFAULT_X),
      Math.max(C.MIN_TILED_BODY_H + C.MACHINE_CHROME_H, stageH - bottomMargin - C.AFTERTALK_DEFAULT_Y),
    );
    sys7Placement = {
      x: Math.max(C.AFTERTALK_DEFAULT_X, usableRight - fallbackBox.outerW),
      y: C.AFTERTALK_DEFAULT_Y,
      w: fallbackBox.outerW,
      h: fallbackBox.outerH,
      ...fallbackBox,
      slot: 'top-right',
    };
  }

  // Bottom-left slot: System 6.0.8 (Macintosh SE/30) directly below AfterTalk.
  const sys6NativeW = resolvedSys6?.screenWidth || 512;
  const sys6NativeH = resolvedSys6?.screenHeight || 342;
  const sys6SlotX = aftertalk.x;
  const sys6SlotY = aftertalk.y + aftertalk.h + gapY;
  // Keep System 6.0.8 strictly left of System 7.5.5 whenever their vertical spans overlap.
  const sys7RightBoundary = sys7Placement.x > sys6SlotX + C.MIN_TILED_BODY_W + gapX
    ? sys7Placement.x - gapX
    : usableRight;
  const sys6AvailW = Math.min(usableRight, sys7RightBoundary) - sys6SlotX;
  const sys6AvailH = stageH - bottomMargin - sys6SlotY;

  let sys6Placement;
  if (
    sys6AvailW >= C.MIN_TILED_BODY_W + C.MACHINE_CHROME_W
    && sys6AvailH >= C.MIN_TILED_BODY_H + C.MACHINE_CHROME_H
  ) {
    const box = fitAspectBox(sys6NativeW, sys6NativeH, sys6AvailW, sys6AvailH);
    sys6Placement = {
      x: sys6SlotX,
      y: sys6SlotY,
      w: box.outerW,
      h: box.outerH,
      ...box,
      slot: 'bottom-left',
    };
  } else {
    const fallbackBox = fitAspectBox(
      sys6NativeW,
      sys6NativeH,
      Math.max(C.MIN_TILED_BODY_W + C.MACHINE_CHROME_W, usableRight - C.AFTERTALK_DEFAULT_X),
      Math.max(C.MIN_TILED_BODY_H + C.MACHINE_CHROME_H, stageH - bottomMargin - C.AFTERTALK_DEFAULT_Y),
    );
    sys6Placement = {
      x: C.AFTERTALK_DEFAULT_X,
      y: Math.max(C.AFTERTALK_DEFAULT_Y, stageH - bottomMargin - fallbackBox.outerH),
      w: fallbackBox.outerW,
      h: fallbackBox.outerH,
      ...fallbackBox,
      slot: 'bottom-left',
    };
  }

  return {
    iconRail,
    aftertalk,
    machines: {
      'system-7.5.5': sys7Placement,
      'system-6.0.8': sys6Placement,
    },
  };
}

/**
 * Computes window placement `{ x, y, w, h, bodyW, bodyH, outerW, outerH, scale, slot }`
 * for any Classic Mac emulator window (auto-booted tiled machines or on-demand
 * cascaded machines such as Mac OS 8.1 and Mac OS 9.0.4).
 */
export function computeMachineWindowPlacement({
  machineId,
  spec,
  stageW,
  stageH,
  afterTalkRect = null,
  manifest = null,
  openMachineIds = [],
}) {
  const layout = computeAutoBootDesktopLayout({
    stageW,
    stageH,
    afterTalkRect,
    manifest,
    sys7Spec: machineId === 'system-7.5.5' ? spec : null,
    sys6Spec: machineId === 'system-6.0.8' ? spec : null,
  });

  if (machineId === 'system-7.5.5' || machineId === 'system-6.0.8') {
    return layout.machines[machineId];
  }

  const C = DESKTOP_LAYOUT_CONSTANTS;
  const { iconRailGap, bottomMargin } = getLayoutSpacing(stageW, stageH);
  const usableRight = Math.max(24 + 240, layout.iconRail.x - iconRailGap);
  const nativeW = spec?.screenWidth || 640;
  const nativeH = spec?.screenHeight || 480;

  const box = fitAspectBox(
    nativeW,
    nativeH,
    Math.max(C.MIN_TILED_BODY_W + C.MACHINE_CHROME_W, usableRight - 24),
    Math.max(C.MIN_TILED_BODY_H + C.MACHINE_CHROME_H, stageH - bottomMargin - C.AFTERTALK_DEFAULT_Y),
  );

  // Cascade on-demand machines cleanly from the right-column anchor while leaving
  // the System 7.5.5 titlebar accessible above and the right desktop icon rail uncovered.
  const openSet = new Set(openMachineIds || []);
  openSet.delete(machineId);
  const otherRightSideCount = Array.from(openSet).filter((id) => id !== 'system-6.0.8').length;
  const baseX = layout.machines['system-7.5.5'].x;

  let x = baseX + otherRightSideCount * 28;
  if (x + box.outerW > usableRight) {
    x = Math.max(24, usableRight - box.outerW - otherRightSideCount * 28);
  }
  const maxTop = Math.max(C.AFTERTALK_DEFAULT_Y, stageH - bottomMargin - box.outerH);
  const y = Math.min(maxTop, C.AFTERTALK_DEFAULT_Y + otherRightSideCount * 36);

  return {
    x: Math.round(x),
    y: Math.round(y),
    w: box.outerW,
    h: box.outerH,
    ...box,
    slot: 'cascade',
  };
}

/**
 * Computes sensible initial bounds for the Ghostty Terminal window, keeping it
 * strictly clear of the right-hand desktop icon rail and bottom taskbar.
 */
export function computeTerminalWindowRect({ stageW, stageH }) {
  const C = DESKTOP_LAYOUT_CONSTANTS;
  const { iconRailGap } = getLayoutSpacing(stageW, stageH);
  const usableRight = Math.max(464, stageW - C.ICON_RAIL_OCCUPIED - iconRailGap);
  const w = Math.min(720, Math.max(440, usableRight - 48));
  const h = Math.min(430, Math.max(240, stageH - 100));
  const x = Math.max(24, Math.min(usableRight - w, 76));
  const y = Math.max(24, Math.min(stageH - h - 24, 92));
  return { x: Math.round(x), y: Math.round(y), w: Math.round(w), h: Math.round(h) };
}

function isTruthyFlag(value) {
  return /^(1|true|yes|on)$/i.test(String(value || '').trim());
}

function isFalsyFlag(value) {
  return /^(0|false|no|off|none)$/i.test(String(value || '').trim());
}

/**
 * Resolves which Classic Mac machine IDs should auto-boot on desktop load.
 *
 * Precedence:
 *   1. `?noautoboot=1` (or `true`/`yes`) disables auto-boot completely.
 *   2. Explicit `?autoboot=...`, `?boot=...`, or `?machine=...`:
 *      - `0`/`false`/`off`/`none` disables auto-boot.
 *      - Comma-separated machine IDs boot exactly those valid machines.
 *   3. Default desktop viewport (`stageW >= 960 && stageH >= 560`):
 *      - Boots all machines marked `autoStart: true` in `machines.json`
 *        (System 6.0.8 + System 7.5.5).
 *   4. Narrow / mobile viewports: skips auto-boot unless explicitly requested
 *      via query parameter (users can still launch any Mac from desktop icons).
 */
export function resolveAutoBootMachineIds(
  manifest,
  { search = '', stageW = 1440, stageH = 900 } = {},
) {
  const machines = Array.isArray(manifest?.machines) ? manifest.machines : [];
  if (machines.length === 0) return [];

  const params = search instanceof URLSearchParams
    ? search
    : new URLSearchParams(String(search || ''));

  if (isTruthyFlag(params.get('noautoboot'))) {
    return [];
  }

  const validIds = new Set(machines.map((m) => m.id));
  for (const key of ['autoboot', 'boot', 'machine']) {
    if (!params.has(key)) continue;
    const raw = (params.get(key) || '').trim();
    if (!raw || isFalsyFlag(raw)) return [];
    const requested = [];
    for (const token of raw.split(',')) {
      const id = token.trim();
      if (validIds.has(id) && !requested.includes(id)) {
        requested.push(id);
      }
    }
    return requested;
  }

  const C = DESKTOP_LAYOUT_CONSTANTS;
  if (stageW < C.MIN_AUTOBOOT_STAGE_W || stageH < C.MIN_AUTOBOOT_STAGE_H) {
    return [];
  }

  return machines.filter((m) => m.autoStart === true).map((m) => m.id);
}
