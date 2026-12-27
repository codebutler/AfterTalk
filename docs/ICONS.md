# AfterTalk Icon System & Regeneration Guide

AfterTalk uses a native macOS 26/27 **Icon Composer** bundle (`AppIcon.icon`) as the single source of truth for its app icon across macOS, Linux, the desktop UI, the website, and README, paired with a matching monochrome hybrid template icon for the macOS menu bar and website favicon.

---

## 1. Design & Source of Truth (`AppIcon.icon`)

- **Canonical source:** `Sources/AfterTalkGUI/Resources/AppIcon.icon/`
- **Structure:**
  ```text
  Sources/AfterTalkGUI/Resources/AppIcon.icon/
  ├── icon.json
  └── Assets/
      ├── bg-gradient-light.svg       # Full-bleed diagonal 6-color Classic Apple rainbow (Light / Default)
      ├── bg-gradient-dark.svg        # Jewel-toned deep rainbow gradient (Dark appearance)
      ├── arrow-elevation-shadow.png  # Soft Gaussian elevation shadow behind both arrows
      ├── glass-arrow-top.svg         # Smooth modern Liquid Glass arrow (→, `\` raked tail)
      └── pixel-arrow-bottom.svg      # Spotless 2-path Classic Mac pixel-art arrow (←, `/` raked tail)
  ```

### Layer Architecture

1. **Background (`Background` group)**
   - Full-bleed diagonal six-color Classic Apple rainbow gradient (green → yellow → orange → red → purple → blue).
   - Uses `hidden-specializations` in `icon.json` to switch automatically between `bg-gradient-light.svg` (Default / Light) and `bg-gradient-dark.svg` (jewel-toned Dark appearance) when compiled by Xcode `actool` / `ictool`.
