#!/usr/bin/env bash
# Generate SYNTHETIC SigilNest Linux test fixtures.
#
# Everything written by this script is fabricated test data: usernames,
# account UUIDs, worlds, mods, resource packs, shader packs, screenshots,
# loader profiles, launcher settings, logs and managed-Java markers. It
# contains NO real Microsoft credentials, tokens, account UUIDs, keyrings,
# Minecraft installations or user data. Fixture files are never executed
# except for the synthetic fake JDK shell stub used to exercise Java
# discovery, which only prints canned version strings.
#
# Usage:
#   tests/linux/fixtures/make-fixtures.sh --dest <dir> [--arch <arch>]
#   tests/linux/fixtures/make-fixtures.sh --data-out <dir> [--arch <arch>]
#   tests/linux/fixtures/make-fixtures.sh --legacy-out <dir> [--arch <arch>]
#
# --dest generates:
#   <dest>/sigilnest-data   current user-data fixture
#   <dest>/legacy-glyph     legacy Glyph user-data fixture for migration tests
#   <dest>/fake-jdk-17      standalone fake JDK 17 for `java set`/`--java`
#
# --data-out/--legacy-out write a single fixture tree at the exact path so
# absolute java_path references embedded in config.toml/instance.json point
# at the location where the fixture is used (e.g. a rootfs /work path).
#
# Safety: refuses to write into a non-empty directory that does not carry our
# `.synthetic-fixture` marker, and refuses obvious system/home targets.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: tests/linux/fixtures/make-fixtures.sh [options]

Generate synthetic SigilNest Linux test fixtures (no real user data).

Options:
  --dest <dir>        Generate sigilnest-data/, legacy-glyph/ and fake-jdk-17/ under <dir>
  --data-out <dir>    Generate only the current user-data fixture at <dir>
  --legacy-out <dir>  Generate only the legacy Glyph fixture at <dir>
  --jdk-out <dir>     Generate only the fake JDK 17 at <dir>
  --arch <arch>       Fixture architecture (default: host uname -m, normalized)
  --help              Show this help

--dest sets defaults for --data-out, --legacy-out and --jdk-out; explicit
output options override those defaults. All generated files are synthetic.
EOF
}

die() {
    printf 'make-fixtures.sh: error: %s\n' "$*" >&2
    exit 1
}

dest=""
data_out=""
legacy_out=""
jdk_out=""
arch=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest)
            [[ $# -ge 2 ]] || die "--dest requires a directory"
            dest="$2"
            shift 2
            ;;
        --dest=*)
            dest="${1#*=}"
            shift
            ;;
        --data-out)
            [[ $# -ge 2 ]] || die "--data-out requires a directory"
            data_out="$2"
            shift 2
            ;;
        --data-out=*)
            data_out="${1#*=}"
            shift
            ;;
        --legacy-out)
            [[ $# -ge 2 ]] || die "--legacy-out requires a directory"
            legacy_out="$2"
            shift 2
            ;;
        --legacy-out=*)
            legacy_out="${1#*=}"
            shift
            ;;
        --jdk-out)
            [[ $# -ge 2 ]] || die "--jdk-out requires a directory"
            jdk_out="$2"
            shift 2
            ;;
        --jdk-out=*)
            jdk_out="${1#*=}"
            shift
            ;;
        --arch)
            [[ $# -ge 2 ]] || die "--arch requires a value"
            arch="$2"
            shift 2
            ;;
        --arch=*)
            arch="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (use --help)"
            ;;
    esac
done

if [[ -z "$dest" && -z "$data_out" && -z "$legacy_out" && -z "$jdk_out" ]]; then
    usage >&2
    die "no output directory requested"
fi

if [[ -n "$dest" ]]; then
    [[ -n "$data_out" ]] || data_out="$dest/sigilnest-data"
    [[ -n "$legacy_out" ]] || legacy_out="$dest/legacy-glyph"
    [[ -n "$jdk_out" ]] || jdk_out="$dest/fake-jdk-17"
fi

if [[ -z "$arch" ]]; then
    case "$(uname -m)" in
        x86_64|amd64) arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *) arch="$(uname -m)" ;;
    esac
fi

command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
command -v md5sum >/dev/null 2>&1 || die "md5sum is required"
command -v base64 >/dev/null 2>&1 || die "base64 is required"

