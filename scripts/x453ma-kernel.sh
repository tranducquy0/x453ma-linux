#!/usr/bin/env bash
#
# x453ma-kernel — build and install the X453MA kernel on Arch Linux.
#
#   ./scripts/x453ma-kernel.sh [--profile P] config   re-resolve .config from defconfig+fragments
#   ./scripts/x453ma-kernel.sh [--profile P] build    build bzImage + modules (out-of-tree)
#   ./scripts/x453ma-kernel.sh [--profile P] install  install into /boot + /usr/lib/modules
#   ./scripts/x453ma-kernel.sh [--profile P] both     build then install
#   ./scripts/x453ma-kernel.sh [--profile P] verify   check the fragments still resolve
#   ./scripts/x453ma-kernel.sh [--profile P] info     show what would be installed
#   ./scripts/x453ma-kernel.sh profiles               list available profiles
#   ./scripts/x453ma-kernel.sh [--profile custom] [--reconfigure] config|build|both
#
# Profiles live in config/profiles/<id>.conf; default is 'full'. Each profile
# has its own build/<id> directory, kernel localversion and snapshot.
#
# Design notes
#   * Out-of-tree build (build/<profile>/) so your source tree stays clean and
#     an old build can never leak into a new one.
#   * Deliberately does NOT run efibootmgr, bootctl install, or anything else
#     that creates Boot#### entries. This machine's firmware/NVRAM has a
#     history of trouble; boot entry creation stays a manual, explicit act.
#   * Only `bootctl update` is used, and only if systemd-boot is already
#     installed. `update` refreshes the loader binary; `install` is what writes
#     a NVRAM boot entry, and we never call it.
#
set -euo pipefail

PKG="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${SRC:-$(cd -- "$PKG/.." && pwd)}"
SNAPSHOT=""
KNAME=""
LOCALVERSION=""

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m warn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '3,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# shellcheck source=scripts/profile.sh
source "$PKG/scripts/profile.sh"

PROFILE=full
RECONFIGURE=0
CMD=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)   [[ $# -ge 2 ]] || die "--profile needs a name"; PROFILE="$2"; shift 2 ;;
        --profile=*) PROFILE="${1#*=}"; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          usage >&2; die "unknown option: $1" ;;
        *)
            [[ -z "$CMD" ]] || die "unexpected argument: $1"
            CMD="$1"; shift ;;
    esac
done
[[ -n "$CMD" ]] || { usage; exit 2; }

profile_load "$PROFILE" || die "unknown profile '$PROFILE' (available: $(profile_ids | tr '\n' ' '))"
if [[ "$RECONFIGURE" == 1 ]]; then
    [[ "$PROFILE" == custom ]] || die "--reconfigure only applies to --profile custom"
    case "$CMD" in config|build|both) ;; *) die "--reconfigure only applies to config/build/both" ;; esac
fi
KNAME="$(profile_kname "$PROFILE")"
LOCALVERSION="$(profile_localversion "$PROFILE")"
SNAPSHOT="$(profile_snapshot "$PROFILE")"
BUILD="${BUILD:-$PKG/build/$PROFILE}"
FRAGS=()

fragments_for_profile() {
    local out
    out="$(profile_fragments "$PROFILE")" \
        || die "profile '$PROFILE' has a missing fragment (or KERNEL_FRAGMENT points nowhere)"
    mapfile -t FRAGS <<<"$out"
}

ensure_custom_fragment() {
    [[ "$PROFILE" == custom ]] || return 0
    local frag="$PKG/config/profiles/custom.fragment"
    if [[ "$RECONFIGURE" == 1 || ! -f "$frag" ]]; then
        log "running custom feature wizard"
        "$PKG/scripts/custom-profile.sh" --src "$SRC" --output "$frag"
    fi
}

