# Manual native testing: Linux

Linux x86_64 is the current development and native-verified platform. These
steps separate automated checks from manual Wayland/X11 verification and use
isolated temporary data directories only; your Hyprland session, real
instances, and Minecraft data are not modified.

## 1. Identify desktop, display, architecture, and dependencies

```bash
uname -s -r -m
echo "XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-}"
echo "WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}"
echo "DISPLAY=${DISPLAY:-}"
ldd --version | head -n 1
```

On Wayland, verify the session is native or XWayland intentionally; on
Hyprland/Linux, do not switch the owner's live workspaces during automated
tests. For an isolated GUI run use a temporary headless Sway compositor (as
M4.3.1 did) rather than taking over the active desktop.

Runtime libraries: release binaries dynamically link standard glibc/libgcc
and may load X11/Wayland/XKB/GL libraries through Slint/winit depending on
desktop. Build dependencies for Linux CI are:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  pkg-config libfontconfig1-dev libfreetype-dev \
  libxkbcommon-dev libwayland-dev libx11-dev libxcursor-dev \
  libxrandr-dev libxi-dev libgl1-mesa-dev
```

Check the built binary with `ldd target/release/sigilnest`; on Linux the
Slint/fontique stack links `libfontconfig.so.1` and `libfreetype.so.6` in
addition to glibc. Missing runtime libraries should be installed from
distribution packages, not downloaded from untrusted sources. CI artifacts for Linux target x86_64 or ARM64; do not
run an ARM64 binary on x86_64 (or vice versa) unless intentionally using a
compatible emulator for investigation.

## 2. Automated local checks

From the repository checkout:

```bash
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo run --locked -- --data-dir /tmp/sigilnest-m441-selftest self-test
cargo build --locked --release
SIGILNEST_NATIVE_REPORT=/tmp/sigilnest-native-report-linux.txt \
  bash scripts/test-native-linux.sh target/release/sigilnest
```

The native smoke script verifies isolated Unicode/space paths, config init,
offline account lifecycle/world preservation, Java discovery/process spawn,
fixture offline planning, and Rune embedded resource discovery. Add `--gui`
when a display is available (or run inside an isolated headless Sway
compositor) to verify the window stays alive and exits on termination.

Download a CI artifact (if testing the packaged artifact rather than a local
build):

```bash
mkdir -p /tmp/sigilnest-ci /tmp/sigilnest-ci-extracted
gh api repos/ValenscoA/sigilnest/actions/artifacts/18072492769/zip > /tmp/sigilnest-ci/sigilnest-linux-x86_64-ci.tar.gz
# ARM64 alternative: artifact 18072702585 / sigilnest-linux-aarch64-ci.tar.gz
tar -xzf /tmp/sigilnest-ci/sigilnest-linux-x86_64-ci.tar.gz -C /tmp/sigilnest-ci-extracted
cd /tmp/sigilnest-ci-extracted
sha256sum -c SHA256SUMS
bash ./scripts/test-native-linux.sh ./sigilnest
```

`gh run download` does not work directly for raw `.tar.gz` artifacts (it tries
to unzip them); use the artifacts API or the browser download.

The extracted CI archive includes its smoke script and shared library under
`./scripts/`.

Do not use real Microsoft credentials; offline/local-account checks need no
keyring access. Managed Java installation downloads from Adoptium only when
you explicitly run `java install` and are online; ordinary smoke tests use
the existing JDK or skip Java-dependent checks.

## 3. Wayland verification

Isolated Wayland (headless Sway, preserving the owner's Hyprland session):

```bash
RUNTIME="$(mktemp -d /tmp/sigilnest-sway-runtime.XXXXXX)"
CONF="$(mktemp /tmp/sigilnest-sway-XXXXXX.conf)"
cat > "$CONF" <<'EOF'
output HEADLESS-1 resolution 1280x800
default_border none
EOF
WLR_BACKENDS=headless WLR_RENDERER=vulkan WLR_LIBINPUT_NO_DEVICES=1 \
  XDG_RUNTIME_DIR="$RUNTIME" sway -c "$CONF" &
SWAY_PID=$!
sleep 2
export XDG_RUNTIME_DIR="$RUNTIME" SWAYSOCK="$(ls "$RUNTIME"/sway-ipc.*.sock | head -n 1)"
swaymsg output HEADLESS-1 resolution 1280x800
DATA="$RUNTIME/data"
./sigilnest --data-dir "$DATA" config init
./sigilnest --data-dir "$DATA" accounts add-offline NativeTester
./sigilnest --data-dir "$DATA" config set offline_mode true
./sigilnest --data-dir "$DATA" gui &
GUI_PID=$!
sleep 3
swaymsg -t get_tree | grep -E 'SigilNest|name|app_id' | head -n 40
grim -o HEADLESS-1 "$RUNTIME/sigilnest-wayland.png"
kill "$GUI_PID" 2>/dev/null || true
wait "$GUI_PID" 2>/dev/null || true
kill "$SWAY_PID" 2>/dev/null || true
```

Check: focused frameless window, `app_id`/window identity `SigilNest`,
non-blank rendering, offline account/mode indicators, and no stderr crash
messages. On an X11 session (`XDG_SESSION_TYPE=x11`, `DISPLAY` set), run the
same `--data-dir ... gui` test; if compositor transparency is unavailable,
opaque theme surfaces must remain readable. Compositor blur/vibrancy is not
implemented and is not required.

## 4. Manual GUI and offline checks

From the repository or CI archive, with a disposable `--data-dir`:

1. Open `gui`, verify dark/light/system themes and custom titlebar controls.
2. Add a local offline account, rename/select/remove it; confirm worlds in
   `<data>/instances/.../minecraft/saves` are untouched.
3. Enable Offline mode in Settings, restart, confirm persistence, disable it.
4. Check Java discovery and `process-test`; managed Java install/repair/remove
   can be tested online in a disposable directory (Temurin 8/17/21/25 target
   availability depends on Adoptium OS/arch metadata).
5. Optional real offline Minecraft launch requires legitimate game files in
   the isolated data dir; use an isolated display/world and never point at
   your normal Minecraft/PrismLauncher data. Report the specific version,
   loader, Java, and whether main menu/world lifecycle was reached.

## 5. Network-boundary verification

Launcher-controlled offline behavior is fixture-tested with request counters.
On Linux with unprivileged user/network namespaces available:

```bash
unshare -Urn true && echo "network namespace available"
```

The integration suite runs offline account/plan/readiness/launch/prepare
fixtures inside `unshare -Urn` when available, and does not require network
access. Actual Minecraft/loader processes may make their own network requests
(user attributes/Realms/loader checks); that traffic is outside the launcher
network boundary. Do not claim OS-level isolation of game/mod sockets.

## 6. Collect diagnostics

Return the smoke report (`SIGILNEST_NATIVE_REPORT` path, default under
`${TMPDIR:-/tmp}`), `uname -s -r -m`, desktop/display variables, `ldd` output,
exact failing command/stderr, and GUI screenshot/log notes with personal
paths redacted. Never send credentials, tokens, keyring files, or personal
Minecraft data.