# Guard against accidentally pointing fixture generation at real user data.
guard_target() {
    local dir="$1"
    local resolved home_real
    resolved="$(realpath -m -- "$dir" 2>/dev/null || printf '%s' "$dir")"
    case "$resolved" in
        /|/home|/root|/usr|/usr/local|/etc|/var|/opt|/tmp)
            die "refusing to generate fixtures in protected path: $resolved"
            ;;
    esac
    if [[ -n "${HOME:-}" ]]; then
        home_real="$(realpath -m -- "$HOME" 2>/dev/null || printf '%s' "$HOME")"
        if [[ "$resolved" == "$home_real" ]]; then
            die "refusing to generate fixtures directly in HOME"
        fi
    fi
    if [[ -L "$dir" ]]; then
        die "refusing to generate fixtures into a symlink: $dir"
    fi
    if [[ -e "$dir" ]]; then
        [[ -d "$dir" ]] || die "target exists and is not a directory: $dir"
        if [[ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
            if [[ ! -f "$dir/.synthetic-fixture" ]]; then
                die "refusing to overwrite non-empty directory without .synthetic-fixture marker: $dir"
            fi
            rm -rf -- "$dir"
        fi
    fi
    mkdir -p -- "$dir"
    printf 'synthetic-fixture-v1\n' > "$dir/.synthetic-fixture"
}

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

toml_escape() {
    json_escape "$1"
}

# Deterministic Java-compatible offline UUID for a username
# (MD5("OfflinePlayer:<name>"), version 3, IETF variant).
offline_uuid() {
    local name="$1"
    local digest variant
    digest="$(printf 'OfflinePlayer:%s' "$name" | md5sum | awk '{print $1}')"
    [[ ${#digest} -eq 32 ]] || die "md5sum failed for offline UUID"
    case "${digest:16:1}" in
        0|4|8|c) variant="8" ;;
        1|5|9|d) variant="9" ;;
        2|6|a|e) variant="a" ;;
        *) variant="b" ;;
    esac
    printf '%s3%s%s%s\n' "${digest:0:12}" "${digest:13:3}" "$variant" "${digest:17}"
}

write_synthetic_notice() {
    local root="$1"
    cat > "$root/SYNTHETIC-FIXTURE.txt" <<'EOF'
SYNTHETIC SIGILNEST TEST FIXTURE
================================
This directory was generated by tests/linux/fixtures/make-fixtures.sh.
Every file is fabricated test data. It contains NO real credentials, tokens,
Microsoft account identifiers, keyring entries, Minecraft installations, or
personal user data. Do not point SigilNest at real user data when using it.
EOF
}

write_fake_jdk() {
    local dir="$1" major="$2" version="$3" fixture_arch="$4"
    mkdir -p "$dir/bin"
    cat > "$dir/bin/java" <<EOF
#!/bin/sh
# Synthetic fake JDK stub generated by make-fixtures.sh. Prints canned version
# strings only; never touches the network, keyrings, or user data.
if [ "\${1:-}" = "-XshowSettings:properties" ]; then
    printf '%s\n' \\
        'Property settings:' \\
        '    java.home = /opt/synthetic-jdk' \\
        '    java.version = ${version}' \\
        '    java.vendor = SigilNest Synthetic Fixtures' \\
        '    os.arch = ${fixture_arch}' \\
        '    os.name = Linux' \\
        '    os.version = 6.0' \\
        'openjdk version "${version}" 2026-01-01' \\
        'OpenJDK Runtime Environment SigilNest Synthetic Fixtures (build ${version}+1)' >&2
else
    printf '%s\n' \\
        'openjdk version "${version}" 2026-01-01' \\
        'OpenJDK Runtime Environment SigilNest Synthetic Fixtures (build ${version}+1)' >&2
fi
exit 0
EOF
    chmod 0755 "$dir/bin/java"
    cat > "$dir/release" <<EOF
IMPLEMENTOR="SigilNest Synthetic Fixtures"
JAVA_VERSION="${version}"
OS_ARCH="${fixture_arch}"
EOF
    chmod 0644 "$dir/release"
}

