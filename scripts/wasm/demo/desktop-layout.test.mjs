// desktop-layout.test.mjs
// Unit tests for the AfterTalk browser virtual LAN desktop layout planner and
// auto-boot resolver (`ui/desktop-layout.mjs`).
//
// Run:
//   node --test scripts/wasm/demo/desktop-layout.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  DESKTOP_LAYOUT_CONSTANTS,
  buildInitialAfterTalkDefaultsPlist,
  computeAutoBootDesktopLayout,
  computeInitialAfterTalkSize,
  computeMachineWindowPlacement,
  computeResizedMachineBox,
  computeTerminalWindowRect,
  fitAspectBox,
  getDesktopIconRailRect,
  rectWithinStage,
  rectsOverlap,
  resolveAutoBootMachineIds,
  selectMainAfterTalkRect,
} from './ui/desktop-layout.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, 'machines.json'), 'utf8'));

const DESKTOP_VIEWPORTS = [
  { name: '1280x800', w: 1280, h: 800 },
  { name: '1366x768', w: 1366, h: 768 },
  { name: '1440x900', w: 1440, h: 900 },
  { name: '1512x982', w: 1512, h: 982 },
  { name: '1600x1000', w: 1600, h: 1000 },
  { name: '1728x1117', w: 1728, h: 1117 },
  { name: '1920x1080', w: 1920, h: 1080 },
  { name: '2560x1440', w: 2560, h: 1440 },
];

function assertZeroPairwiseOverlap(namedRects, context) {
  for (let i = 0; i < namedRects.length; i++) {
    for (let j = i + 1; j < namedRects.length; j++) {
      const [nameA, rectA] = namedRects[i];
      const [nameB, rectB] = namedRects[j];
      assert.equal(
        rectsOverlap(rectA, rectB),
        false,
        `${context}: expected zero overlap between ${nameA} ${JSON.stringify(rectA)} and ${nameB} ${JSON.stringify(rectB)}`,
      );
    }
  }
}

test('machines.json marks both system-6.0.8 and system-7.5.5 as autoStart: true', () => {
  const byId = new Map(manifest.machines.map((m) => [m.id, m]));
  assert.equal(byId.get('system-6.0.8')?.autoStart, true);
  assert.equal(byId.get('system-7.5.5')?.autoStart, true);
  assert.equal(byId.get('mac-os-8.1')?.autoStart, false);
  assert.equal(byId.get('mac-os-9.0.4')?.autoStart, false);
});