# ---- ccache: the biggest build-time win available on a slow machine ------
# It is a toolchain setting, not a kernel option, so it cannot live in a
# fragment. On 2 cores this is the difference between ~4 hours for every
# config tweak and a few minutes for all but the changed files.
USE_CCACHE="${USE_CCACHE:-auto}"
if [[ "$USE_CCACHE" == auto ]]; then
    command -v ccache >/dev/null 2>&1 && USE_CCACHE=yes || USE_CCACHE=no
fi
if [[ "$USE_CCACHE" == yes ]]; then
    if command -v ccache >/dev/null 2>&1; then
        # CCACHE_BASEDIR makes hits independent of the tree's directory name,
        # so the cache survives re-extracting the kernel under a new version.
        export CCACHE_BASEDIR="$SRC"
        export CCACHE_DIR="${CCACHE_DIR:-$HOME/.cache/ccache}"
        # 3 GiB is ample for one kernel config and does not fight everything
        # else for space on a small SSD.
        ccache -M "${CCACHE_MAXSIZE:-3G}" >/dev/null 2>&1 || true
        ccache -z >/dev/null 2>&1 || true
        MAKE_CC="ccache gcc"
    else
        warn "USE_CCACHE=yes requested but ccache is not installed (pacman -S ccache)"
        USE_CCACHE=no
    fi
fi
[[ "${MAKE_CC:-}" ]] || MAKE_CC="gcc"

JOBS="${JOBS:-$(nproc)}"
# 2 CPUs / 4 GiB: gcc is not the bottleneck, but a parallel link stage on a
# 4 GiB machine is a real OOM risk. Cap at 4.
(( JOBS > 4 )) && JOBS=4

need_root() { [[ $EUID -eq 0 ]] || die "this step needs root: sudo $0 install --profile $PROFILE"; }

check_tree_clean() {
    # Out-of-tree builds refuse to run against a dirty tree; fail with an
    # actionable message instead of the kernel's terse one, and never run
    # mrproper on someone's tree without them asking.
    if [[ -f "$SRC/.config" || -d "$SRC/include/config" \
       || -d "$SRC/arch/$(basename "$PKG")/include/generated" ]] \
       || [[ -d "$SRC/arch/x86/include/generated" ]]; then
        warn "source tree $SRC has build artifacts in it"
        die "out-of-tree builds need a clean tree. Either:
       (a) unpack a pristine copy elsewhere and use:
             SRC=/path/to/linux scripts/x453ma-kernel.sh build --profile $PROFILE
       (b) or deliberately discard it (this deletes .config and generated
           headers in the source tree):
             make -C $SRC mrproper"
    fi
}

kver_of() { # derive the full kernel release from the built tree
    make -s -C "$SRC" O="$BUILD" kernelrelease 2>/dev/null
}

assert_profile_identity() {
    local got
    got="$(sed -n 's/^CONFIG_LOCALVERSION="\(.*\)"$/\1/p' "$BUILD/.config" 2>/dev/null | head -1)"
    [[ "$got" == "$LOCALVERSION" ]] \
        || die "profile '$PROFILE' expects CONFIG_LOCALVERSION=\"$LOCALVERSION\", got \"${got:-<unset>}\"; a fragment overrode kernel identity"
}

write_profile_marker() {
    printf '%s\n' "$PROFILE" > "$BUILD/.profile"
}

assert_build_profile() {
    local marker
    marker="$(cat "$BUILD/.profile" 2>/dev/null || true)"
    [[ "$marker" == "$PROFILE" ]] \
        || die "build dir $BUILD is not initialized for profile '$PROFILE' (marker: ${marker:-none}); run '$0 config --profile $PROFILE'"
}

cmd_config() {
    check_tree_clean
    ensure_custom_fragment
    fragments_for_profile
    log "resolving .config for profile '$PROFILE' from defconfig + ${#FRAGS[@]} fragment(s)"
    printf '     - %s\n' "${FRAGS[@]}"
    mkdir -p "$BUILD"
    make -C "$SRC" O="$BUILD" defconfig
    "$SRC/scripts/kconfig/merge_config.sh" -m -O "$BUILD" "$BUILD/.config" "${FRAGS[@]}"
    make -C "$SRC" O="$BUILD" olddefconfig
    assert_profile_identity
    write_profile_marker
    log "resolved .config: $BUILD/.config"
    log "snapshot it with:  cp $BUILD/.config $SNAPSHOT"
}

