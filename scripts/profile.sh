# shellcheck shell=bash
# profile.sh — profile metadata and fragment-stack resolution.
# Sourced by x453ma-kernel.sh, verify-config.sh and custom-profile.sh.

PROFILE_PKG="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILES_DIR="${PROFILES_DIR:-$PROFILE_PKG/config/profiles}"

profile_valid_id() {
	[[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]]
}

profile_exists() {
	profile_valid_id "$1" && [[ -f "$PROFILES_DIR/$1.conf" ]]
}

profile_ids() {
	local f
	for f in "$PROFILES_DIR"/*.conf; do
		[[ -f "$f" ]] || continue
		f="${f##*/}"
		printf '%s\n' "${f%.conf}"
	done | sort
}

profile_field() { # profile_field <file> <KEY>
	sed -n "s/^$2=//p" "$1" | head -1 | sed 's/^"\(.*\)"$/\1/'
}

# Sets P_ID, P_DESC, P_FRAGMENT (relative path, possibly empty).
profile_load() {
	local id="$1" file key val
	profile_exists "$id" || return 1
	file="$PROFILES_DIR/$id.conf"
	P_ID="$id"
	P_DESC="$(profile_field "$file" DESC)"
	P_FRAGMENT="$(profile_field "$file" FRAGMENT)"
	while IFS='=' read -r key val; do
		[[ -z "$key" || "$key" == \#* ]] && continue
		case "$key" in
			NAME) [[ "$val" == "$id" ]] || return 1 ;;
			DESC|FRAGMENT) ;;
			*) return 1 ;;
		esac
	done < "$file"
}

profile_kname() { # kernel / boot file suffix
	case "$1" in
		full)   printf 'x453ma\n' ;;
		no-bat) printf 'x453ma-nobat\n' ;;
		*)      printf 'x453ma-%s\n' "$1" ;;
	esac
}

profile_localversion() {
	printf -- '-%s\n' "$(profile_kname "$1")"
}

profile_snapshot() {
	printf '%s/config/%s.config\n' "$PROFILE_PKG" "$(profile_kname "$1")"
}

profile_overlay() {
	profile_load "$1" || return 1
	[[ -n "$P_FRAGMENT" ]] || return 0
	printf '%s/%s\n' "$PROFILE_PKG" "$P_FRAGMENT"
}

# Prints the ordered fragment stack for a profile, one absolute path per line.
profile_fragments() {
	local id="$1" frag
	profile_load "$id" || return 1
	printf '%s/config/x453ma.fragment\n' "$PROFILE_PKG"
	[[ -f "$PROFILE_PKG/config/build-speed.fragment" ]] \
		&& printf '%s/config/build-speed.fragment\n' "$PROFILE_PKG"
	if [[ -n "${OVERLAY_FRAGMENT:-}" ]]; then
		[[ -f "$OVERLAY_FRAGMENT" ]] || return 1
		printf '%s\n' "$OVERLAY_FRAGMENT"
	elif [[ -n "$P_FRAGMENT" ]]; then
		frag="$PROFILE_PKG/$P_FRAGMENT"
		[[ -f "$frag" ]] || return 1
		printf '%s\n' "$frag"
	fi
	if [[ -n "${KERNEL_FRAGMENT:-}" ]]; then
		[[ -f "$KERNEL_FRAGMENT" ]] || return 1
		printf '%s\n' "$KERNEL_FRAGMENT"
	fi
}
