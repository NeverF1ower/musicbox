#!/usr/bin/env bash
# Tsubasa 300.xx：版本校验、端口范围、peers 读写、Yamabiko 配置与加固通道接入码（离线）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/opt/musicbox-tsubasa" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/opt/musicbox-tslink"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME" "$MUSICBOX_TEST_TSL_HOME"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"

# --- 版本输出：300.xx 末尾多了 "; fec …"，旧格式也要接受，其他版本或架构一律拒绝
_ts_version_ok "tsubasa-tun $TS_VER (wire protocol 1; go1.27.3 linux/amd64; fec gfni512)" tsubasa-tun amd64 ||
    fail "300.xx -version format rejected"
_ts_version_ok "tsubasa-server $TS_VER (wire protocol 1; go1.27.3 linux/arm64)" tsubasa-server arm64 ||
    fail "older -version format rejected"
_ts_version_ok "tsubasa-tun 1.0.0-rc.2.5 (wire protocol 1; go1.27 linux/amd64)" tsubasa-tun amd64 &&
    fail "wrong release accepted"
_ts_version_ok "tsubasa-tun $TS_VER (wire protocol 1; go1.27.3 linux/arm64; fec neon)" tsubasa-tun amd64 &&
    fail "wrong architecture accepted"
_ts_version_ok "tsubasa-tun $TS_VER (wire protocol 2; go1.27.3 linux/amd64; fec gfni512)" tsubasa-tun amd64 &&
    fail "wire protocol 2 accepted"
pass "release version check accepts both -version formats and nothing else"

# --- 端口与范围
_ts_parse_ports 15300 && [[ "$TS_P1 $TS_P2" == "15300 15300" ]] || fail "single port"
_ts_parse_ports 15300-15363 && [[ "$TS_P1 $TS_P2" == "15300 15363" ]] || fail "64-port range"
_ts_parse_ports 15300-15364 && fail "65-port range accepted"
_ts_parse_ports 15310-15300 && fail "reversed range accepted"
_ts_parse_ports 015300 && fail "leading zero accepted"
[[ "$(_ts_listen_value 15300 15300)" == 15300 && "$(_ts_listen_value 15300 15303)" == 15300-15303 ]] || fail "listen value"
printf '%s\nlisten = ":15300-15303"\n' "$TS_MARK" >"$TS_CONF"
printf '%s\nlisten = ":15400"\n' "$TSL_MARK" >"$TSL_CONF"
[[ "$(_ts_listen_range)" == "15300 15303" && "$(_ts_port)" == 15300 ]] || fail "range parse"
_ts_reserved 15303 && _ts_reserved 15290 15300 && _ts_reserved 15400 || fail "reserved overlap"
_ts_reserved 15304 || _ts_reserved 15401 15500 && fail "reserved false positive"
printf 'listen = ":15300"\n' >"$TS_CONF"
[[ "$(_ts_listen_range)" == "15300 15300" ]] || fail "legacy single-port config"
rm -f "$TS_CONF" "$TSL_CONF"
pass "port ranges parse, and both Tsubasa instances reserve their ports"

# --- peers.toml
peers="$TEST_ROOT/peers.toml"
k1=$(printf 'a%.0s' {1..64}); k2=$(printf 'b%.0s' {1..64})
{ echo "# Managed by musicbox: tsubasa peers"; _ts_peer_block default "$k1" 10.233.53.2; _ts_peer_block friend-1 "$k2" 10.233.53.3; } >"$peers"
[[ "$(_ts_peer_get "$peers" friend-1 password)" == "$k2" && "$(_ts_peer_get "$peers" default ip)" == 10.233.53.2 ]] || fail "peer get"
[[ "$(_ts_peer_names "$peers" | paste -sd ' ' -)" == "default friend-1" ]] || fail "peer names"
[[ "$(_ts_peer_next_ip "$peers" 10.233.53)" == 10.233.53.4 ]] || fail "next ip"
_ts_peer_del "$peers" default || fail "peer del"
[[ -z "$(_ts_peer_get "$peers" default ip)" && "$(_ts_peer_get "$peers" friend-1 ip)" == 10.233.53.3 ]] || fail "del kept wrong section"
[[ "$(_ts_peer_next_ip "$peers" 10.233.53)" == 10.233.53.2 ]] || fail "freed address not reused"
[[ $(stat -c %a "$peers") == 600 ]] || fail "peers mode after delete"
for n in $(seq 4 66); do _ts_peer_block "c$n" "$k1" "10.233.53.$n"; done >>"$peers"
_ts_peer_next_ip "$peers" 10.233.53 >/dev/null && fail "65th client allowed"
_ts_valid_name friend-1 && ! _ts_valid_name Friend && ! _ts_valid_name -x && ! _ts_valid_name "a b" || fail "client names"
pass "peers file helpers read, allocate (≤64), and delete sections"

# --- Yamabiko 客户端配置
cfg=$(_ts_client_toml "$k1" "edge.example.org:35300" 10.233.53.2/24 true 3)
grep -qx 'paths = 3' <<<"$cfg" && grep -qx 'tun-addr = "10.233.53.2/24"' <<<"$cfg" &&
    grep -qx 'exits = \["musicbox=edge.example.org:35300"\]' <<<"$cfg" && grep -qx 'tcp = true' <<<"$cfg" ||
    fail "client toml"
pass "Yamabiko client config carries paths, /24 address and streams"

# --- 加固通道接入码
{
    printf '%s\n# musicbox-endpoint = %s\n' "$TSL_MARK" "203.0.113.9:15400"
    printf 'mode = "server"\nlisten = ":15400"\ntun = "mbtl0"\ntun-addr = "10.233.88.1/24"\npeers = "%s"\nfec = true\nobfs = true\n' "$TSL_PEERS"
} >"$TSL_CONF"
{ echo "# Managed by musicbox: tslink peers"; _ts_peer_block hk "$k2" 10.233.88.2; } >"$TSL_PEERS"
code=$(_tsl_code hk) || fail "code generation"
[[ "$code" =~ ^mbtl1:[A-Za-z0-9+/=]+$ ]] || fail "code charset"
decoded=$(printf '%s' "${code#mbtl1:}" | base64 -d)
grep -qx 'server=203.0.113.9:15400' <<<"$decoded" && grep -qx 'addr=10.233.88.2/24' <<<"$decoded" &&
    grep -qx 'peer=10.233.88.1' <<<"$decoded" && grep -qx "key=$k2" <<<"$decoded" && grep -qx 'fec=true' <<<"$decoded" ||
    fail "code content"
_tsl_code nobody >/dev/null && fail "code for unknown relay"
_tsl_valid_alias jp && _tsl_valid_alias a1234567890 && fail "11-char alias accepted (interface name limit)"
pass "join code round-trips landing endpoint, addresses, key and FEC"

echo "all Tsubasa / tslink tests passed"