write_managed_java() {
    local root="$1" major="$2" version="$3" fixture_arch="$4" marker_name="$5"
    local runtime="$root/java/$major"
    write_fake_jdk "$runtime" "$major" "$version" "$fixture_arch"
    local release_sha exe_sha archive_sha
    release_sha="$(sha256sum "$runtime/release" | awk '{print $1}')"
    exe_sha="$(sha256sum "$runtime/bin/java" | awk '{print $1}')"
    archive_sha="$(printf 'synthetic-jdk-%s-archive' "$major" | sha256sum | awk '{print $1}')"
    cat > "$runtime/$marker_name" <<EOF
{
  "schema": 1,
  "major": ${major},
  "version": "${version}",
  "vendor": "SigilNest Synthetic Fixtures",
  "arch": "${fixture_arch}",
  "home": "",
  "executable": "bin/java",
  "archive_url": "https://example.invalid/synthetic/jdk-${major}.tar.gz",
  "archive_sha256": "${archive_sha}",
  "archive_size": 1024,
  "archive_format": "tar.gz",
  "file_count": 2,
  "release_sha256": "${release_sha}",
  "executable_sha256": "${exe_sha}"
}
EOF
    chmod 0644 "$runtime/$marker_name"
}

write_world_tree() {
    local root="$1" instance_name="$2" world="$3" mod="$4" pack="$5" shader="$6"
    local mc="$root/instances/$instance_name/minecraft"
    local inst="$root/instances/$instance_name"
    mkdir -p \
        "$inst/logs" \
        "$mc/logs" \
        "$mc/saves/$world/region" \
        "$mc/saves/$world/playerdata" \
        "$mc/mods" \
        "$mc/resourcepacks/$pack/assets/synthetic/lang" \
        "$mc/shaderpacks/$shader/shaders" \
        "$mc/screenshots"
    printf 'SYNTHETIC-NBT level.dat for %s (%s)\n' "$instance_name" "$world" > "$mc/saves/$world/level.dat"
    printf 'SYNTHETIC-REGION r.0.0.mca for %s\n' "$world" > "$mc/saves/$world/region/r.0.0.mca"
    printf 'SYNTHETIC-PLAYERDATA for %s\n' "$world" > "$mc/saves/$world/playerdata/00000000-0000-0000-0000-000000000001.dat"
    printf 'SYNTHETIC-MOD %s (not a real jar; never executed)\n' "$mod" > "$mc/mods/$mod"
    cat > "$mc/resourcepacks/$pack/pack.mcmeta" <<EOF
{"pack":{"pack_format":15,"description":"Synthetic fixture resource pack ${pack}"}}
EOF
    printf '{"synthetic.pack":"%s"}\n' "$pack" > "$mc/resourcepacks/$pack/assets/synthetic/lang/en_us.json"
    printf 'Synthetic shader pack %s (fixture; not executable)\n' "$shader" > "$mc/shaderpacks/$shader/shaders.properties"
    printf '// synthetic fragment shader fixture\nvoid main() {}\n' > "$mc/shaderpacks/$shader/shaders/synthetic.fsh"
    printf '// synthetic vertex shader fixture\nvoid main() {}\n' > "$mc/shaderpacks/$shader/shaders/synthetic.vsh"
    printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=' \
        | base64 -d > "$mc/screenshots/synthetic-2026-01-01_00.00.00.png"
    printf 'version:3465\nsyntheticFixture:true\n' > "$mc/options.txt"
    printf '[00:00:00] [Synthetic/INFO]: synthetic fixture log for %s\n' "$instance_name" > "$mc/logs/latest.log"
    printf '[00:00:00] [Synthetic/INFO]: synthetic instance log for %s\n' "$instance_name" > "$inst/logs/latest.log"
}

write_loader_profile() {
    local root="$1" mc_version="$2" loader_id="$3" main_class="$4"
    local dir="$root/meta/loaders/$mc_version"
    mkdir -p "$dir"
    cat > "$dir/$loader_id.json" <<EOF
{
  "id": "${loader_id}",
  "inheritsFrom": "${mc_version}",
  "mainClass": "${main_class}",
  "type": "release",
  "libraries": [],
  "arguments": {
    "game": [],
    "jvm": []
  }
}
EOF
}

