#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Populate KaiT2en's kernel source cache from a pre-downloaded .src.rpm
# or an already-unpacked kernel source directory.

set -Eeuo pipefail

KERNEL_SOURCE_CACHE="${KERNEL_SOURCE_CACHE:-/var/cache/kait2en/kernel-source}"
MODULES_ROOT="${MODULES_ROOT:-/usr/lib/modules}"
IMPORT_SKIP_ROOT_CHECK="${IMPORT_SKIP_ROOT_CHECK:-0}"

info() {
	printf '[kait2en-import] %s\n' "$*"
}

warn() {
	printf '[kait2en-import] warning: %s\n' "$*" >&2
}

fail() {
	printf '[kait2en-import] error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: sudo import-kernel-source.sh [--force] <SRPM_OR_DIR> [KERNEL_RELEASE]

Populate KaiT2en's kernel source cache (/var/cache/kait2en/kernel-source/<kver>)
from a pre-downloaded Fedora kernel .src.rpm or an unpacked/cached kernel source
directory copied from another machine, so KaiT2en updates skip kojipkgs.

Arguments:
  SRPM_OR_DIR      Path to kernel-*.src.rpm, a /var/cache/kait2en/kernel-source/<kver>
                   directory (containing linux/), or an unpacked kernel source tree.
  KERNEL_RELEASE   Target kernel release (e.g. 7.2.11-300.fc45.x86_64).
                   Auto-detected from installed kernel-core packages for .src.rpm,
                   or defaults to $(uname -r) for directories.

Options:
  -f, --force      Overwrite an existing cache entry and bypass kernel-version or
                   module-directory mismatch checks.
  -h, --help       Show this help message and exit.

Examples:
  sudo ./import-kernel-source.sh ~/Downloads/kernel-7.2.11-300.fc45.src.rpm
  sudo ./import-kernel-source.sh /mnt/usb/kernel-source/7.2.11-300.fc45.x86_64 7.2.11-300.fc45.x86_64
EOF
}

resolve_abs_path() {
	local target=$1
	if command -v realpath >/dev/null 2>&1; then
		realpath "$target"
	elif [[ -d "$target" ]]; then
		(cd -- "$target" && pwd -P)
	else
		local dir=${target%/*}
		local base=${target##*/}
		if [[ "$dir" == "$target" ]]; then
			printf '%s/%s\n' "$(pwd -P)" "$base"
		else
			printf '%s/%s\n' "$(cd -- "$dir" && pwd -P)" "$base"
		fi
	fi
}

require_commands() {
	local cmd
	for cmd in "$@"; do
		command -v "$cmd" >/dev/null 2>&1 || fail "missing required command: $cmd"
	done
}

FORCE=0
POSITIONAL=()
while (( $# > 0 )); do
	case "$1" in
		-f | --force)
			FORCE=1
			shift
			;;
		-h | --help)
			usage
			exit 0
			;;
		--)
			shift
			while (( $# > 0 )); do
				POSITIONAL+=("$1")
				shift
			done
			;;
		-*)
			usage >&2
			fail "unknown option: $1"
			;;
		*)
			POSITIONAL+=("$1")
			shift
			;;
	esac
done