cmd_build() {
    check_tree_clean
    mkdir -p "$BUILD"
    if [[ "$RECONFIGURE" == 1 || ! -f "$BUILD/.config" \
       || ( "$PROFILE" == custom && ! -f "$PKG/config/profiles/custom.fragment" ) ]]; then
        [[ -f "$BUILD/.config" && "$RECONFIGURE" != 1 ]] || log "no current .config for profile '$PROFILE'; generating"
        cmd_config
    else
        assert_build_profile
        assert_profile_identity
    fi
    if [[ "$USE_CCACHE" == yes ]]; then
        log "ccache: on (CCACHE_DIR=${CCACHE_DIR:-$HOME/.cache/ccache})"
    else
        log "ccache: OFF — consider: sudo pacman -S ccache  (biggest build-time win)"
    fi
    log "building profile '$PROFILE' with -j$JOBS  (JOBS=$JOBS to override; kernelrelease derived after)"
    make -C "$SRC" O="$BUILD" -j"$JOBS" CC="$MAKE_CC" HOSTCC="$MAKE_CC" bzImage modules
    local kver; kver="$(kver_of)"
    [[ -n "$kver" ]] || die "could not determine kernelrelease"
    log "built $kver"
    printf '%s\n' "$kver" > "$BUILD/.kernelrelease"
    write_profile_marker
    if [[ -f "$BUILD/arch/x86/boot/bzImage" ]]; then
        ls -lh "$BUILD/arch/x86/boot/bzImage" | awk '{printf "    bzImage %s\n", $5}'
    fi
    if [[ "$USE_CCACHE" == yes ]]; then
        log "ccache statistics:"
        ccache -s 2>/dev/null | sed -n '1,6p' | sed 's/^/    /'
    fi
    log "run '$0 install --profile $PROFILE' to install, or '$0 both --profile $PROFILE' next time"
}

cmd_install() {
    need_root
    assert_build_profile
    local kver; kver="$(cat "$BUILD/.kernelrelease" 2>/dev/null || kver_of)"
    [[ -n "$kver" && -f "$BUILD/arch/x86/boot/bzImage" ]] || die "nothing built for profile '$PROFILE'; run '$0 build --profile $PROFILE' first"
    assert_profile_identity

    log "profile: $PROFILE  kernel release: $kver"

    # ---- modules -----------------------------------------------------
    log "installing modules to /usr/lib/modules/$kver"
    rm -rf "/usr/lib/modules/$kver"
    make -C "$SRC" O="$BUILD" modules_install
    depmod -a "$kver"

    # ---- kernel + initramfs -----------------------------------------
    # Name it after the profile so several custom kernels can coexist.
    local vmlinuz="/boot/vmlinuz-$KNAME"
    log "installing $vmlinuz"
    install -m 0644 "$BUILD/arch/x86/boot/bzImage" "$vmlinuz"

    local preset="/etc/mkinitcpio.d/${KNAME}.preset"
    log "writing mkinitcpio preset: $preset"
    install -d -m 0755 /etc/mkinitcpio.d
    cat > "$preset" <<EOF
# Generated by x453ma-kernel.sh — do not edit by hand.
# Mirrors Arch's stock /etc/mkinitcpio.d/linux.preset
ALL_kver="$vmlinuz"
EOF
    if [[ -f /etc/mkinitcpio.d/linux.preset ]]; then
        grep -v '^ALL_kver=' /etc/mkinitcpio.d/linux.preset >> "$preset"
    fi
    grep -q '^ALL_mkinitcpio_args=' "$preset" || echo 'ALL_mkinitcpio_args=""' >> "$preset"

    log "building initramfs (mkinitcpio -p $KNAME)"
    mkinitcpio -p "$KNAME"

    # ---- bootloader --------------------------------------------------
    # ONLY `bootctl update`. We never run `bootctl install` or `efibootmgr`,
    # because those are the operations that write Boot#### entries to this
    # board's NVRAM.
    if command -v bootctl >/dev/null 2>&1 && [[ -d /boot/loader ]]; then
        log "systemd-boot detected: running 'bootctl update' (no NVRAM writes)"
        bootctl update || warn "bootctl update failed; copy the loader manually"
        log "add an entry by hand if you want one in the Boot menu:"
        log "    edit /boot/loader/loader.conf, then reboot and pick it"
    elif command -v efibootmgr >/dev/null 2>&1; then
        log "no systemd-boot layout found; skipping loader update"
    fi

    log "installed. Reboot and select 'Arch Linux ($KNAME)' in the boot menu."
    log "If it does not appear, add it to /boot/loader/loader.conf yourself:"
    cat <<EOF

        title   Arch Linux ($KNAME)
        linux   /vmlinuz-$KNAME
        initrd  /initramfs-$KNAME.img
        options root=PARTUUID=<your-root-partuuid> rootflags=subvol=@ rw rootfstype=btrfs

EOF
}

