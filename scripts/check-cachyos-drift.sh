#!/usr/bin/env bash
set -euo pipefail

# Report drift between packages/linux-cachyos-jetm/PKGBUILD and the upstream
# CachyOS/linux-cachyos PKGBUILD.
#
# nvchecker only tracks the source tarball's version, so a change upstream to
# the patch list, the pinned zfs input, the makedepends or the packaging
# functions would go unnoticed. This compares the declarative lines a fork must
# mirror plus the bodies of the _package* and _sign_modules functions, and
# leaves the deliberate tuning (HZ, tickrate, bbr, suffix, scheduler) out of
# scope.
#
# Five differences are deliberate and are kept out of the comparison:
#  - replaces=(linux-cachyos-lto[-headers]) and the matching provides, so those
#    lines (and an if-block left holding only them) are removed from both sides.
#  - The nvidia-580xx driver: this fork has no _build_nvidia_580xx option, so its
#    patch URLs, its _package function and its conflicts entry are removed from
#    both sides.
#  - The nvidia-open module: this fork does not build it, so its patch URLs, the
#    _nv_ver pin and its _package function are removed from both sides.
#  - The kernel-modules-hook optdepends entry, removed from both sides.
#  - _sign_modules, which this fork rewrites to strip without signing when
#    CONFIG_MODULE_SIG is off. Its local body is replaced by
#    scripts/cachyos-sign-modules.upstream, a copy of upstream's body as last
#    reviewed, so an upstream change to the function still reports as drift.
#    After porting or dismissing such a change, refresh the copy with
#    check-cachyos-drift.sh --print-sign-modules >scripts/cachyos-sign-modules.upstream
#
# Usage: check-cachyos-drift.sh [--print-sign-modules] [upstream-PKGBUILD-file]
# Exit: 0 in sync, 1 drift found, 2 could not compare.

print_sign_modules=0
if [[ "${1:-}" == "--print-sign-modules" ]]; then
  print_sign_modules=1
  shift
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
local_pkgbuild="$REPO_ROOT/packages/linux-cachyos-jetm/PKGBUILD"
sign_snapshot="$REPO_ROOT/scripts/cachyos-sign-modules.upstream"
upstream_url="https://raw.githubusercontent.com/CachyOS/linux-cachyos/master/linux-cachyos/PKGBUILD"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [[ -n "${1:-}" ]]; then
  cp "$1" "$work/upstream"
elif ! curl -fsSL "$upstream_url" -o "$work/upstream"; then
  echo "could not fetch $upstream_url" >&2
  exit 2
fi

# Comments and indentation are dropped so a reworded note is not drift.
normalize() {
  sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]*#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' \
    | grep -v '^$' || true
}

# Lines that must match upstream: fetched patch URLs, pinned inputs, the
# signing keys, and the build dependencies. Sorted, so order is not drift.
extract_lines() {
  # This fork saves its fetched patches as "<name>-${_major}.patch::<url>" so a
  # series bump cannot reuse the previous series' file; the url is what must
  # match upstream, so the local name is dropped before comparing.
  normalize <"$1" \
    | grep -v '/misc/nvidia-580xx/' \
    | grep -v '/misc/nvidia/' \
    | sed -E 's/"[A-Za-z0-9._-]+-\$\{_major\}\.patch::/"/' \
    | grep -E '^(_patchsource=|source\+=\(.*(_patchsource|zfs\.git)|"\$\{_patchsource\}|[0-9A-F]{40}$|(bc|binutils|cpio|gettext|glibc|libelf|libgcc|openssl|pahole|perl|python|rust|rust-bindgen|rust-src|tar|xxhash|xz|zlib|zstd|clang|llvm|lld)$)' \
    | sort -u || true
}

# Packaging function bodies, in file order: a reordered step is a behavior
# change, so this one is not sorted.
extract_functions() {
  perl -0777 -pe 's/if _is_lto_kernel; then\n\s*provides\+=\(linux-cachyos-lto[^\n]*\n\s*replaces=[^\n]*\n\s*fi\n//g; s/^\s*(provides\+=|replaces=)\(linux-cachyos-lto[^\n]*\n//mg; s/^_package-nvidia-580xx\(\) *\{.*?^\}\n//ms; s/^_package-nvidia-open\(\) *\{.*?^\}\n//ms; s/ "\$pkgbase-nvidia-580xx"//g; s/(\x27scx-scheds: [^\x27\n]*\x27)\n\s*"kernel-modules-hook:[^\n]*"\)/$1)/' "$1" \
    | awk '/^(_package[-a-z0-9]*|_sign_modules)\(\) *\{/ {p=1} p {print} /^}/ {p=0}' \
    | normalize
}

extract_lines "$work/upstream" >"$work/up.txt"
extract_lines "$local_pkgbuild" >"$work/local.txt"
extract_functions "$work/upstream" >"$work/up-fn.txt"
extract_functions "$local_pkgbuild" >"$work/local-fn.txt"

if ((print_sign_modules)); then
  # normalize strips indentation, so a nested "}" line is not the function's end;
  # the next function header is.
  awk '/^_sign_modules\(\) *\{/ {p=1; print; next} p && /^_[A-Za-z0-9_-]+\(\) *\{/ {exit} p {print}' "$work/up-fn.txt" >"$work/sign.txt"
  if [[ ! -s "$work/sign.txt" ]]; then
    echo "no _sign_modules in upstream - the PKGBUILD layout changed" >&2
    exit 2
  fi
  cat "$work/sign.txt"
  exit 0
fi

# Swap this fork's _sign_modules for the reviewed copy of upstream's, so the
# comparison asks whether upstream changed it, not whether the fork differs.
if [[ ! -s "$sign_snapshot" ]]; then
  echo "missing $sign_snapshot - create it with --print-sign-modules" >&2
  exit 2
fi
perl -0777 -i -pe 'BEGIN { open my $f, "<", shift or die "snapshot: $!"; $snap = <$f> } s/^_sign_modules\(\) *\{\n.*?(?=^_[A-Za-z0-9_-]+\(\) *\{|\z)/$snap/ms or die "no _sign_modules in the local functions\n"' \
  "$sign_snapshot" "$work/local-fn.txt" || {
  echo "could not apply the _sign_modules snapshot" >&2
  exit 2
}

# A side with nothing extracted means the layout changed, not that it is in sync.
for f in up local up-fn local-fn; do
  if [[ ! -s "$work/$f.txt" ]]; then
    echo "extracted no lines for $f - the PKGBUILD layout changed" >&2
    exit 2
  fi
done

rc=0
diff -u --label upstream --label local "$work/up.txt" "$work/local.txt" || rc=1
diff -u --label upstream-functions --label local-functions "$work/up-fn.txt" "$work/local-fn.txt" || rc=1

if [[ $rc -eq 0 ]]; then
  echo "linux-cachyos-jetm: in sync with upstream ($(wc -l <"$work/up.txt") tracked lines, $(wc -l <"$work/up-fn.txt") function lines)"
else
  echo "linux-cachyos-jetm: drift from upstream (- upstream only, + local only)" >&2
fi
exit "$rc"
