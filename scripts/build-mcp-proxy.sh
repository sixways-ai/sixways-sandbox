#!/usr/bin/env bash
# Purpose: build the static musl `sixways-mcp-proxy` that base/Dockerfile bakes into every
#          CLI sandbox image (/usr/local/bin/sixways-mcp-proxy) and verify it against the
#          committed pins. Every image build path (publish workflow, CI, build.sh) runs this first.
# Usage:   scripts/build-mcp-proxy.sh [--checkout] [--update] <endpoint-checkout>
#            (default)   the checkout must already be at `source_commit`; build, then fail
#                        unless both binaries match common/mcp-proxy/SHA256SUMS
#            --checkout  CI only: check the pinned commit out in <endpoint-checkout> and every
#                        pinned sibling (../<repo>, PROVENANCE sibling.<repo>=<commit>) first
#                        (fetching commits if needed). Never use on a checkout you work in.
#            --update    maintainers: rewrite SHA256SUMS from the build instead of verifying
# Inputs:  common/mcp-proxy/PROVENANCE (source_commit, sibling.<repo> pins, rustc, builder),
#          a sixways-endpoint-dev checkout with its ../sibling path-dep repos, and docker (the
#          build runs in the digest-pinned linux/amd64 `builder` image, see lib-builder.sh). The proxy is built --no-default-features (stdio MCP servers only), plus
#          --features governance when the pinned endpoint has it, so rust-lld links it
#          statically and no C toolchain is needed.
# Output:  common/mcp-proxy/sixways-mcp-proxy-linux-{amd64,arm64} (gitignored; the Dockerfile
#          re-verifies them against SHA256SUMS). Exit non-zero on any mismatch; the binaries
#          are deleted when they do not match.
# The build runs in one pinned container on every host and remaps the checkout, CARGO_HOME and
# the rust sysroot, so the checksums depend neither on who builds nor on the build host's OS.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-pinned-siblings.sh
source "${here}/lib-pinned-siblings.sh"
# shellcheck source=scripts/lib-builder.sh
source "${here}/lib-builder.sh"
root="$(cd "${here}/.." && pwd)"
dest="${root}/common/mcp-proxy"
do_checkout=0
update=0
src=""
for a in "$@"; do
  case "$a" in
    --checkout) do_checkout=1 ;;
    --update) update=1 ;;
    -*) echo "unknown option: $a" >&2; exit 2 ;;
    *) src="$a" ;;
  esac
done
[[ -n "${src}" && -d "${src}/.git" || -f "${src}/.git" ]] || {
  echo "usage: $0 [--checkout] [--update] <sixways-endpoint-dev checkout>" >&2
  exit 2
}
src="$(cd "${src}" && pwd)"

want="$(sed -n 's/^source_commit=//p' "${dest}/PROVENANCE")"
rust="$(sed -n 's/^rustc=//p' "${dest}/PROVENANCE")"
[[ -n "${want}" && -n "${rust}" ]] || { echo "error: PROVENANCE needs source_commit and rustc" >&2; exit 1; }

if [[ "${do_checkout}" == "1" ]]; then
  if ! git -C "${src}" checkout -q --detach "${want}" 2>/dev/null; then
    git -C "${src}" fetch -q origin "${want}" && git -C "${src}" checkout -q --detach "${want}" \
      || { echo "error: cannot check out ${want} in ${src}" >&2; exit 1; }
  fi
fi
have="$(git -C "${src}" rev-parse HEAD)"
if [[ "${have}" != "${want}" ]]; then
  echo "error: ${src} is at ${have}, PROVENANCE pins ${want}" >&2
  exit 1
fi
if [[ -n "$(git -C "${src}" status --porcelain --untracked-files=no)" ]]; then
  echo "error: ${src} has uncommitted changes to tracked files" >&2
  exit 1
fi

# The siblings next to the endpoint checkout are pinned too (sibling.<repo>=<commit> in PROVENANCE);
# --checkout moves them to those commits, and any missing or unpinned sibling fails here.
pin_siblings "${dest}/PROVENANCE" "${src}" "${do_checkout}" || exit 1

target_dir="$(builder_target_dir "${src}")"

# Since endpoint decision 149 the proxy program is closed source
# (sixways-mcp-governance/proxy) and the endpoint's sixways-mcp-proxy is a shell
# that links it through its `governance` feature; without that feature the
# binary only reports that the proxy is not in the build. Enable it whenever the
# pinned endpoint commit declares it, so older pins keep building unchanged.
features=()
if grep -Eq '^governance[[:space:]]*=' "${src}/crates/sixways-mcp-proxy/Cargo.toml"; then
  features=(--features governance)
fi
# The closed proxy is compiled from the sibling checkout next to the endpoint; the builder
# mounts that parent directory, so the sibling sources are in the build too.

rm -f "${dest}"/sixways-mcp-proxy-linux-*
build() { # <rust arch> <docker arch>
  local rarch="$1" darch="$2"
  builder_cargo_build "${dest}/PROVENANCE" "${src}" "${rarch}" -- \
    -p sixways-mcp-proxy --no-default-features ${features[@]+"${features[@]}"} \
    || { echo "error: build for ${rarch} failed" >&2; exit 1; }
  install -m 0755 "${target_dir}/${rarch}-unknown-linux-musl/release/sixways-mcp-proxy" \
    "${dest}/sixways-mcp-proxy-linux-${darch}"
}
build x86_64 amd64 || exit 1
build aarch64 arm64 || exit 1

if [[ "${update}" == "1" ]]; then
  ( cd "${dest}" && shasum -a 256 sixways-mcp-proxy-linux-amd64 sixways-mcp-proxy-linux-arm64 ) > "${dest}/SHA256SUMS" || exit 1
  cat "${dest}/SHA256SUMS"
  exit 0
fi
if ( cd "${dest}" && shasum -a 256 -c SHA256SUMS ); then
  echo "ok: build matches the committed SHA256SUMS (source ${want}, rustc ${rust})"
  exit 0
fi
rm -f "${dest}"/sixways-mcp-proxy-linux-*
echo "error: build does not match common/mcp-proxy/SHA256SUMS; binaries removed" >&2
exit 1
