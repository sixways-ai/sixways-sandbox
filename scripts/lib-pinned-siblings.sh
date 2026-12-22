#!/usr/bin/env bash
# Purpose: shared helper for scripts/build-mcp-proxy.sh and scripts/build-probe.sh. The endpoint
#          workspace resolves ../sibling path deps, so a reproducible build must pin every sibling
#          repo as well as the endpoint commit, or its Cargo.lock drifts from the siblings' main.
# Usage:   source this file, then: pin_siblings <provenance-file> <endpoint-checkout> <checkout 0|1>
# Inputs:  `sibling.<repo>=<commit>` lines in the PROVENANCE file; siblings are the directories
#          next to the endpoint checkout (../<repo>), which is where cargo looks for them.
# Output:  returns non-zero (with an error on stderr) when a sibling is missing, unpinned, not at
#          its pinned commit, or has tracked changes. With checkout=1 (CI only) each sibling is
#          checked out at its pinned commit first, fetching the commit when needed.
# Sourced, not executed: it must not change shell options.

pin_siblings() {
  local prov="$1" src="$2" do_checkout="$3"
  local parent line name want have dir
  local -a pinned=()
  parent="$(dirname "${src}")"

  while IFS= read -r line; do
    name="${line#sibling.}"
    want="${name#*=}"
    name="${name%%=*}"
    if [[ ! "${name}" =~ ^[a-z0-9][a-z0-9-]*$ || ! "${want}" =~ ^[0-9a-f]{40}$ ]]; then
      echo "error: malformed sibling pin in ${prov}: ${line}" >&2
      return 1
    fi
    pinned+=("${name}")
    dir="${parent}/${name}"
    if [[ ! -d "${dir}/.git" && ! -f "${dir}/.git" ]]; then
      echo "error: pinned sibling ${name} is not checked out at ${dir}" >&2
      return 1
    fi
    if [[ "${do_checkout}" == "1" ]]; then
      if ! git -C "${dir}" checkout -q --detach "${want}" 2>/dev/null; then
        git -C "${dir}" fetch -q origin "${want}" && git -C "${dir}" checkout -q --detach "${want}" \
          || { echo "error: cannot check out ${name} at ${want} in ${dir}" >&2; return 1; }
      fi
    fi
    have="$(git -C "${dir}" rev-parse HEAD)"
    if [[ "${have}" != "${want}" ]]; then
      echo "error: sibling ${name} is at ${have}, PROVENANCE pins ${want}" >&2
      return 1
    fi
    if [[ -n "$(git -C "${dir}" status --porcelain --untracked-files=no)" ]]; then
      echo "error: sibling ${name} has uncommitted changes to tracked files" >&2
      return 1
    fi
  done < <(grep '^sibling\.' "${prov}")

  if [[ "${#pinned[@]}" -eq 0 ]]; then
    echo "error: ${prov} pins no sibling.<repo>=<commit> lines" >&2
    return 1
  fi

  # Every sibling the endpoint workspace references by path (>= 3 levels up from a crate dir)
  # must be pinned. Transitive siblings (for example es-monitor via process-sandbox) are pinned
  # by listing them too; cargo --locked fails loudly if one is missing altogether.
  local need missing=0
  while IFS= read -r need; do
    [[ -z "${need}" || "${need}" == "sixways-endpoint-dev" ]] && continue
    if [[ ! " ${pinned[*]} " == *" ${need} "* ]]; then
      echo "error: endpoint workspace references ../${need} but ${prov} has no sibling.${need}= pin" >&2
      missing=1
    fi
  done < <(git -C "${src}" grep -hoE '(\.\./){3}sixways-[a-z0-9-]+' HEAD -- '*Cargo.toml' | sed -E 's#^(\.\./)+##' | sort -u)
  [[ "${missing}" == "0" ]] || return 1
  return 0
}