write_instance() {
    local root="$1" name="$2" mc_version="$3" loader="$4" loader_version="$5" loader_id="$6"
    local main_class="$7" java_path="$8" world="$9" mod="${10}" pack="${11}" shader="${12}"
    local inst="$root/instances/$name"
    mkdir -p "$inst"
    local profile_sha=""
    if [[ "$loader" != "Vanilla" ]]; then
        write_loader_profile "$root" "$mc_version" "$loader_id" "$main_class"
        profile_sha="$(sha256sum "$root/meta/loaders/$mc_version/$loader_id.json" | awk '{print $1}')"
    fi
    local java_escaped
    java_escaped="$(json_escape "$java_path")"
    cat > "$inst/instance.json" <<EOF
{
  "schema": 1,
  "name": "${name}",
  "version_id": "${mc_version}",
  "java_required": 17,
  "java_path": "${java_escaped}",
  "java_major": 17,
  "jvm_args": ["-Xmx1G"],
  "window_width": 854,
  "window_height": 480,
  "icon": "auto",
  "loader": "${loader}",
  "loader_version": "${loader_version}",
  "loader_id": "${loader_id}",
  "loader_profile_sha256": "${profile_sha}",
  "base_main_class": "${main_class}",
  "loader_outputs": [],
  "last_played_unix": 1767225600,
  "playtime_secs": 120,
  "last_verified_unix": 1767225600
}
EOF
    chmod 0644 "$inst/instance.json"
    write_world_tree "$root" "$name" "$world" "$mod" "$pack" "$shader"
}

write_accounts() {
    local root="$1" mode="$2"
    local alex_uuid alex_id ms_uuid ms_id legacy_uuid legacy_offline_uuid legacy_offline_id
    alex_uuid="$(offline_uuid SyntheticAlex)"
    alex_id="0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f"
    ms_uuid="0123456789abcdef0123456789abcdef"
    ms_id="$ms_uuid"
    legacy_uuid="fedcba9876543210fedcba9876543210"
    legacy_offline_uuid="$(offline_uuid SyntheticLegacy)"
    legacy_offline_id="22222222222222222222222222222222"
    if [[ "$mode" == "legacy" ]]; then
        cat > "$root/accounts.json" <<EOF
{
  "schema": 1,
  "active": "${legacy_uuid}",
  "accounts": [
    {
      "type": "microsoft",
      "uuid": "${legacy_uuid}",
      "name": "LegacyMicrosoft",
      "added_at": 7
    },
    {
      "account_type": "offline",
      "account_id": "${legacy_offline_id}",
      "uuid": "${legacy_offline_uuid}",
      "name": "SyntheticLegacy",
      "added_at": 8
    }
  ]
}
EOF
    else
        cat > "$root/accounts.json" <<EOF
{
  "schema": 2,
  "active": "${alex_id}",
  "accounts": [
    {
      "account_type": "offline",
      "account_id": "${alex_id}",
      "uuid": "${alex_uuid}",
      "name": "SyntheticAlex",
      "added_at": 1767225600
    },
    {
      "account_type": "microsoft",
      "account_id": "${ms_id}",
      "uuid": "${ms_uuid}",
      "name": "SyntheticMicrosoft",
      "client_id": "00001111-aaaa-2222-bbbb-3333cccc4444",
      "owned_minecraft": true,
      "needs_reauth": false,
      "minecraft_expires_at": 0,
      "added_at": 1767225600
    }
  ]
}
EOF
    fi
    chmod 0600 "$root/accounts.json"
}

write_config() {
    local root="$1" java_path="$2"
    local escaped
    escaped="$(toml_escape "$java_path")"
    cat > "$root/config.toml" <<EOF
# SYNTHETIC fixture configuration - no real credentials or endpoints.
manifest_url = "https://example.invalid/synthetic/version_manifest_v2.json"
resource_base_url = "https://example.invalid/synthetic/resources"
download_concurrency = 4
download_retries = 1
http_timeout_secs = 5
download_timeout_secs = 10
java_path = "${escaped}"
adoptium_api_url = "https://example.invalid/synthetic/adoptium"
java_auto_install = false
fabric_meta_url = "https://example.invalid/synthetic/fabric"
quilt_meta_url = "https://example.invalid/synthetic/quilt"
forge_maven_url = "https://example.invalid/synthetic/forge"
neoforge_maven_url = "https://example.invalid/synthetic/neoforge"
libraries_url = "https://example.invalid/synthetic/libraries"
microsoft_client_id = ""
jvm_args = ["-Xmx1G"]
verify_on_launch = true
offline_mode = false
ui_instance_view = "grid"
ui_group_instances = true
ui_theme = "dark"
ui_accent = "#92e358"
ui_watermark = true
ui_transparency = false
EOF
    chmod 0644 "$root/config.toml"
}

write_launcher_settings() {
    local root="$1" mode="$2"
    local selected="SyntheticVanilla"
    [[ "$mode" == "legacy" ]] && selected="SyntheticLegacy"
    cat > "$root/launcher-settings.json" <<EOF
{
  "schema": 1,
  "synthetic": true,
  "note": "Synthetic launcher settings fixture; never real user configuration.",
  "ui_theme": "dark",
  "ui_accent": "#92e358",
  "offline_mode": false,
  "selected_instance": "${selected}"
}
EOF
    chmod 0644 "$root/launcher-settings.json"
}