test('auto-boot 3-window layout has zero pairwise overlap across all desktop viewports', () => {
  for (const vp of DESKTOP_VIEWPORTS) {
    const stageW = vp.w;
    const stageH = vp.h - DESKTOP_LAYOUT_CONSTANTS.TASKBAR_HEIGHT;
    const layout = computeAutoBootDesktopLayout({ stageW, stageH, manifest });
    const at = layout.aftertalk;
    const sys7 = layout.machines['system-7.5.5'];
    const sys6 = layout.machines['system-6.0.8'];
    const icons = layout.iconRail;

    assertZeroPairwiseOverlap(
      [
        ['AfterTalk', at],
        ['System 7.5.5', sys7],
        ['System 6.0.8', sys6],
        ['Desktop Icons', icons],
      ],
      vp.name,
    );

    // Every window fits cleanly inside the stage above the bottom taskbar
    assert.equal(rectWithinStage(at, stageW, stageH), true, `${vp.name}: AfterTalk out of stage`);
    assert.equal(rectWithinStage(sys7, stageW, stageH), true, `${vp.name}: System 7.5.5 out of stage`);
    assert.equal(rectWithinStage(sys6, stageW, stageH), true, `${vp.name}: System 6.0.8 out of stage`);

    // Exact relative tiling geometry:
    // - Top-left: AfterTalk
    // - Top-right (strictly right of AfterTalk, strictly left of desktop icons): System 7.5.5
    // - Bottom-left (directly below AfterTalk with positive gap): System 6.0.8
    assert.ok(sys7.x > at.x + at.w, `${vp.name}: System 7.5.5 should sit strictly right of AfterTalk`);
    assert.equal(sys7.y, at.y, `${vp.name}: System 7.5.5 should align top with AfterTalk`);
    assert.ok(sys7.x + sys7.w < icons.x, `${vp.name}: System 7.5.5 should leave gap before icon rail`);

    assert.equal(sys6.x, at.x, `${vp.name}: System 6.0.8 should align left with AfterTalk`);
    assert.ok(sys6.y > at.y + at.h, `${vp.name}: System 6.0.8 should sit strictly below AfterTalk`);
    assert.ok(sys6.x + sys6.w < sys7.x, `${vp.name}: System 6.0.8 should stay left of System 7.5.5`);

    // Exact chrome math and aspect-ratio preservation
    assert.equal(sys7.outerW, sys7.bodyW + DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_W);
    assert.equal(sys7.outerH, sys7.bodyH + DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_H);
    assert.equal(sys6.outerW, sys6.bodyW + DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_W);
    assert.equal(sys6.outerH, sys6.bodyH + DESKTOP_LAYOUT_CONSTANTS.MACHINE_CHROME_H);

    const sys7AspectErr = Math.abs(sys7.bodyW / sys7.bodyH - 640 / 480);
    const sys6AspectErr = Math.abs(sys6.bodyW / sys6.bodyH - 512 / 342);
    assert.ok(sys7AspectErr < 0.02, `${vp.name}: System 7.5.5 aspect drift ${sys7AspectErr}`);
    assert.ok(sys6AspectErr < 0.02, `${vp.name}: System 6.0.8 aspect drift ${sys6AspectErr}`);
  }
});

test('1440x900 and larger viewports render both System 7.5.5 and System 6.0.8 at 1:1 native pixels', () => {
  for (const vp of DESKTOP_VIEWPORTS.filter((v) => v.w >= 1440 && v.h >= 900)) {
    const stageW = vp.w;
    const stageH = vp.h - DESKTOP_LAYOUT_CONSTANTS.TASKBAR_HEIGHT;
    const layout = computeAutoBootDesktopLayout({ stageW, stageH, manifest });
    const sys7 = layout.machines['system-7.5.5'];
    const sys6 = layout.machines['system-6.0.8'];

    assert.equal(sys7.scale, 1, `${vp.name}: expected native 1:1 scale for System 7.5.5`);
    assert.equal(sys7.bodyW, 640);
    assert.equal(sys7.bodyH, 480);

    assert.equal(sys6.scale, 1, `${vp.name}: expected native 1:1 scale for System 6.0.8`);
    assert.equal(sys6.bodyW, 512);
    assert.equal(sys6.bodyH, 342);
  }
});

test('returning profiles with persisted 660x464 AfterTalk still have zero overlap on every desktop viewport', () => {
  const persistedAfterTalk = { x: 18, y: 18, w: 660, h: 464 };
  for (const vp of DESKTOP_VIEWPORTS) {
    const stageW = vp.w;
    const stageH = vp.h - DESKTOP_LAYOUT_CONSTANTS.TASKBAR_HEIGHT;
    const layout = computeAutoBootDesktopLayout({
      stageW,
      stageH,
      afterTalkRect: persistedAfterTalk,
      manifest,
    });
    const sys7 = layout.machines['system-7.5.5'];
    const sys6 = layout.machines['system-6.0.8'];

    assertZeroPairwiseOverlap(
      [
        ['AfterTalk (persisted)', layout.aftertalk],
        ['System 7.5.5', sys7],
        ['System 6.0.8', sys6],
        ['Desktop Icons', layout.iconRail],
      ],
      `${vp.name} (persisted 660x464)`,
    );
    assert.equal(rectWithinStage(sys7, stageW, stageH), true, `${vp.name}: System 7.5.5 out of stage`);
    assert.equal(rectWithinStage(sys6, stageW, stageH), true, `${vp.name}: System 6.0.8 out of stage`);
  }
});

