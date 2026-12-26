#!/usr/bin/env bash
# OpenWrt 路由器客户端：接入码往返、输入校验、OpenClash 覆写模块与看门狗退避（离线）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
ROUTER="$ROOT_DIR/router/tsubasa-openwrt.sh"
sh -n "$ROUTER" || fail "router script syntax"

# --- musicbox 生成接入码
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME/clients/router"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
key=$(printf 'c%.0s' {1..64})
printf '%s\nfec = true\npeers = "%s"\n' "$TS_MARK" "$TS_PEERS" >"$TS_CONF"
_ts_peer_block router "$key" 10.233.53.3 >"$TS_PEERS"
_ts_client_toml "$key" "[2001:db8::1]:15300" 10.233.53.3/24 true 3 >"$TS_HOME/clients/router/yamabiko.toml"
_ts_router_code router >/dev/null && fail "code issued without an installed server"
fake_tun() { printf '#!/bin/sh\necho "tsubasa-tun %s (wire protocol %s; go1.27.5 linux/amd64; fec gfni512)"\n' "$1" "$2" >"$TS_HOME/tsubasa-tun"; chmod 755 "$TS_HOME/tsubasa-tun"; }
fake_tun 300.07 1; _ts_router_code router >/dev/null && fail "code issued for a server of the old protocol"
fake_tun 314.02 2
code=$(_ts_router_code router) || fail "code generation"
[[ "$code" == "mbrt2,[2001:db8::1]:15300,10.233.53.3/24,$key,true,3,314.02" ]] || fail "code content: $code"
_ts_router_code nobody >/dev/null && fail "code for unknown client"
_ts_peer_block router "${key/c/d}" 10.233.53.3 >"$TS_PEERS"
_ts_router_code router >/dev/null && fail "code issued although the key no longer matches the server"
[[ "$TS_ROUTER_URL" == */router/tsubasa-openwrt.sh ]] || fail "router script URL"
pass "join code carries endpoint, address, key, FEC and paths, and is refused for stale keys"

# --- 路由器脚本解析接入码、生成覆写模块、看门狗
R="$TEST_ROOT/router"; mkdir -p "$R"/{etc/init.d,etc/openclash/overwrite,etc/tsubasa-router,usr/lib/tsubasa-router,tmp,stub}
printf '#!/bin/sh\nexit 0\n' >"$R/stub/uci"; cp "$R/stub/uci" "$R/stub/logger"
printf '#!/bin/sh\n# config_overwrite\n' >"$R/etc/init.d/openclash"
printf '#!/bin/sh\nexit 0\n' >"$R/usr/lib/tsubasa-router/yamabiko"
printf '#!/bin/sh\n# Managed by musicbox: tsubasa-router\n[ "$1" != restart ] || echo r >>"%s/restarts"\nexit 0\n' "$R" >"$R/etc/init.d/tsubasa-router"
chmod 755 "$R"/stub/* "$R"/etc/init.d/* "$R/usr/lib/tsubasa-router/yamabiko"
cat >"$TEST_ROOT/router_test.sh" <<'IN'
TR_TEST_SOURCE=1; TR_TEST_ROOT="$1"; code="$2"; script="$3"
. "$script"
die() { echo "not ok - $*" >&2; exit 1; }
parse_code "$code" || die "valid code refused"
[ "$C_SERVER" = "[2001:db8::1]:15300" ] && [ "$C_ADDR" = 10.233.53.3/24 ] && [ "$C_PATHS" = 3 ] && [ "$C_VER" = 314.02 ] || die "parsed fields"
for bad in "" x "mbrt2,a:1" "$(echo "$code" | sed "s/^mbrt2/mbrt1/;s/,314.02$//")" "$(echo "$code" | sed "s/314.02$/300.07/")" "$code,extra" "$(echo "$code" | sed 's/,true,/,yes,/')" \
    "$(echo "$code" | sed 's/:15300/:70000/')" "$(echo "$code" | sed 's/2001:db8::1/$(id)/')" \
    "$(echo "$code" | sed 's/,3,314/,9,314/')" "$(echo "$code" | sed 's/cccc,/ccc,/')"; do
    parse_code "$bad" 2>/dev/null && die "bad code accepted: $bad"
done
parse_code "$(echo "$code" | sed 's/\[2001:db8::1\]/vps.example.org/')" || die "domain endpoint refused"
write_conf "$CONF" 17891; printf 'port=17891\n' >"$SETTINGS"
grep -qx 'socks-listen = "127.0.0.1:17891"' "$CONF" || die "SOCKS must listen on loopback only"
[ "$(conf_domain)" = vps.example.org ] || die "domain detection"
do_openclash "It's 组" </dev/null 2>/dev/null
grep -qx "    name: 'It''s 组'" "$OC_MOD" || die "group name quoting"
grep -qx "    - 'vps.example.org'" "$OC_MOD" || die "fake-ip exclusion"
do_openclash "" </dev/null 2>/dev/null; grep -qx '    type: select' "$OC_MOD" || die "default group match"
echo mine >"$OC_MOD"; do_openclash "" </dev/null 2>/dev/null && die "foreign module overwritten"
[ "$(cat "$OC_MOD")" = mine ] || die "foreign module changed"
probe() { return 1; }
i=0; while [ $i -lt 21 ]; do do_watchdog; i=$((i + 1)); done
[ "$(wc -l <"$TR_TEST_ROOT/restarts")" -eq 3 ] || die "backoff: expected restarts after 3, 6 and 12 failures"
: >"$ETC/stopped"; do_watchdog; [ "$(cat "$STATE")" = "0 24" ] || die "watchdog ran while stopped"
rm "$ETC/stopped"; probe() { return 0; }; do_watchdog; [ ! -f "$STATE" ] || die "state kept after recovery"
IN
PATH="$R/stub:$PATH" sh "$TEST_ROOT/router_test.sh" "$R" "$code" "$ROUTER" || exit 1
pass "router script parses codes strictly, writes the OpenClash module safely, and backs off restarts"
echo "all router client tests passed"