2. **Elevation Shadow (`Elevation Shadow` group)**
   - Uses a pre-blurred 8-bit RGBA Gaussian shadow (`arrow-elevation-shadow.png`, blurred cleanly with `magick -blur 0x26`) rather than stacked SVG `<feDropShadow>` or multi-ring vector shapes, avoiding concentric banding artifacts in CoreGraphics / Icon Composer rasterization.
   - Its silhouette matches the exact **Horizontal Mirror** tail angles of the foreground arrows (`\` top, `/` bottom).
3. **Hybrid Twin Arrows — Horizontal Mirror (`\` top / `/` bottom)**
   - Echoes the bilateral symmetry of the classic Mac OS AppleTalk / Network twin-arrows icon:
     - **Top arrow (`Modern Glass Arrow` group, `glass: true`, `translucency: 0.22`, `specular: true`):** smooth modern Liquid Glass right-pointing arrow (`→`) with a longer top edge (`\=====>`).
     - **Bottom arrow (`Classic Pixel Arrow` group, `glass: false`, `specular: true`):** crisp 1-bit bordered Classic Mac pixel-art left-pointing arrow (`←`) with a longer top edge (`<=====/`).
   - `pixel-arrow-bottom.svg` is constructed on an exact `27×27` pixel grid (`30×16` cells, origin `(107, 454)` on the `1024×1024` canvas) using **two closed orthogonal `<path>` shapes**:
     - Outer silhouette in uniform Platinum border gray (`#666e82`)
     - Spotless pure white interior (`#ffffff`)
   - Using two unioned orthogonal `<path>`s eliminates subpixel hairline seams, stray interior rectangles, and broken tail corners at every scale (`16px`–`1024px`).

---

## 2. Headless Rendering via Xcode `ictool`

Never launch Icon Composer interactively for batch exports. Xcode 26+ ships a headless CLI renderer at:

```bash
ICTOOL="/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
```

Example invocations for any rendition (`Default`, `Dark`, `ClearLight`, `ClearDark`, `TintedDark`):

```bash
# Default (Light) 1024x1024
"$ICTOOL" Sources/AfterTalkGUI/Resources/AppIcon.icon \
  --export-image --output-file /tmp/Default.png \
  --platform macOS --rendition Default --width 1024 --height 1024 --scale 1

# Dark 1024x1024
"$ICTOOL" Sources/AfterTalkGUI/Resources/AppIcon.icon \
  --export-image --output-file /tmp/Dark.png \
  --platform macOS --rendition Dark --width 1024 --height 1024 --scale 1

# Clear Light / Clear Dark 512x512
"$ICTOOL" Sources/AfterTalkGUI/Resources/AppIcon.icon \
  --export-image --output-file /tmp/ClearLight.png \
  --platform macOS --rendition ClearLight --width 512 --height 512 --scale 1
"$ICTOOL" Sources/AfterTalkGUI/Resources/AppIcon.icon \
  --export-image --output-file /tmp/ClearDark.png \
  --platform macOS --rendition ClearDark --width 512 --height 512 --scale 1

# Tinted Dark 512x512
"$ICTOOL" Sources/AfterTalkGUI/Resources/AppIcon.icon \
  --export-image --output-file /tmp/TintedDark.png \
  --platform macOS --rendition TintedDark --width 512 --height 512 --scale 1 \
  --tint-color 0.25 --tint-strength 0.75
```

> **Color Management Pitfall:** `ictool` exports **16-bit/color RGBA PNGs in Display P3**. Always convert to sRGB *before* stripping metadata (`-profile "/System/Library/ColorSync/Profiles/sRGB Profile.icc" -strip -depth 8`) so browsers, Linux desktops, and Metal/OpenGL textures match the exact intended Display P3 appearance without color desaturation or multi-megabyte 16-bit files.

---

## 3. Derived Asset Pipeline

Run the reproducible generator script whenever `AppIcon.icon` changes:

```bash
./scripts/generate-icons.sh
```

This regenerates every derived icon asset headlessly:

| Surface | Output File(s) | Format / Rendition |
| --- | --- | --- |
| **macOS Xcode App Bundles** (`AfterTalk`, `AfterTalkMAS`) | Compiled directly from `Sources/AfterTalkGUI/Resources/AppIcon.icon` via `actool` into `Assets.car` + fallback `AppIcon.icns` | Native Liquid Glass (`Aqua`, `DarkAqua`, `Tintable`) |
| **macOS Fallback `.icns`** (SwiftPM / non-Xcode) | `Sources/AfterTalkGUI/Resources/AppIcon.icns` | `16`–`512` `@1x`/`@2x` via `ictool` + `iconutil` |
| **In-App GUI Brand Icons** (Setup Assistant, About, Software Update) | `Sources/AfterTalkGUI/Resources/Icons/aftertalk_128.png`, `aftertalk_128_dark.png` (`256×256`), `aftertalk_32.png`, `aftertalk_32_dark.png` (`64×64`) | `Default` & `Dark` sRGB 8-bit RGBA (selected dynamically via `UI.isDarkMode` in `SystemIconTextures`) |
| **Linux Desktop Packages** (Arch `PKGBUILD`/`PKGBUILD-bin`, `.deb`, AppImage, tarballs) | `packaging/arch/icons/hicolor/{16,32,128,256,512}x.../apps/aftertalk.png` | `Default` sRGB 8-bit RGBA (validated by `packaging/arch/validate-packaging.sh`) |
| **Website Brand & Touch Icons** | `website/public/app-icon.png` (`256×256` Light), `website/public/app-icon-dark.png` (`256×256` Dark), `website/public/apple-touch-icon.png` (`180×180`), `website/public/icons/aftertalk_32.png` (`32×32`) | `Default` & `Dark` sRGB 8-bit RGBA (rendered smoothly — **never** `image-rendering: pixelated`) |
| **GitHub README** | `docs/screenshots/aftertalk-icon.png` & `aftertalk-icon-dark.png` (`256×256`) | Theme-aware `<picture>` in `README.md` |

### XcodeGen & SwiftPM Wiring

- **`project.yml`** (`AfterTalkApp` template shared by `AfterTalk` and `AfterTalkMAS`):
  ```yaml
  - path: Sources/AfterTalkGUI/Resources/AppIcon.icon
    type: file
    buildPhase: resources
  ```
  - **Important:** Use `type: file` (not `type: folder`) so XcodeGen sets `lastKnownFileType = wrapper.icon;` and Xcode compiles `AppIcon.icon` with `actool` into `Assets.car` + `AppIcon.icns` (rather than copying it as a raw folder).
  - Keep `ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon` and do **not** keep a duplicate `AppIcon.appiconset` in `Assets.xcassets`.
- **`Package.swift`** (`AfterTalkGUI` target):
  - Exclude `"Resources/AppIcon.icon"` and `"Resources/AppIcon.icns"` in `exclude:` so `swift build` emits zero unhandled-resource warnings.

---

## 4. Menu Bar Template Icon & Adaptive Favicon (`29` Sleek Horizontal Mirror)

The menu bar icon and website favicon use a matching monochrome hybrid twin-arrow design (**`29` Sleek, Horizontal Mirror**):
- **Top arrow (`→`):** solid smooth anti-aliased arrow with a `\` raked tail (`\=====>`).
- **Bottom arrow (`←`):** crisp 1-bit pixel-outlined arrow with a `/` raked tail (`<=====/`).

### Assets

1. **macOS Menu Bar Template (`Sources/AfterTalkGUI/Resources/Icons/menubar_36.png`)**
   - `36×36 px` 8-bit RGBA monochrome black (`#111111`) with clean alpha transparency, displayed at `18×18 pt` (`@2x`) with `NSImage.isTemplate = true` in `Packages/SwiftImGui/Sources/SwiftImGui/Platform/SystemTray.swift` and loaded by `Sources/AfterTalkGUI/Utilities/StatusBarController.swift`.
   - **Rasterization pitfall:** Do not rasterize the combined SVG through ImageMagick's built-in SVG engine, which anti-aliases/thickens the 1px bottom pixel outline and closes its white interior shaft. Instead, rasterize only the smooth top `<path>` at `36×36` and stamp the exact integer `1×1` bottom pixel `<rect>`s directly onto the 36×36 RGBA buffer.
2. **Adaptive Website Favicon (`website/public/favicon.svg`)**
   - Exact same `36×36` vector + `shape-rendering="crispEdges"` pixel geometry with an embedded CSS media query:
     ```css
     .fg { fill: #111111; }
     @media (prefers-color-scheme: dark) {
       .fg { fill: #ffffff; }
     }
     ```
   - Wired in `website/astro.config.mjs` (`favicon: '/favicon.svg'`), `website/src/pages/index.astro`, and `docs/test-matrix/index.html`, while `apple-touch-icon.png` stays the full-color Liquid Glass `AppIcon.icon` render.

---

## 5. Visual QA Checklist & Pitfalls

Whenever modifying `AppIcon.icon`, `menubar_36.png`, or `favicon.svg`, verify every item before pushing:

1. **Zoomed 1024×1024 Pixel Arrow Check (`Default` & `Dark`):**
   - Zero stray gray blocks, speckles, or horizontal banding inside the white interior.
   - Uniform, unbroken 1-pixel `#666e82` border around the entire arrowhead, shaft, and `/` 45° raked tail.
   - `arrow-elevation-shadow.png` aligns cleanly with the `\` top / `/` bottom arrow silhouettes.
2. **Small-Size Legibility:**
   - Inspect `64×64` and `32×32` renders (Dock / Finder / Linux launcher) and `18pt` (`36×36 @2x`) menu bar icon on both Light and Dark surfaces.
3. **In-App GUI Screenshots:**
   - Capture headless offscreen Metal screenshots (`AFTERTALK_CAPTURE_DIR=... AFTERTALK_SETUP_WIZARD_CAPTURE=1` and `AFTERTALK_ABOUT_CAPTURE=1`) and refresh `website/public/gui/{light,dark}/wizard-welcome.png` (exact `1240×902` tight window crop `-crop 1240x902+56+56 +repage`).
4. **Build & Bundle Verification:**
   - `xcodegen generate` + `xcodebuild` for both `AfterTalk` and `AfterTalkMAS` with zero `actool`/Swift warnings.
   - Verify `Contents/Resources/Assets.car`, `Contents/Resources/AppIcon.icns`, `CFBundleIconName = AppIcon`, and `CFBundleIconFile = AppIcon` in both built `.app` bundles (`xcrun --sdk macosx assetutil --info .../Assets.car` confirms `NSAppearanceNameAqua`, `NSAppearanceNameDarkAqua`, and `ISAppearanceTintable`).
   - `swift build --build-tests` (0 warnings) & `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --filter "SwiftImGuiTests|ToolbarAndMenuBarTests"`.
   - `./packaging/arch/validate-packaging.sh`.
   - `cd website && bun run build && bun run check` (both default `/AfterTalk/` and `SITE_BASE=/AfterTalk/pr-preview/pr-<num>/`).
