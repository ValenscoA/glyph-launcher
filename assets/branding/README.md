# SigilNest visual identity assets

All SigilNest brand artwork is original work authored for SigilNest and is
licensed under `GPL-3.0-only`, consistent with the launcher.

## Canonical editable SVG sources

The editable sources live in `ui/assets/` so Slint uses the same files that
packaging/website work can reuse:

- `ui/assets/sigilnest-logo.svg`: primary colour logo (transparent background,
  lime-green `#92e358` sigil mark).
- `ui/assets/sigilnest-logo-mono.svg`: single-colour logo using `currentColor`.
- `ui/assets/sigilnest-app-icon.svg`: symbol-only application icon with the
  dark rounded enclosure and lime-green sigil.
- `ui/assets/sigilnest-watermark.svg`: white watermark used by the launcher
  library background (tinted and faded by the UI).
- `ui/assets/sigilnest-favicon.svg`: compact 32x32 viewBox favicon source.

The mark is a geometric hexagonal enclosure (nest/sigil) surrounding an angular
interlocking S ribbon. It deliberately avoids literal bird/nest drawings,
Mojang/Minecraft artwork, and third-party launcher marks. The lime-green accent
matches the default M3.2 theme accent; the icon works on both dark and light
surfaces because its interior is transparent in the colour/mono logo and
contrast-backed in the application icon.

## Generated platform assets

Generated from `ui/assets/sigilnest-app-icon.svg` and kept under
`assets/branding/`:

- `assets/branding/png/sigilnest-{16,24,32,48,64,128,256,512,1024}.png`
  (8-bit RGBA PNGs at the standard icon resolutions).
- `assets/branding/sigilnest.ico` (multi-size Windows icon: 16, 24, 32, 48,
  64, 128, 256 px).
- `assets/branding/sigilnest.icns` (macOS icon container with PNG chunks for
  16, 32, 64, 128, 256, 512, and 1024 px, including @2x sizes).

Regenerate with ImageMagick from the SVG source, for example:

```sh
for s in 16 24 32 48 64 128 256 512 1024; do
  magick -background none -density 1024 ui/assets/sigilnest-app-icon.svg \
    -resize "${s}x${s}" -depth 8 -strip "assets/branding/png/sigilnest-${s}.png"
done
magick assets/branding/png/sigilnest-256.png assets/branding/png/sigilnest-128.png \
  assets/branding/png/sigilnest-64.png assets/branding/png/sigilnest-48.png \
  assets/branding/png/sigilnest-32.png assets/branding/png/sigilnest-24.png \
  assets/branding/png/sigilnest-16.png assets/branding/sigilnest.ico
```

`assets/branding/sigilnest.icns` is an ICNS container of PNG chunks
(`icp4`, `icp5`, `icp6`, `ic07`-`ic14`); regenerate it from the PNGs above with
an ICNS packer or the equivalent container code.

The existing non-branded instance artwork (`instance-*.svg`) and fallback
avatar artwork (`avatar-fallback*.svg`) remain original GPL-3.0-only assets.
Loader-default instance artwork added for M4.2.1 refinement:
`ui/assets/instance-fabric.svg` (teal/peach woven motif),
`ui/assets/instance-quilt.svg` (plum patchwork/stitch motif),
`ui/assets/instance-forge.svg` (charcoal/ember anvil motif), and
`ui/assets/instance-neoforge.svg` (navy/cyan geometric core motif). These are
assigned only for `auto` icons and never override explicitly selected custom
instance icons.
