#!/usr/bin/env bash
#
# x453ma-kernel — build and install the X453MA kernel on Arch Linux or Void.
#
#   ./scripts/x453ma-kernel.sh [--profile P] config   re-resolve .config from defconfig+fragments
#   ./scripts/x453ma-kernel.sh [--profile P] build    build bzImage + modules (out-of-tree)
#   ./scripts/x453ma-kernel.sh [--profile P] install  install into /boot + modules dir
#   ./scripts/x453ma-kernel.sh install-zip <zip>      install a CI-built kernel zip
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
#   * Bootloader entries are regular config files. Never run efibootmgr or
#     bootctl install; neither is needed to add a selectable kernel entry.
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
    sed -n '3,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# shellcheck source=scripts/profile.sh
source "$PKG/scripts/profile.sh"

DISTRO_ID="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | head -1 | tr -d '"')"
DISTRO_NAME="$(sed -n 's/^NAME="\([^"]*\)".*/\1/p' /etc/os-release 2>/dev/null | head -1)"
[[ -n "$DISTRO_NAME" ]] || DISTRO_NAME="Linux"
if [[ "$DISTRO_ID" == void ]]; then
    MODULES_DIR=/lib/modules
    INITRAMFS_TOOL=dracut
else
    MODULES_DIR=/usr/lib/modules
    INITRAMFS_TOOL=mkinitcpio
fi

PROFILE=full
PROFILE_SET=0
RECONFIGURE=0
CMD=""
ZIP_PATH=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)   [[ $# -ge 2 ]] || die "--profile needs a name"; PROFILE="$2"; PROFILE_SET=1; shift 2 ;;
        --profile=*) PROFILE="${1#*=}"; PROFILE_SET=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          usage >&2; die "unknown option: $1" ;;
        *)
            if [[ -z "$CMD" ]]; then
                CMD="$1"; shift
            elif [[ "$CMD" == install-zip && -z "$ZIP_PATH" ]]; then
                ZIP_PATH="$1"; shift
            else
                die "unexpected argument: $1"
            fi ;;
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
        if [[ "$DISTRO_ID" == void ]]; then
            warn "USE_CCACHE=yes requested but ccache is not installed (xbps-install -S ccache)"
        else
            warn "USE_CCACHE=yes requested but ccache is not installed (pacman -S ccache)"
        fi
        USE_CCACHE=no
    fi
fi
[[ "${MAKE_CC:-}" ]] || MAKE_CC="gcc"

JOBS="${JOBS:-$(nproc)}"
# 2 CPUs / 4 GiB: gcc is not the bottleneck, but a parallel link stage on a
# 4 GiB machine is a real OOM risk. Cap at 4.
(( JOBS > 4 )) && JOBS=4

need_root() {
    [[ $EUID -eq 0 ]] || die "this step needs root: sudo $0 ${1:-install}"
}

ZIP_TMP=""
ZIP_STAGE=""
ZIP_BACKUP=""
cleanup_zip() {
    if [[ -n "${ZIP_TMP:-}" ]]; then rm -rf -- "$ZIP_TMP"; fi
    if [[ -n "${ZIP_STAGE:-}" ]]; then rm -rf -- "$ZIP_STAGE"; fi
    return 0
}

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
        if [[ "$DISTRO_ID" == void ]]; then
            log "ccache: OFF — consider: sudo xbps-install -S ccache  (biggest build-time win)"
        else
            log "ccache: OFF — consider: sudo pacman -S ccache  (biggest build-time win)"
        fi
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

write_initramfs() { # <kname> <kver>
    local kname="$1" kver="$2" image="/boot/initramfs-$1.img"
    if [[ "$DISTRO_ID" == void ]]; then
        command -v dracut >/dev/null 2>&1 || die "Void install requires dracut (xbps-install -S dracut)"
        log "building initramfs with dracut for $kver"
        dracut --force --kver "$kver" "$image"
        return
    fi

    local preset="/etc/mkinitcpio.d/${kname}.preset"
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

    log "building initramfs (mkinitcpio -p $kname)"
    mkinitcpio -p "$kname"
}

current_kernel_options() {
    local arg first=1
    [[ -r /proc/cmdline ]] || return 1
    read -r -a CURRENT_CMDLINE < /proc/cmdline
    CURRENT_OPTIONS=""
    for arg in "${CURRENT_CMDLINE[@]}"; do
        case "$arg" in BOOT_IMAGE=*|initrd=*) continue ;; esac
        if (( first )); then first=0; else CURRENT_OPTIONS+=" "; fi
        CURRENT_OPTIONS+="$arg"
    done
    [[ -n "$CURRENT_OPTIONS" ]]
}

