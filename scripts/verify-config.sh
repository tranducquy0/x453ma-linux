#!/usr/bin/env bash
#
# verify-config.sh — prove that config/x453ma.fragment still resolves the way
# we intend on the *current* kernel tree.
#
# Why this exists: kernel Kconfig symbol names drift between releases. In
# Linux 7.2/7.3 we hit RETPOLINE -> MITIGATION_RETPOLINE, BTRFS_FS_XATTR and
# X86_5LEVEL gone, WLAN_VENDOR_ATH9K -> WLAN_VENDOR_ATH, MOUSEPS2 ->
# MOUSE_PS2, EEPROM_AT24, GPIO base drivers renamed, and an entire media menu
# that silently swallows CONFIG_VIDEO_DEV. A fragment that "looked right" was
# silently dropping R8169 on one iteration and the webcam on another.
#
# Exit status: 0 if every requested setting is honoured, 1 otherwise.
#
set -uo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PKG="$(dirname -- "$HERE")"
SRC="${SRC:-$(cd -- "$PKG/.." && pwd)}"
WORK="${WORK:-$(mktemp -d "${TMPDIR:-/tmp}/x453ma-verify.XXXXXX")}"
KEEP="${KEEP:-0}"
PROFILE="full"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '3,15p' "${BASH_SOURCE[0]}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)   [[ $# -ge 2 ]] || die "--profile needs a name"; PROFILE="$2"; shift 2 ;;
        --profile=*) PROFILE="${1#*=}"; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "unknown argument: $1 (try --help)" ;;
    esac
done

# shellcheck source=scripts/profile.sh
source "$HERE/profile.sh"
profile_load "$PROFILE" || die "unknown profile '$PROFILE' (available: $(profile_ids | tr '\n' ' '))"

if [[ -n "${FRAG:-}" ]]; then
    # Legacy override: verify one arbitrary fragment against x86_64_defconfig.
    FRAGS=("$FRAG")
else
    FRAG_OUT="$(profile_fragments "$PROFILE")" \
        || die "profile '$PROFILE' has a missing fragment (or KERNEL_FRAGMENT points nowhere)"
    mapfile -t FRAGS <<<"$FRAG_OUT"
fi
SNAPSHOT="$(profile_snapshot "$PROFILE")"

# CONFIG_LINUX_DIR lets the caller point at a freshly unpacked kernel tree.
if [[ -n "${CONFIG_LINUX_DIR:-}" ]]; then
    SRC="$CONFIG_LINUX_DIR"
fi

[[ -f "$SRC/Makefile"        ]] || die "not a kernel tree: $SRC"
[[ -f "$SRC/.config"         ]] && die "$SRC is not a clean source tree (it has a .config). Run 'make mrproper' in it, or point CONFIG_LINUX_DIR at a pristine copy."
[[ -d "$SRC/include/config"  ]] && die "$SRC/include/config exists — source tree is not clean; run 'make mrproper'."
[[ -d "$SRC/arch/x86/include/generated" ]] && die "$SRC/arch/x86/include/generated exists — source tree is not clean; run 'make mrproper'."
for f in "${FRAGS[@]}"; do
    [[ -f "$f" ]] || die "no fragment at $f"
done

trap '[ "$KEEP" = 1 ] || rm -rf "$WORK"' EXIT

echo "tree    : $SRC"
echo "profile : $PROFILE"
echo "fragments:"
printf '          %s\n' "${FRAGS[@]}"
echo "workdir : $WORK"
echo

echo "==> make defconfig"
make -C "$SRC" O="$WORK" defconfig >/dev/null || die "defconfig failed"

echo "==> merging ${#FRAGS[@]} fragment(s)"
"$SRC/scripts/kconfig/merge_config.sh" -m -O "$WORK" "$WORK/.config" "${FRAGS[@]}" \
    >"$WORK/merge.log" 2>&1 || { cat "$WORK/merge.log"; die "merge_config.sh failed"; }

echo "==> make olddefconfig (resolves dependencies)"
make -C "$SRC" O="$WORK" olddefconfig >"$WORK/olddefconfig.log" 2>&1 \
    || { cat "$WORK/olddefconfig.log"; die "olddefconfig failed"; }

