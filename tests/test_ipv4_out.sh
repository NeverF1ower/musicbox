#!/usr/bin/env bash
# 出站仅 IPv4：规则内容、例外、开启前检查、失败还原（离线，不改动系统防火墙）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc" MUSICBOX_TEST_V4OUT_DIR="$TEST_ROOT/v4" MUSICBOX_TEST_INIT_DIR="$TEST_ROOT/init" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl"
mkdir -p "$SONGBOX_CFG_DIR" "$TEST_ROOT"/{init,ts,tsl/links/a}
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
DISTRO=alpine; init_db >/dev/null 2>&1

# 规则：监听端口和写明的上游放行，坏内容不进入规则
printf 'listen = ":15300-15303"\n' >"$TS_CONF"; printf 'server = "[2a00::5]:15300"\n' >"$TSL_HOME/links/a/client.toml"
printf '{"inbounds":[{"listen_port":443}],"outbounds":[{"server":"2A00::9"},{"server":"example.com"},{"server":"1.2.3.4"}]}' >"$SB_CONFIG"
printf 'listen = [::]:8443\n' >"$CFG/snell-v5.conf"
mkdir -p "$V4OUT_DIR"; printf '2a00::1\n2a00:1::/32\nx; flush ruleset\n' >"$V4OUT_ALLOW"
_v4out_script >"$TEST_ROOT/run"; bash -n "$TEST_ROOT/run" || fail "syntax"
out=$(bash "$TEST_ROOT/run" print)
for x in 'udp sport 443 accept' 'udp sport 15300-15303 accept' 'udp sport 8443 accept' 'ip6 daddr 2a00::1 accept' 'ip6 daddr 2a00:1::/32 accept' 'ip6 daddr 2a00::5 accept' 'ip6 daddr 2a00::9 accept' 'reject with tcp reset'; do
    grep -Fq "$x" <<<"$out" || fail "missing: $x"
done
grep -Eq 'flush|example|1\.2\.3\.4' <<<"$out" && fail "bad content reached the rules"
if command -v nft >/dev/null && [[ $EUID == 0 ]] && nft list tables >/dev/null 2>&1; then nft -c -f - <<<"$out" || fail "nft rejects the rules"; fi
pass "rules let services answer and named upstreams through"

# 开关：替换系统命令
svc() { echo "$*" >>"$TEST_ROOT/svc"; case "$1" in restart|start) [[ "$2" != "$V4OUT_SVC" ]] || LOADED=$SVC_OK ;; stop) LOADED=false ;; status) return 1 ;; esac; }
nft() { case "$1" in list) [[ "$2" == tables || "$LOADED" == true ]] ;; delete) LOADED=false ;; *) return 0 ;; esac; }
ip() { echo "default via 10.0.0.1"; }; _install_nft() { :; }; RELOADS=0; reload_config() { RELOADS=$((RELOADS + 1)); }
_v4out_exit() { case "$1" in 4) [[ -n "$V4" ]] && echo "$V4" ;; *) echo "$NOW" ;; esac; }
LOADED=false SVC_OK=true V4="" NOW=1.2.3.4
_v4out_enable 2>/dev/null && fail "enabled without an IPv4 exit"; _v4out_on && fail "files left without an IPv4 exit"
V4=1.2.3.4 NOW=2a00::1; _v4out_enable 2>/dev/null && fail "IPv6 exit reported as success"; { _v4out_on || [[ -e "$(_v4out_unit)" || $LOADED == true ]]; } && fail "not rolled back"
NOW=1.2.3.4 SVC_OK=false; _v4out_enable 2>/dev/null && fail "missing rules reported as success"; _v4out_on && fail "not rolled back"
[[ "$(db_get_direct_ip_version)" == as_is && $RELOADS == 0 ]] || fail "failed attempts changed Sing-box"
SVC_OK=true; db_set_direct_ip_version prefer_ipv6; _v4out_enable 2>/dev/null || fail "enable"
_v4out_on && [[ "$(db_get_direct_ip_version)" == ipv4_only && $RELOADS == 1 ]] || fail "Sing-box strategy"
_v4out_disable 2>/dev/null; _v4out_on && fail "disable"
[[ "$(db_get_direct_ip_version)" == prefer_ipv6 && ! -e "$(_v4out_unit)" ]] || fail "strategy not restored"
[[ -s "$V4OUT_ALLOW" ]] || fail "exceptions lost"
pass "switching is checked, rolled back on failure and restores the old strategy"
echo "all IPv4-only egress tests passed"