test('on-demand machines (Mac OS 8.1, Mac OS 9.0.4) and Terminal stay clear of desktop icon rail and cascade cleanly', () => {
  const mac81Spec = manifest.machines.find((m) => m.id === 'mac-os-8.1');
  const mac90Spec = manifest.machines.find((m) => m.id === 'mac-os-9.0.4');

  for (const vp of DESKTOP_VIEWPORTS) {
    const stageW = vp.w;
    const stageH = vp.h - DESKTOP_LAYOUT_CONSTANTS.TASKBAR_HEIGHT;
    const iconRail = getDesktopIconRailRect(stageW, stageH);

    const mac81 = computeMachineWindowPlacement({
      machineId: 'mac-os-8.1',
      spec: mac81Spec,
      stageW,
      stageH,
      manifest,
      openMachineIds: ['system-6.0.8', 'system-7.5.5'],
    });
    const mac90 = computeMachineWindowPlacement({
      machineId: 'mac-os-9.0.4',
      spec: mac90Spec,
      stageW,
      stageH,
      manifest,
      openMachineIds: ['system-6.0.8', 'system-7.5.5', 'mac-os-8.1'],
    });
    const term = computeTerminalWindowRect({ stageW, stageH });

    assert.equal(rectsOverlap(mac81, iconRail), false, `${vp.name}: Mac OS 8.1 overlaps icon rail`);
    assert.equal(rectsOverlap(mac90, iconRail), false, `${vp.name}: Mac OS 9.0.4 overlaps icon rail`);
    assert.equal(rectsOverlap(term, iconRail), false, `${vp.name}: Terminal overlaps icon rail`);

    assert.equal(rectWithinStage(mac81, stageW, stageH), true, `${vp.name}: Mac OS 8.1 out of stage`);
    assert.equal(rectWithinStage(mac90, stageW, stageH), true, `${vp.name}: Mac OS 9.0.4 out of stage`);
    assert.equal(rectWithinStage(term, stageW, stageH), true, `${vp.name}: Terminal out of stage`);

    // Distinct cascade offset between Mac OS 8.1 and Mac OS 9.0.4
    assert.ok(
      mac90.x !== mac81.x || mac90.y !== mac81.y,
      `${vp.name}: expected Mac OS 9.0.4 to cascade distinctly from Mac OS 8.1`,
    );
  }
});

test('resolveAutoBootMachineIds handles desktop defaults, mobile screens, and URL overrides', () => {
  // Desktop viewports auto-boot both System 6.0.8 and System 7.5.5
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '', stageW: 1440, stageH: 864 }),
    ['system-6.0.8', 'system-7.5.5'],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?wisp=off&nonostr=1', stageW: 1280, stageH: 764 }),
    ['system-6.0.8', 'system-7.5.5'],
  );

  // Mobile / narrow viewports skip auto-boot by default
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '', stageW: 390, stageH: 808 }),
    [],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '', stageW: 768, stageH: 988 }),
    [],
  );

  // Opt-out query params
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?noautoboot=1', stageW: 1440, stageH: 864 }),
    [],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?autoboot=none', stageW: 1440, stageH: 864 }),
    [],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?boot=0', stageW: 1440, stageH: 864 }),
    [],
  );

  // Explicit machine overrides (including on narrow viewports, ignoring unknown IDs, deduplicating)
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?machine=system-7.5.5', stageW: 1440, stageH: 864 }),
    ['system-7.5.5'],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, {
      search: '?autoboot=mac-os-9.0.4,system-6.0.8,unknown-mac,mac-os-9.0.4',
      stageW: 640,
      stageH: 480,
    }),
    ['mac-os-9.0.4', 'system-6.0.8'],
  );
  assert.deepEqual(
    resolveAutoBootMachineIds(manifest, { search: '?boot=mac-os-8.1', stageW: 1920, stageH: 1044 }),
    ['mac-os-8.1'],
  );
});