cmd_info() {
    local kver frag_out
    kver="$(cat "$BUILD/.kernelrelease" 2>/dev/null || kver_of || true)"
    echo "profile     : $PROFILE ($P_DESC)"
    echo "source tree : $SRC"
    echo "build dir   : $BUILD"
    echo "kernel name : $KNAME"
    echo "localversion: $LOCALVERSION"
    echo "fragments   :"
    if frag_out="$(profile_fragments "$PROFILE" 2>/dev/null)"; then
        while IFS= read -r f; do
            printf '              %s\n' "$f"
        done <<<"$frag_out"
    else
        echo "              <missing overlay or KERNEL_FRAGMENT>"
    fi
    echo "snapshot    : $SNAPSHOT"
    echo "jobs        : $JOBS"
    echo "ccache      : $( [[ "$USE_CCACHE" == yes ]] && echo "on (${CCACHE_DIR:-$HOME/.cache/ccache})" || echo 'off — sudo pacman -S ccache' )"
    echo "compiler    : $MAKE_CC ($(gcc --version 2>/dev/null | head -1))"
    echo "kernelrelease: ${kver:-<not built>}"
    echo "mkinitcpio  : $(command -v mkinitcpio || echo '<not installed>')"
    echo "bootctl     : $(command -v bootctl   || echo '<not installed>')"
    echo "/boot       : $(findmnt -no SOURCE,FSTYPE /boot 2>/dev/null || echo '<not a separate mount>')"
    echo "booted via  : $( [[ -d /sys/firmware/efi ]] && echo UEFI || echo 'BIOS/CSM' )"
    echo "swap        : $(free -h 2>/dev/null | awk '/^Swap/{print $2" total, "$3" used"}')"
}

cmd_profiles() {
    local id state
    printf '%-8s %-8s %s\n' PROFILE STATE DESCRIPTION
    for id in $(profile_ids); do
        profile_load "$id" || continue
        state=""
        [[ -f "$(profile_snapshot "$id")" ]] && state+="snap "
        [[ -f "$PKG/build/$id/.kernelrelease" ]] && state+="built"
        printf '%-8s %-8s %s\n' "$id" "${state:-—}" "$P_DESC"
    done
}

case "$CMD" in
    build)    cmd_build ;;
    install)  cmd_install ;;
    both)     cmd_build; cmd_install ;;
    config)   cmd_config ;;
    verify)   "$PKG/scripts/verify-config.sh" --profile "$PROFILE" ;;
    info)     cmd_info ;;
    profiles) cmd_profiles ;;
    *)        usage >&2; die "unknown command: $CMD" ;;
esac