write_systemd_boot_entry() { # <kname> <options>
    local kname="$1" options="$2" entries="/boot/loader/entries"
    [[ -d /boot/loader ]] || return 0
    install -d -m 0755 "$entries"
    cat > "$entries/$kname.conf" <<EOF
title   $DISTRO_NAME ($kname)
linux   /vmlinuz-$kname
initrd  /initramfs-$kname.img
options $options
EOF
    log "wrote systemd-boot entry $entries/$kname.conf"
}

write_grub_entry() { # <kname> <options>
    local kname="$1" options="$2" custom="/etc/grub.d/40_custom" cfg=""
    local marker="# BEGIN x453ma-kernel $kname" temp fs_uuid
    command -v grub-mkconfig >/dev/null 2>&1 || return 0
    if [[ -d /boot/grub ]]; then
        cfg=/boot/grub/grub.cfg
    elif [[ -d /boot/grub2 ]]; then
        cfg=/boot/grub2/grub.cfg
    else
        warn "GRUB is installed but no /boot/grub{,2} directory exists; skipped GRUB entry"
        return 0
    fi
    command -v grub-probe >/dev/null 2>&1 || { warn "grub-probe not found; skipped GRUB entry"; return 0; }
    fs_uuid="$(grub-probe --target=fs_uuid "/boot/vmlinuz-$kname")" \
        || { warn "could not identify the filesystem for /boot/vmlinuz-$kname; skipped GRUB entry"; return 0; }
    [[ -n "$fs_uuid" ]] || { warn "GRUB returned an empty filesystem UUID; skipped GRUB entry"; return 0; }

    install -d -m 0755 "$(dirname "$custom")"
    [[ -f "$custom" ]] || printf '#!/bin/sh\nexec tail -n +3 $0\n' > "$custom"
    temp="$(mktemp "${TMPDIR:-/tmp}/x453ma-grub.XXXXXX")"
    awk -v marker="$marker" 'index($0, marker) == 1 { skip=1; next } skip && $0 == "# END x453ma-kernel" { skip=0; next } !skip { print }' "$custom" > "$temp"
    cat >> "$temp" <<EOF
$marker
menuentry '$DISTRO_NAME ($kname)' --class gnu-linux --class gnu --class os {
    search --no-floppy --fs-uuid --set=root $fs_uuid
    linux /vmlinuz-$kname $options
    initrd /initramfs-$kname.img
}
# END x453ma-kernel
EOF
    install -m 0755 "$temp" "$custom"
    rm -f "$temp"
    grub-mkconfig -o "$cfg" || warn "grub-mkconfig failed; GRUB entry is saved in $custom"
    log "wrote GRUB entry to $cfg"
}

update_bootloader_and_print_entry() { # <kname>
    local kname="$1" options
    current_kernel_options || { warn "cannot read current kernel options; skipped bootloader entries"; return 0; }
    write_systemd_boot_entry "$kname" "$CURRENT_OPTIONS"
    write_grub_entry "$kname" "$CURRENT_OPTIONS"
    log "installed. Reboot and select '$DISTRO_NAME ($kname)' to boot this kernel."
}

cmd_install() {
    need_root "install --profile $PROFILE"
    command -v "$INITRAMFS_TOOL" >/dev/null 2>&1 \
        || die "missing initramfs tool: $INITRAMFS_TOOL"
    assert_build_profile
    local kver; kver="$(cat "$BUILD/.kernelrelease" 2>/dev/null || kver_of)"
    [[ -n "$kver" && -f "$BUILD/arch/x86/boot/bzImage" ]] || die "nothing built for profile '$PROFILE'; run '$0 build --profile $PROFILE' first"
    assert_profile_identity

    log "profile: $PROFILE  kernel release: $kver"

    # ---- modules -----------------------------------------------------
    log "installing modules to $MODULES_DIR/$kver"
    rm -rf "$MODULES_DIR/$kver"
    make -C "$SRC" O="$BUILD" modules_install
    depmod -a "$kver"

    # ---- kernel + initramfs -----------------------------------------
    # Name it after the profile so several custom kernels can coexist.
    local vmlinuz="/boot/vmlinuz-$KNAME"
    log "installing $vmlinuz"
    install -m 0644 "$BUILD/arch/x86/boot/bzImage" "$vmlinuz"

    write_initramfs "$KNAME" "$kver"
    update_bootloader_and_print_entry "$KNAME"
}

