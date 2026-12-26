#!/usr/bin/env bash
set -uo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

export SONGBOX_SOURCE_ONLY=1
export SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality"
export MUSICBOX_SYSTEM_SCRIPT="$TEST_ROOT/usr/local/bin/musicbox.sh"
export SONGBOX_LEGACY_SYSTEM_SCRIPT="$TEST_ROOT/usr/local/bin/vless-server.sh"
export MUSICBOX_TEST_SONGBOX_SCRIPT="$TEST_ROOT/usr/local/bin/songbox.sh"
export MUSICBOX_TEST_BIN_DIR="$TEST_ROOT/usr/local/bin"
mkdir -p "$(dirname "$MUSICBOX_SYSTEM_SCRIPT")" "$SONGBOX_CFG_DIR"

# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"

[[ "$SCRIPT_NAME" == "musicbox" ]] || fail "SCRIPT_NAME is not musicbox"
[[ "$VERSION" == "0.3.10" ]] || fail "unexpected release version: $VERSION"
[[ "$SYSTEM_SCRIPT" == */musicbox.sh ]] || fail "canonical path is not musicbox.sh"
[[ "$LEGACY_SYSTEM_SCRIPT" == */vless-server.sh ]] || fail "legacy path was removed"
pass "canonical and legacy script identities are present"

urls=$(_script_source_urls)
[[ "$(printf '%s\n' "$urls" | sed -n '1p')" == *NeverF1ower/musicbox/main/musicbox.sh ]] ||
    fail "new repository is not the primary update source"
printf '%s\n' "$urls" | grep -q 'NeverF1ower/Songbox/main/musicbox.sh' ||
    fail "old repository name fallback is missing"
printf '%s\n' "$urls" | grep -q '/songbox.sh$' &&
    fail "updater must never fetch the songbox.sh migration stub"
pass "new and legacy update sources are both available"

# Simulate the first run after an old updater overwrites vless-server.sh.
printf '#!/usr/bin/env bash\n' >"$SYSTEM_SCRIPT"
printf '# old installed script\n' >"$LEGACY_SYSTEM_SCRIPT"
printf '#!/bin/bash\n# songbox v0.1.6\n' >"$MUSICBOX_TEST_SONGBOX_SCRIPT"
LINK_LOG="$TEST_ROOT/links.log"
ln() { printf '%s\n' "$*" >>"$LINK_LOG"; }
_install_script_links "$SYSTEM_SCRIPT" || fail "compatibility link installation failed"
[[ -f "${LEGACY_SYSTEM_SCRIPT}.pre-songbox.bak" ]] || fail "old installed script was not backed up"
grep -Fq -- "-sfn $SYSTEM_SCRIPT $LEGACY_SYSTEM_SCRIPT" "$LINK_LOG" || fail "legacy path link is missing"
grep -Fq -- "-sfn $SYSTEM_SCRIPT /usr/local/bin/vless" "$LINK_LOG" || fail "vless shortcut link is missing"
grep -Fq -- "-sfn $SYSTEM_SCRIPT $MUSICBOX_TEST_SONGBOX_SCRIPT" "$LINK_LOG" || fail "songbox.sh compatibility link is missing"
[[ -f "${MUSICBOX_TEST_SONGBOX_SCRIPT}.pre-musicbox.bak" ]] || fail "old songbox.sh was not backed up"
grep -Fq -- "-sfn $SYSTEM_SCRIPT $MUSICBOX_TEST_BIN_DIR/mb" "$LINK_LOG" || fail "mb shortcut link is missing"
pass "songbox installs migrate to musicbox with mb and vless shortcuts"

: >"$LINK_LOG"; printf '#!/bin/sh\n' >"$MUSICBOX_TEST_BIN_DIR/mb"
_install_script_links "$SYSTEM_SCRIPT" || fail "link installation failed with a foreign mb"
grep -Fq -- "$MUSICBOX_TEST_BIN_DIR/mb" "$LINK_LOG" && fail "a foreign mb program was overwritten"
pass "an unrelated mb program is left untouched"

stub="$ROOT_DIR/songbox.sh"
bash -n "$stub" || fail "migration stub has syntax errors"
grep -qx 'readonly SCRIPT_NAME="songbox"' "$stub" && grep -qx 'readonly AUTHOR="NeverF1ower"' "$stub" ||
    fail "old updaters would reject the migration stub"
stub_ver=$(grep -m1 '^readonly VERSION=' "$stub" | cut -d'"' -f2)
_version_ge "$stub_ver" "0.1.7" || fail "migration stub version must be newer than every songbox release"
pass "songbox.sh migration stub is accepted by v0.1.x updaters"

if grep -nE 'read[[:space:]]+-rp.*(API Token|Global API Key|Ali Key|Ali Secret|密码|PSK|UUID|分享链接|订阅链接)' \
        "$ROOT_DIR/musicbox.sh"; then
    fail "a sensitive prompt still uses visible terminal input"
fi
pass "sensitive prompts do not use visible read input"

for page in status.html docs.html portfolio.html; do
    [[ -s "$ROOT_DIR/assets/decoy-sites/$page" ]] || fail "missing decoy page: $page"
done
pass "repository-owned decoy pages are present"

echo "all naming and compatibility tests passed"
