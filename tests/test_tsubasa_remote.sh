#!/usr/bin/env bash
# 远程查看版本与升级：VPS 端的令牌、固定请求、失败说明，路由器端的查询、缓存和批量升级（离线）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# --- VPS
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc" MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" \
       MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl" MUSICBOX_SYSTEM_SCRIPT="$TEST_ROOT/mb.sh"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
K1=$(printf 'ab%.0s' {1..32}); K2=$(printf 'cd%.0s' {1..32})
{ _ts_peer_block router "$K1" 10.0.0.3; _ts_peer_block phone "$K2" 10.0.0.4; } >"$TS_PEERS"
printf 'router\n' >"$TS_CTL_ALLOW"; _ts_ctl_script >"$TS_CTL_BIN"; bash -n "$TS_CTL_BIN" || fail "handler syntax"
binver() { printf '#!/bin/sh\necho "tsubasa-tun %s (wire protocol 2; go linux/amd64)"\n' "$1" >"$TS_HOME/tsubasa-tun"; chmod 755 "$TS_HOME/tsubasa-tun"; }
binver 313.05; printf 'readonly VERSION="9.9.9"\n' >"$SYSTEM_SCRIPT"
ask() { printf '%s HTTP/1.1\r\nHost: x\r\n%s\r\n' "$1" "${2:+X-Musicbox-Token: $2$'\r\n'}" | bash "$TS_CTL_BIN"; }
T1=$(_ts_ctl_token router); T2=$(_ts_ctl_token phone)
[[ "$T1" =~ ^[0-9a-f]{64}$ && "$T1" != "$K1" ]] || fail "token"
out=$(ask "GET /status" "$T1"); [[ "$out" == *"200 OK"*"tsubasa=313.05"*"musicbox=9.9.9"*"state=idle"* ]] || fail "status: $out"
for t in "" "$T2" "$K1" "$(printf 0%.0s {1..64})" '$(id)' "${T1}0"; do
    out=$(ask "GET /status" "$t"); [[ "$out" == *"403 "* && "$out" != *tsubasa=* ]] || fail "accepted token [$t]"
done
for r in "GET /" "GET /upgrade" "POST /status" "POST /upgrade?v=1" "POST /upgrade/312.25"; do
    [[ "$(ask "$r" "$T1")" == *"404 "* ]] || fail "accepted request [$r]"
done
[[ ! -f "$TS_HOME/remote.state" ]] || fail "rejected request changed the state"
pass "only an allowed client's token and two fixed requests are accepted"

run() { printf '#!/bin/bash\n[[ "$*" == "--tsubasa upgrade" ]] || exit 9\n%s\n' "$1" >"$SYSTEM_SCRIPT"; bash "$TS_CTL_BIN" run; ask "GET /status" "$T1"; }
new=$TEST_ROOT/new; binver 313.91; cp -p "$TS_HOME/tsubasa-tun" "$new"; binver 313.05
[[ "$(run 'exit 0')" == *state=latest* ]] || fail "unchanged version is the latest"
out=$(run "printf '  \\033[31m✗\\033[0m 下载失败\\n' >&2; exit 1"); [[ "$out" == *state=failed*"note=下载失败"* ]] || fail "failure reason: $out"
out=$(run "printf '  \\033[33m!\\033[0m 协议版本变化\\n  已取消\\n' >&2; exit 0"); [[ "$out" == *state=failed*"note=协议版本变化"* ]] || fail "declined upgrade: $out"
out=$(run "cp -p '$new' '$TS_HOME/tsubasa-tun'"); [[ "$out" == *"tsubasa=313.91"*state=ok*"note=313.05"* ]] || fail "upgraded: $out"
printf '%s upgrading \n' $(( $(date +%s) - 100 )) >"$TS_HOME/remote.state"
[[ "$(ask "GET /status" "$T1")" == *state=failed* ]] || fail "interrupted upgrade must not look running"
_ts_peer_del "$TS_PEERS" router; [[ "$(ask "GET /status" "$T1")" == *"403 "* ]] || fail "removed client still allowed"
pass "upgrade results are reported and a removed client loses access"

