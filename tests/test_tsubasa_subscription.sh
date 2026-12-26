#!/usr/bin/env bash
# Tsubasa 本机入口写入 Clash 与两份 Surge 订阅：生成、移除、升级补齐、网关异常（离线）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"

_log() { :; }
get_ipv4() { echo 203.0.113.10; }
get_ipv6() { echo ""; }
get_ip_country() { echo JP; }
_cert_real_for() { return 1; }
_instance_addr() { echo "$2"; }
_node_label() { echo "JP-$1"; }
_ensure_sub_nginx_routes() { :; }
TUIC='{"port":443,"sni":"www.example.com","password":"pw","users":[{"name":"u1","secret":"11111111-1111-1111-1111-111111111111"}]}'
PROTOS=tuic
db_all_protocols() { [[ -z "$PROTOS" ]] || echo "$PROTOS"; }
db_instances() { [[ "$2" == tuic ]] && echo "$TUIC"; }

UNIT="$TEST_ROOT/tsubasa.service"
_ts_unit() { echo "$UNIT"; }
key=$(printf 'c%.0s' {1..64})
printf '%s\n' "$TS_MARK" >"$UNIT"
printf '%s\nmode = "server"\ntun-addr = "10.233.53.1/24"\nobfs = true\nfec = true\npeers = "%s"\n' "$TS_MARK" "$TS_PEERS" >"$TS_CONF"
_ts_peer_block default "$key" 10.233.53.2 >"$TS_PEERS"
_ts_client_toml "$key" 203.0.113.10:15300 10.233.53.2/24 true 2 >"$TS_HOME/yamabiko.toml"

generate_sub_files >/dev/null 2>&1 || fail "initial subscription"
D="$SONGBOX_CFG_DIR/subscription/$(cat "$SONGBOX_CFG_DIR/sub_uuid")"
grep -rq Tsubasa "$D" && fail "node added without opt-in"

_ts_sub_enable >/dev/null 2>&1 || fail "enable"
grep -qx '  - name: Tsubasa-Yamabiko-17891' "$D/clash.yaml" || fail "Clash node"
for f in surge.conf surge-vless.conf; do
    grep -qx 'Tsubasa-Yamabiko-17891 = socks5, 127.0.0.1, 17891, udp-relay=true' "$D/$f" || fail "$f node"
    grep -qx 'Proxy = select, JP-tuic, Tsubasa-Yamabiko-17891' "$D/$f" || fail "$f group order"
    [[ "$(sed -n '/^\[Rule\]/{n;p;}' "$D/$f")" == 'PROCESS-NAME,yamabiko,DIRECT' ]] || fail "$f loop guard must come first"
done
sed -n '/name: Auto/,/^rules/p' "$D/clash.yaml" | grep -q Tsubasa && fail "bridge joined the url-test group"
grep -rq "$key" "$D" && fail "tunnel key leaked into the subscriptions"
_subscription_files_current || fail "fresh files reported stale"
pass "Clash and both Surge profiles carry the bridge, manual only, without the key"

# v0.3.5 及以前：Clash 有入口而 Surge 没有
sed -i '/Tsubasa-Yamabiko-17891 = /d; s/, Tsubasa-Yamabiko-17891$//; /^PROCESS-NAME/d' "$D"/surge*.conf
_subscription_files_current && fail "old Surge files not detected"
ensure_subscription_files >/dev/null 2>&1
grep -q '^Tsubasa-Yamabiko-17891 = ' "$D/surge.conf" && grep -q '^Tsubasa-Yamabiko-17891 = ' "$D/surge-vless.conf" || fail "self-heal"
_subscription_files_current || fail "stale after self-heal"
pass "files written by older versions are completed once"

_ts_sub_enable 18891 >/dev/null 2>&1 || fail "port change"
grep -rq 17891 "$D" && fail "old port left behind"
grep -q '^Tsubasa-Yamabiko-18891 = socks5, 127.0.0.1, 18891,' "$D/surge.conf" || fail "new port"
_ts_sub_enable 80 >/dev/null 2>&1 && fail "privileged port accepted"

PROTOS=""; generate_sub_files >/dev/null 2>&1 || fail "gateway only"
grep -qx 'Proxy = select, Tsubasa-Yamabiko-18891' "$D/surge.conf" || fail "gateway-only group"
PROTOS=tuic

cp "$TS_HOME/yamabiko.toml" "$TEST_ROOT/keep"; echo broken >"$TS_HOME/yamabiko.toml"
generate_sub_files >/dev/null 2>&1 || fail "other protocols must refresh when the gateway is broken"
grep -rq Tsubasa "$D" && fail "broken gateway still published"
grep -q '^JP-tuic = ' "$D/surge.conf" || fail "other nodes lost"
cp "$TEST_ROOT/keep" "$TS_HOME/yamabiko.toml"

_ts_sub_enable >/dev/null 2>&1 && _ts_sub_disable >/dev/null 2>&1 || fail "disable"
grep -rq 'Tsubasa\|PROCESS-NAME' "$D" && fail "node left after removal"
_subscription_files_current || fail "stale after removal"
pass "port change, gateway-only, broken gateway and removal"