if (( ${#POSITIONAL[@]} < 1 || ${#POSITIONAL[@]} > 2 )); then
	usage >&2
	exit 2
fi

if [[ "$IMPORT_SKIP_ROOT_CHECK" != "1" && ${EUID:-$(id -u)} -ne 0 ]]; then
	fail "this script must be run with sudo (writes to $KERNEL_SOURCE_CACHE)"
fi

RAW_INPUT=${POSITIONAL[0]}
KVER_ARG=${POSITIONAL[1]:-}

[[ -e "$RAW_INPUT" ]] || fail "input path does not exist: $RAW_INPUT"
INPUT=$(resolve_abs_path "$RAW_INPUT")

MODE=""
SRC_TREE=""
if [[ -f "$INPUT" ]]; then
	case "$INPUT" in
		*.src.rpm | *.rpm)
			MODE=srpm
			;;
		*)
			fail "expected a .src.rpm file or a kernel source directory, got: $INPUT"
			;;
	esac
elif [[ -d "$INPUT" ]]; then
	if [[ -f "$INPUT/linux/Makefile" && -f "$INPUT/linux/init/main.c" ]]; then
		MODE=dir
		SRC_TREE="$INPUT/linux"
	elif [[ -f "$INPUT/Makefile" && -f "$INPUT/init/main.c" ]]; then
		MODE=dir
		SRC_TREE="$INPUT"
	else
		fail "directory must be a kernel-source pool entry (containing linux/) or an unpacked kernel source tree: $INPUT"
	fi
else
	fail "input must be a .src.rpm file or a directory: $INPUT"
fi

detect_kver_for_srpm() {
	local srpm_path=$1
	local srpm_name running_kver running_srpm installed_list=""
	local matches=() line pkg_kver pkg_srpm

	if ! command -v rpm >/dev/null 2>&1; then
		uname -r
		return 0
	fi

	srpm_name=$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.src.rpm\n' "$srpm_path" 2>/dev/null) ||
		srpm_name=${srpm_path##*/}

	running_kver=$(uname -r)
	if running_srpm=$(rpm -q --qf '%{SOURCERPM}\n' "kernel-core-$running_kver" 2>/dev/null) &&
		[[ "$running_srpm" == "$srpm_name" ]]; then
		printf '%s\n' "$running_kver"
		return 0
	fi

	installed_list=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\t%{SOURCERPM}\n' kernel-core 2>/dev/null || true)
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		pkg_kver=${line%%$'\t'*}
		pkg_srpm=${line#*$'\t'}
		if [[ "$pkg_srpm" == "$srpm_name" && -d "$MODULES_ROOT/$pkg_kver" ]]; then
			matches+=("$pkg_kver")
		fi
	done <<<"$installed_list"

	if (( ${#matches[@]} == 1 )); then
		info "auto-detected kernel release ${matches[0]} matching $srpm_name" >&2
		printf '%s\n' "${matches[0]}"
		return 0
	elif (( ${#matches[@]} > 1 )); then
		fail "multiple installed kernels match $srpm_name (${matches[*]}); pass KERNEL_RELEASE explicitly"
	fi

	if (( FORCE )); then
		warn "no installed kernel-core package matches $srpm_name; falling back to $running_kver due to --force"
		printf '%s\n' "$running_kver"
		return 0
	fi

	{
		printf '[kait2en-import] error: no installed kernel-core package matches %s\n' "$srpm_name"
		if [[ -n "$installed_list" ]]; then
			printf 'Installed kernel-core packages:\n'
			while IFS= read -r line; do
				[[ -n "$line" ]] || continue
				printf '  %s -> %s\n' "${line%%$'\t'*}" "${line#*$'\t'}"
			done <<<"$installed_list"
		fi
	} >&2
	exit 1
}

if [[ -n "$KVER_ARG" ]]; then
	KVER=$KVER_ARG
	if [[ "$MODE" == srpm ]] && command -v rpm >/dev/null 2>&1; then
		if expected_srpm=$(rpm -q --qf '%{SOURCERPM}\n' "kernel-core-$KVER" 2>/dev/null); then
			provided_srpm=$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.src.rpm\n' "$INPUT" 2>/dev/null) ||
				provided_srpm=${INPUT##*/}
			if [[ "$expected_srpm" != "$provided_srpm" && $FORCE -eq 0 ]]; then
				fail "SRPM mismatch for $KVER: expected $expected_srpm, got $provided_srpm (use --force to override)"
			fi
		fi
	fi
else
	if [[ "$MODE" == srpm ]]; then
		KVER=$(detect_kver_for_srpm "$INPUT")
	else
		KVER=$(uname -r)
	fi
fi

if [[ ! -d "$MODULES_ROOT/$KVER" && $FORCE -eq 0 ]]; then
	fail "$MODULES_ROOT/$KVER does not exist; KaiT2en's prune_kernel_sources() deletes cache entries without a matching modules directory (use --force to override)"
fi

POOL="$KERNEL_SOURCE_CACHE/$KVER"
if [[ -f "$POOL/.complete" && -d "$POOL/linux" && $FORCE -eq 0 ]]; then
	info "kernel source for $KVER is already cached at $POOL/linux (pass --force to overwrite)"
	exit 0
fi

mkdir -p "$KERNEL_SOURCE_CACHE"
STAGING="$POOL.partial.$$"
cleanup() {
	if [[ -n "${STAGING:-}" && -e "$STAGING" ]]; then
		rm -rf "$STAGING"
	fi
}
trap cleanup EXIT

rm -rf "$STAGING"

if [[ "$MODE" == srpm ]]; then
	require_commands cpio git rpm2cpio tar xz
	mkdir -p "$STAGING/srpm" "$STAGING/unpacked"

	info "unpacking ${INPUT##*/} into staging area"
	(cd "$STAGING/srpm" && rpm2cpio "$INPUT" | cpio -idm --quiet)

	tarball=$(find "$STAGING/srpm" -maxdepth 1 -type f -name 'linux-*.tar.xz' -print -quit)
	redhat_patch=$(find "$STAGING/srpm" -maxdepth 1 -type f -name 'patch-*-redhat.patch' -print -quit)
	if [[ -z "$tarball" || -z "$redhat_patch" ]]; then
		fail "$INPUT lacks the upstream linux-*.tar.xz tarball or patch-*-redhat.patch"
	fi

	info "extracting ${tarball##*/} and applying Fedora kernel patch"
	tar -xf "$tarball" -C "$STAGING/unpacked"
	tree=$(find "$STAGING/unpacked" -mindepth 1 -maxdepth 1 -type d -print -quit)
	[[ -n "$tree" ]] || fail "extracted tarball did not contain a top-level kernel source directory"

	GIT_CEILING_DIRECTORIES="$STAGING/unpacked" git -C "$tree" apply "$redhat_patch"
	mv "$tree" "$STAGING/linux"
	rm -rf "$STAGING/srpm" "$STAGING/unpacked"
else
	mkdir -p "$STAGING"
	info "copying kernel source tree from $SRC_TREE"
	cp -a "$SRC_TREE" "$STAGING/linux"
fi

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
	chown -R root:root "$STAGING"
fi

touch "$STAGING/.complete"
rm -rf "$POOL"
mv "$STAGING" "$POOL"
STAGING=""

info "cached kernel source for $KVER at $POOL/linux"
info "you can now run kait2en-update, update-modules, or install.sh without downloading from kojipkgs"