# --- 路由器
R="$TEST_ROOT/router"; mkdir -p "$R"/{etc/init.d,etc/tsubasa-router/nodes/2,etc/tsubasa-router/nodes/3,usr/lib/tsubasa-router,usr/bin,tmp,stub}
# 假的 VPS：vps.<端口> 第一行 HTTP 状态，其余为正文；收到升级请求后换成 vps.<端口>.next
cat >"$R/stub/curl" <<'IN'
#!/bin/sh
m=GET; for a in "$@"; do case "$p" in -X) m=$a ;; --socks5-hostname) port=${a##*:} ;; esac; p=$a; done
[ "$p" = "http://10.0.0.1:19531/$([ $m = POST ] && echo upgrade || echo status)" ] || exit 9
read -r tok; echo "$port $m $tok" >>"$V/log"
[ -f "$V/vps.$port" ] || { printf '\nhttp=000\n'; exit 7; }
sed 1d "$V/vps.$port"; printf '\nhttp=%s\n' "$(head -n 1 "$V/vps.$port")"
[ $m != POST ] || [ ! -f "$V/vps.$port.next" ] || mv "$V/vps.$port.next" "$V/vps.$port"
IN
printf '#!/bin/sh\necho "yamabiko 313.91 (wire protocol 2; go linux/amd64)"\n' >"$R/usr/lib/tsubasa-router/yamabiko"
chmod 755 "$R/stub/curl" "$R/usr/lib/tsubasa-router/yamabiko"
cat >"$TEST_ROOT/t.sh" <<'IN'
TR_TEST_SOURCE=1; TR_TEST_ROOT="$1"; . "$2"
die() { echo "not ok - $*" >&2; exit 1; }
sleep() { :; }; need_root() { :; }; refresh_latest() { :; }; listening() { return 0; }
write_init "$INIT"; C_KEY=$3 C_ADDR=10.0.0.3/24 C_FEC=true C_PATHS=3
for i in 1 2 3; do use_node $i; C_SERVER="192.0.2.$i:1"; write_conf "$CONF" $((17890 + i)); write_settings $((17890 + i)) "N$i"; done
save_latest - 313.91
st() { printf '%s\ntsubasa=%s\nstate=%s\nnote=%s\n' "$2" "$3" "$4" "$5" >"$V/vps.$1"; }
st 17891 200 313.05 idle; st 17892 200 313.91 idle
out=$(do_vps show 2>&1); echo "$out" | grep -q 'N1 .*313.05 可升级' || die "outdated: $out"
echo "$out" | grep -q 'N2 .*313.91' || die "latest"; echo "$out" | grep -q '「N3」查不到版本' || die "hint"
grep -q "$3" "$V/log" && die "the key itself must not be sent"; grep -q "X-Musicbox-Token: $4\$" "$V/log" || die "token differs from the server's"
use_node 1; [ "$(vps_ver)" = 313.05 ] || die "cache"
sed -i 's/192.0.2.1/192.0.2.9/' "$CONF"; vps_ver && die "cache of a replaced VPS used"; sed -i 's/192.0.2.9/192.0.2.1/' "$CONF"
# 触发后：1 成功，2 已是最新，3 无响应；互不影响
st 17891 202 313.05 upgrading; mv "$V/vps.17891" "$V/x"; st 17891 200 313.91 ok 313.05; mv "$V/vps.17891" "$V/vps.17891.next"; mv "$V/x" "$V/vps.17891"
st 17892 202 313.91 upgrading; mv "$V/vps.17892" "$V/x"; st 17892 200 313.91 latest; mv "$V/vps.17892" "$V/vps.17892.next"; mv "$V/x" "$V/vps.17892"
out=$(do_vps upgrade all 2>&1) && die "a node without response must be reported"
echo "$out" | grep -q '「N1」313.05 → 313.91' && echo "$out" | grep -q '「N2」已是最新' && echo "$out" | grep -q '「N3」没有响应' || die "upgrade all: $out"
[ "$(use_node 1; vps_ver)" = 313.91 ] || die "cache not refreshed after the upgrade"
st 17891 403 ''; out=$(do_vps upgrade 1 2>&1) && die "403 accepted"; echo "$out" | grep -q '没有允许这台路由器' || die "403 text"
# 对端返回的控制字符不能进入终端
st 17891 200 313.91 failed "$(printf 'x\033[2Jy')"; use_node 1; vps_call GET /status; [ "$V_NOTE" = 'x[2Jy' ] || die "control characters: $V_NOTE"
# 表格：国旗换成代码，各行等宽，窄窗口省去后面的列
(
    use_node 1; write_settings 17891 '🇺🇸 美国'; T=$(show_nodes 2>&1 | sed 's/\x1b\[[0-9;]*m//g')
    printf '%s\n' "$T" | grep -q '| US 美国 | .* | 192.0.2.1:1 |$' || die "table row: $T"
    printf '%s\n' "$T" | grep -q '| N3      |' || die "table padding: $T"
    term_cols() { echo 50; }; T=$(show_nodes 2>&1); printf '%s\n' "$T" | grep -q 服务器 && die "narrow window"
    printf '%s\n' "$T" | grep -q '节点.*Tsubasa' || die "narrow window lost the main columns"
) || exit 1
use_node 3; set_setting off 1; : >"$V/log"; do_vps show >/dev/null 2>&1; grep -q 17893 "$V/log" && die "queried a disabled node"
do_vps upgrade 3 2>/dev/null && die "disabled node upgraded"; do_vps upgrade 9 2>/dev/null && die "bad index accepted"
exit 0
IN
# shellcheck source=openwrt_path.sh
. "$ROOT_DIR/tests/openwrt_path.sh"
openwrt_path "$TEST_ROOT/bin" || fail "busybox is required"
V="$TEST_ROOT" PATH="$R/stub:$TEST_ROOT/bin" ash "$TEST_ROOT/t.sh" "$R" "$ROOT_DIR/router/tsubasa-openwrt.sh" "$K1" "$T1" || fail "router"
pass "router shows versions, upgrades every VPS and reports each result"
echo "all Tsubasa remote tests passed"