test('computeInitialAfterTalkSize, plist builder, fitAspectBox, and selectMainAfterTalkRect', () => {
  assert.deepEqual(computeInitialAfterTalkSize(1920, 1044), { w: 660, h: 464 });
  assert.deepEqual(computeInitialAfterTalkSize(1512, 946), { w: 660, h: 464 });
  assert.deepEqual(computeInitialAfterTalkSize(1440, 864), { w: 644, h: 432 });
  assert.deepEqual(computeInitialAfterTalkSize(1280, 764), { w: 580, h: 404 });

  const plist = buildInitialAfterTalkDefaultsPlist({ w: 644, h: 432 });
  assert.match(plist, /<key>AfterTalkGUI\.MainWindowExpandedWidth\.v1<\/key>\s*<real>644<\/real>/);
  assert.match(plist, /<key>AfterTalkGUI\.MainWindowExpandedHeight\.v1<\/key>\s*<real>432<\/real>/);

  const clampedPlist = buildInitialAfterTalkDefaultsPlist({ w: 100, h: 9999 });
  assert.match(clampedPlist, /<real>580<\/real>/);
  assert.match(clampedPlist, /<real>464<\/real>/);

  const nativeBox = fitAspectBox(512, 342, 600, 500);
  assert.equal(nativeBox.scale, 1);
  assert.equal(nativeBox.outerW, 516);
  assert.equal(nativeBox.outerH, 386);

  const scaledBox = fitAspectBox(512, 342, 420, 320);
  assert.ok(scaledBox.scale < 1);
  assert.ok(scaledBox.outerW <= 420);
  assert.ok(scaledBox.outerH <= 320);

  const picked = selectMainAfterTalkRect([
    { x: 100, y: 200, w: 320, h: 240 },
    { x: 18, y: 18, w: 644, h: 432 },
  ]);
  assert.deepEqual(picked, { x: 18, y: 18, w: 644, h: 432 });
});

test('computeResizedMachineBox keeps aspect ratio, snaps to whole scales, and clamps to stage and minimum', () => {
  const { MACHINE_CHROME_W: cw, MACHINE_CHROME_H: ch, MIN_TILED_BODY_W, MIN_TILED_BODY_H } = DESKTOP_LAYOUT_CONSTANTS;
  const resize = (bodyW, bodyH, extra = {}) => computeResizedMachineBox({
    nativeW: 640,
    nativeH: 480,
    outerW: bodyW + cw,
    outerH: bodyH + ch,
    maxOuterW: 4000,
    maxOuterH: 4000,
    ...extra,
  });

  // Unchanged size is a no-op.
  assert.deepEqual(resize(640, 480), { bodyW: 640, bodyH: 480, outerW: 640 + cw, outerH: 480 + ch, scale: 1 });

  // Dragging along a single axis grows and shrinks both dimensions proportionally.
  for (const [w, h, grows] of [[840, 480, true], [640, 700, true], [440, 480, false], [640, 260, false]]) {
    const box = resize(w, h);
    assert.equal(box.scale > 1, grows, `${w}x${h} -> scale ${box.scale}`);
    assert.ok(Math.abs(box.bodyW / box.bodyH - 640 / 480) < 0.01);
  }

  // Near-integer scales snap to exact multiples.
  assert.equal(resize(650, 488).scale, 1);
  assert.equal(resize(1270, 950).scale, 2);

  // Stage bounds win over the pointer and over snapping.
  const capped = resize(1280, 960, { maxOuterW: 1000, maxOuterH: 700 });
  assert.ok(capped.outerW <= 1000 && capped.outerH <= 700);

  // Inverted drags stop at the minimum usable size.
  const tiny = resize(-500, -500);
  assert.ok(tiny.bodyW >= MIN_TILED_BODY_W && tiny.bodyH >= MIN_TILED_BODY_H);
});
