#!/usr/bin/env bash
# Purpose: run the pinned musl cargo builds of build-mcp-proxy.sh and build-probe.sh inside one
#          digest-pinned linux/amd64 Rust container, so the bytes do not depend on the build host.
# Usage:   source scripts/lib-builder.sh
#          builder_cargo_build <PROVENANCE> <endpoint-checkout> <rust arch> -- <cargo build args...>
#          Prints nothing on success; the binary lands under "$(builder_target_dir <endpoint-checkout>)".
#
# Why a container: the committed SHA256SUMS were cut on the macOS publish runner, and the same
# pinned source, rustc and features built on the linux-x86_64 runner give different bytes
# (measured 2026-11-25: every section from .text to .rodata differs, the linker comment differs,
# no host path is embedded). Cargo derives crate metadata, and so symbol hashes and link order,
# partly from the build host. Building in one fixed linux/amd64 image on every runner (native on
# strix, emulated on Apple silicon) makes both runners produce, and verify, the same binaries.
#
# PROVENANCE keys read here: builder=<image@sha256:...> (required), rustc=<version>.
#
# SIXWAYS_BUILDER_TIMEOUT (seconds, default 5100) bounds each build inside the container. A CI
# job timeout kills the docker client, not the container, so without this an emulated build that
# overruns its job keeps compiling on the runner for days (seen on the colima Macs, 2026-12).
set -uo pipefail

builder_target_dir() { # <endpoint-checkout>
  echo "${CARGO_TARGET_DIR:-$1/target}/sixways-builder"
}

builder_cargo_build() { # <PROVENANCE> <endpoint-checkout> <rust arch> -- <cargo args...>
  local prov="$1" src="$2" rarch="$3"
  shift 3
  [[ "${1:-}" == "--" ]] && shift
  local image rust parent name target
  image="$(sed -n 's/^builder=//p' "${prov}")"
  rust="$(sed -n 's/^rustc=//p' "${prov}")"
  if [[ ! "${image}" =~ @sha256:[0-9a-f]{64}$ ]]; then
    echo "error: ${prov} needs builder=<image>@sha256:<digest>" >&2
    return 1
  fi
  local deadline="${SIXWAYS_BUILDER_TIMEOUT:-5100}"
  if [[ ! "${deadline}" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: SIXWAYS_BUILDER_TIMEOUT must be a positive number of seconds" >&2
    return 1
  fi
  command -v docker >/dev/null 2>&1 || { echo "error: docker is required to build" >&2; return 1; }
  parent="$(cd "$(dirname "${src}")" && pwd)"
  name="$(basename "${src}")"
  target="$(builder_target_dir "${src}")"
  mkdir -p "${target}" || return 1
  # The registry cache is a named volume: it holds only crates.io downloads, which cargo
  # verifies against Cargo.lock checksums, so reusing it cannot change the output.
  docker run --rm --platform linux/amd64 \
    -v "${parent}:/siblings" \
    -v "${target}:/target" \
    -v sixways-builder-cargo-registry:/usr/local/cargo/registry \
    -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    -e RUST_WANT="${rust}" -e RARCH="${rarch}" -e SRC_NAME="${name}" \
    -e CARGO_TARGET_DIR=/target \
    -e CARGO_PROFILE_RELEASE_STRIP=symbols \
    -w "/siblings/${name}" \
    "${image}" \
    timeout -k 30 "${deadline}" bash -c '
      set -euo pipefail
      trap "chown -R \"\$HOST_UID:\$HOST_GID\" /target 2>/dev/null || true" EXIT
      have="$(rustc -V)"
      case "$have" in
        "rustc $RUST_WANT "*) ;;
        *) echo "error: builder image has $have, PROVENANCE pins rustc $RUST_WANT" >&2; exit 1 ;;
      esac
      rustup target add "$RARCH-unknown-linux-musl" >&2
      sysroot="$(rustc --print sysroot)"
      rustc_hash="$(rustc -vV | sed -n "s/^commit-hash: //p")"
      export RUSTFLAGS="-C linker=rust-lld --remap-path-prefix=/siblings=/siblings --remap-path-prefix=/siblings/$SRC_NAME=/src --remap-path-prefix=/usr/local/cargo=/cargo --remap-path-prefix=$sysroot=/rustc --remap-path-prefix=$sysroot/lib/rustlib/src/rust=/rustc/$rustc_hash"
      cargo build --release --locked --target "$RARCH-unknown-linux-musl" "$@"
    ' builder "$@"
}
