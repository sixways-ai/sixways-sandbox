#!/usr/bin/env bash
# Purpose: replace vulnerable npm-bundled dependencies until npm ships fixes.
# Usage: patch-npm-deps.sh during a sandbox image build, after installing npm.
set -euo pipefail

patch_root="$(mktemp -d /tmp/sixways-npm-security.XXXXXX)"
trap 'rm -rf "$patch_root"' EXIT

# Installing into npm itself resolves unpublished development workspaces.
# Use an empty prefix and disable lifecycle scripts, then copy only the
# reviewed packages and their runtime dependencies into the bundled tree.
npm install --prefix "$patch_root" --cache "$patch_root/cache" \
    --omit=dev --ignore-scripts --no-save --package-lock=false --no-audit --no-fund \
    brace-expansion@5.0.11 ip-address@10.3.1 tar@7.5.21 undici@6.29.1

for package in @isaacs/fs-minipass balanced-match brace-expansion chownr \
    ip-address minipass minizlib tar undici yallist; do
    destination="/usr/lib/node_modules/npm/node_modules/$package"
    test -f "$patch_root/node_modules/$package/package.json"
    rm -rf "$destination"
    mkdir -p "$(dirname "$destination")"
    cp -a "$patch_root/node_modules/$package" "$destination"
done

# promzard 4.0.0 (used by `npm init`) pastes context property names into code it then
# evaluates (CVE-2026-127109), and 4.0.0 is the newest release. Refuse names that are not
# plain identifiers. Fails the build if the vulnerable line is gone, so this block and the
# scan exceptions for the CVE get removed once npm bundles a fixed promzard.
node - /usr/lib/node_modules/npm/node_modules/promzard/lib/index.js <<'JS'
const fs = require('node:fs')
const file = process.argv[2]
const source = fs.readFileSync(file, 'utf8')
const vulnerable = "const body = `(function(${Object.keys(this.#ctx).join(', ')}) {"
if (source.split(vulnerable).length !== 2) {
  throw new Error(`${file}: vulnerable line not found; review the CVE-2026-127109 patch`)
}
const guard = `if (Object.keys(this.#ctx).some((key) => !/^[A-Za-z_$][\\w$]*$/.test(key))) {
      throw new TypeError('promzard: context property names must be identifiers')
    }
    `
fs.writeFileSync(file, source.replace(vulnerable, () => guard + vulnerable))
JS

npm --version