write_logs() {
    local root="$1" label="$2"
    mkdir -p "$root/logs"
    printf '[00:00:00] [Synthetic/INFO]: %s fixture log; synthetic only\n' "$label" > "$root/logs/launcher.log"
    chmod 0644 "$root/logs/launcher.log"
}

write_shortcut() {
    local root="$1" mode="$2"
    local name="SyntheticVanilla"
    local label="SigilNest"
    if [[ "$mode" == "legacy" ]]; then
        name="SyntheticLegacy"
        label="Glyph"
    fi
    mkdir -p "$root/shortcuts"
    cat > "$root/shortcuts/$name.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${label} - ${name}
Comment=Launch ${name} with ${label}
Exec=${root}/java/17/bin/java -version
Icon=com.sigilnest.launcher
Terminal=false
Categories=Game;
EOF
    chmod 0644 "$root/shortcuts/$name.desktop"
}

generate_data_tree() {
    local root="$1" mode="$2"
    guard_target "$root"
    write_synthetic_notice "$root"
    write_config "$root" "$root/java/17/bin/java"
    write_accounts "$root" "$mode"
    write_launcher_settings "$root" "$mode"
    write_managed_java "$root" 17 "17.0.2" "$arch" ".sigilnest-java.json"
    write_managed_java "$root" 21 "21.0.1" "$arch" ".glyph-java.json"
    write_logs "$root" "$mode"

    local java_path="$root/java/17/bin/java"
    if [[ "$mode" == "legacy" ]]; then
        write_instance "$root" "SyntheticLegacy" "1.20.1" "Vanilla" "" "" \
            "net.minecraft.client.main.Main" "$java_path" \
            "Legacy World" "synthetic-legacy-mod-1.0.jar" "Synthetic Legacy Pack" "Synthetic Legacy Shaders"
        write_shortcut "$root" legacy
    else
        write_instance "$root" "SyntheticVanilla" "1.20.1" "Vanilla" "" "" \
            "net.minecraft.client.main.Main" "$java_path" \
            "Synthetic Vanilla World" "synthetic-vanilla-mod-1.0.jar" "Synthetic Vanilla Pack" "Synthetic Vanilla Shaders"
        write_instance "$root" "SyntheticFabric" "1.20.1" "Fabric" "0.15.11" "fabric-loader-0.15.11-1.20.1" \
            "net.fabricmc.loader.impl.launch.knot.KnotClient" "$java_path" \
            "Synthetic Fabric World" "synthetic-fabric-mod-1.0.jar" "Synthetic Fabric Pack" "Synthetic Fabric Shaders"
        write_instance "$root" "SyntheticQuilt" "1.20.1" "Quilt" "0.27.0" "quilt-loader-0.27.0-1.20.1" \
            "org.quiltmc.loader.impl.launch.knot.KnotClient" "$java_path" \
            "Synthetic Quilt World" "synthetic-quilt-mod-1.0.jar" "Synthetic Quilt Pack" "Synthetic Quilt Shaders"
        write_instance "$root" "SyntheticForge" "1.20.1" "Forge" "47.4.32" "forge-1.20.1-47.4.32" \
            "cpw.mods.bootstraplauncher.BootstrapLauncher" "$java_path" \
            "Synthetic Forge World" "synthetic-forge-mod-1.0.jar" "Synthetic Forge Pack" "Synthetic Forge Shaders"
        write_instance "$root" "SyntheticNeoForge" "1.21.1" "NeoForge" "21.1.72" "neoforge-21.1.72" \
            "cpw.mods.bootstraplauncher.BootstrapLauncher" "$java_path" \
            "Synthetic NeoForge World" "synthetic-neoforge-mod-1.0.jar" "Synthetic NeoForge Pack" "Synthetic NeoForge Shaders"
        write_shortcut "$root" current
    fi
}

if [[ -n "$data_out" ]]; then
    generate_data_tree "$data_out" current
fi
if [[ -n "$legacy_out" ]]; then
    generate_data_tree "$legacy_out" legacy
fi
if [[ -n "$jdk_out" ]]; then
    guard_target "$jdk_out"
    write_fake_jdk "$jdk_out" 17 "17.0.2" "$arch"
fi

exit 0
