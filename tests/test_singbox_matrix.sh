#!/usr/bin/env bash
# 全协议矩阵：所有 Sing-box 入站 + 链式出站 + 分流规则一起交给真实内核校验，
# 并要求没有弃用告警（提前发现下个大版本会删除的字段）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

SB="${SONGBOX_TEST_SB_BIN:-}"
[[ -x "$SB" ]] || fail "set SONGBOX_TEST_SB_BIN to an executable sing-box binary"
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" SONGBOX_SB_BIN="$SB"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
_log() { :; }; _has_ipv6() { return 1; }; _can_dual_stack() { return 1; }

init_db >/dev/null || fail "database initialization failed"
gen_self_cert example.com >/dev/null 2>&1 || fail "self-signed certificate failed"
U=11111111-1111-1111-1111-111111111111
PK=$("$SB" generate reality-keypair | awk '/PrivateKey/{print $2}')
PSK=$(openssl rand -base64 16)
reg() { register_protocol "$1" "$2" >/dev/null || fail "register $1"; }
reg vless-reality  "{\"port\":443,\"uuid\":\"$U\",\"sni\":\"www.microsoft.com\",\"private_key\":\"$PK\",\"short_id\":\"abcd\"}"
reg vless-vision   "{\"port\":8443,\"uuid\":\"$U\",\"sni\":\"example.com\"}"
reg vless-ws       "{\"port\":2083,\"uuid\":\"$U\",\"sni\":\"example.com\",\"path\":\"/vl\"}"
reg vless-ws-notls "{\"port\":8080,\"uuid\":\"$U\",\"path\":\"/cf\",\"host\":\"cf.example.com\"}"
reg vmess-ws       "{\"port\":2087,\"uuid\":\"$U\",\"sni\":\"example.com\",\"path\":\"/vm\"}"
reg trojan         "{\"port\":2096,\"password\":\"t\",\"sni\":\"example.com\"}"
reg trojan-ws      "{\"port\":2053,\"password\":\"t\",\"sni\":\"example.com\",\"path\":\"/tr\"}"
reg hy2            "{\"port\":4443,\"password\":\"h\",\"sni\":\"example.com\"}"
reg tuic           "{\"port\":4444,\"uuid\":\"$U\",\"password\":\"p\",\"sni\":\"example.com\"}"
reg anytls         "{\"port\":4445,\"password\":\"a\",\"sni\":\"example.com\",\"tcp_fast_open\":\"1\"}"
reg ss2022         "{\"port\":4446,\"method\":\"2022-blake3-aes-128-gcm\",\"password\":\"$PSK\"}"
reg ss-legacy      "{\"port\":4447,\"method\":\"aes-256-gcm\",\"password\":\"s\"}"
reg socks          "{\"port\":1080,\"auth_mode\":\"password\",\"username\":\"a\",\"password\":\"b\"}"
reg naive          "{\"port\":4448,\"username\":\"n\",\"password\":\"p\",\"domain\":\"example.com\"}"
reg ss2022-shadowtls "{\"port\":4449,\"method\":\"2022-blake3-aes-128-gcm\",\"password\":\"$PSK\",\"stls_password\":\"st\",\"sni\":\"www.microsoft.com\",\"backend_port\":34449}"
_db_apply '
  .chain_proxy.nodes = [{name:"up", type:"socks", server:"proxy.example.com", port:1081, username:"c", password:"d"}]
  | .routing_rules = [
      {id:"r1", type:"domain", outbound:"chain:up", match:"example.com", ip_version:"as_is"},
      {id:"r2", type:"domain", outbound:"direct", match:"example.net", ip_version:"prefer_ipv6"},
      {id:"r3", type:"restrict-bt", outbound:"block", match:"", ip_version:"as_is"}]' >/dev/null

OUT="$TEST_ROOT/sb.json"
generate_singbox_config "$OUT" >/dev/null 2>&1 || fail "config generation failed"
[[ "$(jq '.inbounds | length' "$OUT")" == "16" ]] || fail "expected 16 inbounds"
out=$("$SB" check -c "$OUT" 2>&1) || fail "sing-box rejected the config: $out"
if grep -qi 'deprecat' <<<"$out"; then fail "deprecation warnings: $out"; fi
pass "all protocols pass $("$SB" version | head -1) without deprecation warnings"

jq -e '.route.rules[0].action == "sniff" and .route.rules[1] == {ip_is_private:true, action:"reject"}
       and (.route.rules[2].domain_suffix | index("localhost")) != null and .route.rules[2].action == "reject"' "$OUT" >/dev/null ||
    fail "private-network guard must follow sniff by default"
db_set_block_private false >/dev/null || fail "cannot disable the private-network guard"
generate_singbox_config "$OUT" >/dev/null 2>&1 || fail "config generation without guard failed"
jq -e '[.route.rules[] | select(.ip_is_private == true)] | length == 0' "$OUT" >/dev/null ||
    fail "private-network guard still present after it was disabled"
"$SB" check -c "$OUT" >/dev/null 2>&1 || fail "config without guard rejected"
db_set_block_private true >/dev/null
pass "private-network guard is on by default and can be turned off"

jq -e '.log.level == "warn" and (.log.output == null)' "$OUT" >/dev/null ||
    fail "default log must be warn without a file output"
SONGBOX_SB_LOG_LEVEL=debug generate_singbox_config "$OUT" >/dev/null 2>&1 || fail "debug config failed"
jq -e '.log.level == "debug" and .log.output == "/var/log/vless-singbox.log"' "$OUT" >/dev/null ||
    fail "debug log must go to the dedicated file"
"$SB" check -c "$OUT" >/dev/null 2>&1 || fail "debug config rejected"
pass "log level defaults to warn and debug writes a capped file"

echo "all sing-box matrix tests passed"