zip_list() {
    if command -v unzip >/dev/null 2>&1; then
        unzip -Z1 "$1"
    else
        bsdtar -tf "$1"
    fi
}

zip_extract() { # <zip> <dest-dir>
    if command -v unzip >/dev/null 2>&1; then
        unzip -q "$1" -d "$2"
    else
        bsdtar -xf "$1" -C "$2"
    fi
}

info_field() { # <build-info> <field>
    sed -n "s/^$2: //p" "$1" | head -1
}

cmd_install_zip() {
    [[ -n "$ZIP_PATH" ]] || die "usage: $0 install-zip <kernel-<profile>-<sha>.zip>"
    [[ -f "$ZIP_PATH" ]] || die "no such zip: $ZIP_PATH"
    need_root "install-zip $ZIP_PATH"

    local zip tool
    zip="$(cd -- "$(dirname -- "$ZIP_PATH")" && pwd)/$(basename -- "$ZIP_PATH")"
    if ! command -v unzip >/dev/null 2>&1 && ! command -v bsdtar >/dev/null 2>&1; then
        die "need unzip or bsdtar to read $zip"
    fi
    for tool in tar zstd sha256sum depmod "$INITRAMFS_TOOL"; do
        command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
    done

    trap cleanup_zip EXIT
    ZIP_TMP="$(mktemp -d "${TMPDIR:-/tmp}/x453ma-zip.XXXXXX")"
    local extract="$ZIP_TMP/extract"
    mkdir -p "$extract"

    local entry entries
    entries="$(zip_list "$zip")" || die "cannot read zip: $zip"
    while IFS= read -r entry || [[ -n "$entry" ]]; do
        case "$entry" in
            "" ) continue ;;
            /*|..|../*|*/../*|*/..) die "unsafe path in zip: $entry" ;;
        esac
    done <<<"$entries"
    zip_extract "$zip" "$extract" || die "failed to extract zip: $zip"

    # Actions artifacts normally drop files at the zip root; tolerate a
    # single wrapper directory too.
    local root="$extract"
    if [[ ! -f "$root/build-info.txt" ]]; then
        local found
        found="$(find "$extract" -mindepth 2 -maxdepth 2 -name build-info.txt -print -quit)"
        [[ -n "$found" ]] || die "zip has no build-info.txt; is this a kernel-<profile>-<sha>.zip artifact?"
        root="$(dirname -- "$found")"
    fi
    local build_info="$root/build-info.txt"
    local sums="$root/sha256sums.txt"

    local zip_profile zip_krel zip_kname zip_lv
    zip_profile="$(info_field "$build_info" profile)"
    zip_krel="$(info_field "$build_info" kernel_release)"
    [[ -n "$zip_profile" ]] || die "build-info.txt has no profile field"
    [[ -n "$zip_krel" ]] || die "build-info.txt has no kernel_release field"
    profile_exists "$zip_profile" || die "zip profile '$zip_profile' is not defined in config/profiles"
    if [[ "$PROFILE_SET" == 1 && "$PROFILE" != "$zip_profile" ]]; then
        die "zip is profile '$zip_profile' but --profile '$PROFILE' was requested"
    fi
    profile_load "$zip_profile" || die "cannot load profile '$zip_profile'"
    PROFILE="$zip_profile"
    zip_kname="$(profile_kname "$zip_profile")"
    zip_lv="$(profile_localversion "$zip_profile")"
    KNAME="$zip_kname"
    LOCALVERSION="$zip_lv"
    [[ "$zip_krel" =~ ^[A-Za-z0-9._+-]+$ ]] || die "unsafe kernel release in build-info: $zip_krel"
    [[ "$zip_krel" == *"$zip_lv" ]] \
        || die "kernel release '$zip_krel' does not match profile '$zip_profile' localversion '$zip_lv'"

    local image="$root/vmlinuz-$zip_kname"
    local mods="$root/modules-$zip_kname.tar.zst"
    [[ -f "$build_info" && -f "$sums" && -f "$image" && -f "$mods" ]] \
        || die "zip is missing expected files for profile '$zip_profile' (need vmlinuz-$zip_kname, modules-$zip_kname.tar.zst, build-info.txt, sha256sums.txt)"

    # ---- verify checksums before touching /boot or /usr/lib/modules ----
    local -A seen=()
    local hash file
    while read -r hash file || [[ -n "$file" ]]; do
        [[ -z "$hash" && -z "$file" ]] && continue
        file="${file#\*}"
        case "$file" in
            ""|*/*|..|.*) die "unsafe sha256sums.txt entry: $file" ;;
        esac
        seen["$file"]=1
    done < "$sums"
    for file in build-info.txt "vmlinuz-$zip_kname" "modules-$zip_kname.tar.zst"; do
        [[ -n "${seen[$file]:-}" ]] || die "sha256sums.txt does not cover $file"
    done
    log "verifying artifact checksums"
    (cd "$root" && sha256sum -c --quiet sha256sums.txt) \
        || die "checksum verification failed for $zip"

    # ---- validate and stage modules -----------------------------------
    local mod_list
    mod_list="$(tar --zstd -tf "$mods")" || die "cannot list modules archive"
    while IFS= read -r entry || [[ -n "$entry" ]]; do
        case "$entry" in
            "" ) continue ;;
            /*|..|../*|*/../*|*/..) die "unsafe path in modules archive: $entry" ;;
        esac
    done <<<"$mod_list"
    grep -q "^lib/modules/$zip_krel/" <<<"$mod_list" \
        || die "modules archive does not contain lib/modules/$zip_krel/"

    install -d -m 0755 "$MODULES_DIR"
    ZIP_STAGE="$(mktemp -d "$MODULES_DIR/.x453ma-zip.XXXXXX")"
    log "staging modules for $zip_krel"
    tar --zstd --no-same-owner -xf "$mods" -C "$ZIP_STAGE" \
        || die "failed to extract modules archive"
    local staged="$ZIP_STAGE/lib/modules/$zip_krel"
    [[ -d "$staged" ]] || die "modules archive did not produce $staged"

    local target="$MODULES_DIR/$zip_krel"
    if [[ -e "$target" ]]; then
        ZIP_BACKUP="$MODULES_DIR/.x453ma-old-$zip_krel.$$"
        rm -rf -- "$ZIP_BACKUP"
        mv "$target" "$ZIP_BACKUP" || die "cannot move old modules aside"
    fi
    if ! mv "$staged" "$target"; then
        if [[ -n "$ZIP_BACKUP" && -e "$ZIP_BACKUP" ]]; then
            mv "$ZIP_BACKUP" "$target"
        fi
        die "failed to move staged modules into $target"
    fi
    rm -rf -- "$ZIP_STAGE"
    ZIP_STAGE=""
    if ! depmod -a "$zip_krel"; then
        rm -rf -- "$target"
        if [[ -n "$ZIP_BACKUP" && -e "$ZIP_BACKUP" ]]; then
            mv "$ZIP_BACKUP" "$target"
        fi
        die "depmod failed; restored previous modules"
    fi
    if [[ -n "$ZIP_BACKUP" && -e "$ZIP_BACKUP" ]]; then
        rm -rf -- "$ZIP_BACKUP"
        ZIP_BACKUP=""
    fi
    log "installed modules to $target"

    # ---- kernel + initramfs ------------------------------------------
    local vmlinuz="/boot/vmlinuz-$zip_kname"
    log "installing $vmlinuz"
    install -m 0644 "$image" "$vmlinuz"

    write_initramfs "$zip_kname" "$zip_krel"
    update_bootloader_and_print_entry "$zip_kname"
}