grep -i 'warning' "$WORK/olddefconfig.log" | sed 's/^/    warn: /'

echo
python3 - "$WORK/.config" "${FRAGS[@]}" <<'PY'
import sys
final, frags = sys.argv[1], sys.argv[2:]
cfg = {}
for line in open(final):
    s = line.strip()
    if s.startswith("CONFIG_") and "=" in s:
        k, v = s.split("=", 1); cfg[k] = v
    elif s.startswith("# CONFIG_") and s.endswith(" is not set"):
        cfg[s[2:-11]] = "n"

# Effective requested state: later fragments override earlier ones, matching
# merge_config.sh. Base y + overlay n must not be reported as a conflict.
desired = {}
for path in frags:
    for raw in open(path):
        s = raw.strip()
        if s.startswith("# CONFIG_") and s.endswith(" is not set"):
            desired[s[2:-11]] = "n"
        elif s.startswith("CONFIG_") and "=" in s:
            k, want = s.split("=", 1)
            desired[k] = want

missing, conflict, ok, off_ok = [], [], 0, 0
for k, want in desired.items():
    if k not in cfg:
        if want == "n":
            off_ok += 1
        else:
            missing.append(k)
    elif cfg[k] != want:
        conflict.append((k, want, cfg[k]))
    else:
        ok += 1

print(f"    honoured verbatim : {ok}")
print(f"    off (omitted)     : {off_ok}   (already satisfied by a parent menu being off)")
print(f"    not emitted       : {len(missing)}   (requested enabled, but symbol gone/dependency-gated)")
print(f"    resolved differently: {len(conflict)}")
for k in sorted(missing):
    print(f"      absent    {k}")
for k, w, g in sorted(conflict):
    print(f"      CONFLICT {k}: wanted {w}, got {g}")

# A conflict is always a bug in the fragment. An absent symbol is only a bug
# if it is something we actively require; the curated list below is the set
# that is expected to vanish because a parent menu is off.
EXPECTED_ABSENT = {
    "CONFIG_ATA_OVERLAY", "CONFIG_ETHERNET_VENDOR_MICROCHIP", "CONFIG_SCSI_ISCSI",
    "CONFIG_ATH9K_COMMON_DEBUG", "CONFIG_ATH9K_COMMON_SPECTRAL", "CONFIG_ATH9K_DEBUGFS",
    "CONFIG_ATH9K_DFS_DEBUGFS", "CONFIG_ATH9K_STATION_STATISTICS",
    "CONFIG_BNX2", "CONFIG_DRM_CIRRUS", "CONFIG_DRM_SIS", "CONFIG_DRM_VIA",
    "CONFIG_E1000", "CONFIG_E1000E", "CONFIG_MT7601U", "CONFIG_RT2X00", "CONFIG_ZD1211RW",
    "CONFIG_OCFS2_FS", "CONFIG_UBIFS_FS", "CONFIG_REGULATOR_DEBUG",
    "CONFIG_SND_PCM_OSS", "CONFIG_EFI_VARS_PSTORE", "CONFIG_WIRELESS_EXT",
    # build-speed.fragment turns ftrace off, so these disappear with it
    "CONFIG_DYNAMIC_FTRACE", "CONFIG_FUNCTION_TRACER",
    "CONFIG_KPROBE_EVENTS", "CONFIG_KPROBE_SAMPLE",
}
unexpected = [k for k in missing if k not in EXPECTED_ABSENT]

print()
if conflict or unexpected:
    if conflict:
        print("FAIL: the fragment did not get what it asked for.")
    if unexpected:
        print("FAIL: these symbols vanished unexpectedly:")
        for k in sorted(unexpected):
            print("   ", k)
    sys.exit(1)

print("PASS: every requested setting resolved as intended.")
print("      (re-run this after every kernel version bump)")
PY
rc=$?

if [[ $rc -eq 0 ]]; then
    echo
    echo "resolved .config left at: $WORK/.config"
    KEEP=1
    echo "copy it to $SNAPSHOT if you want to snapshot it."
fi
exit $rc