cmd_info() {
    local kver frag_out
    kver="$(cat "$BUILD/.kernelrelease" 2>/dev/null || kver_of || true)"
    echo "profile     : $PROFILE ($P_DESC)"
    echo "distribution: $DISTRO_NAME ($DISTRO_ID)"
    echo "modules dir : $MODULES_DIR"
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
    if [[ "$DISTRO_ID" == void ]]; then
        echo "ccache      : $( [[ "$USE_CCACHE" == yes ]] && echo "on (${CCACHE_DIR:-$HOME/.cache/ccache})" || echo 'off — sudo xbps-install -S ccache' )"
    else
        echo "ccache      : $( [[ "$USE_CCACHE" == yes ]] && echo "on (${CCACHE_DIR:-$HOME/.cache/ccache})" || echo 'off — sudo pacman -S ccache' )"
    fi
    echo "compiler    : $MAKE_CC ($(gcc --version 2>/dev/null | head -1))"
    echo "kernelrelease: ${kver:-<not built>}"
    echo "$INITRAMFS_TOOL : $(command -v "$INITRAMFS_TOOL" || echo '<not installed>')"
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
    install-zip) cmd_install_zip ;;
    both)     cmd_build; cmd_install ;;
    config)   cmd_config ;;
    verify)   "$PKG/scripts/verify-config.sh" --profile "$PROFILE" ;;
    info)     cmd_info ;;
    profiles) cmd_profiles ;;
    *)        usage >&2; die "unknown command: $CMD" ;;
esac
