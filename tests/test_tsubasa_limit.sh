#!/usr/bin/env bash
# 限速：VPS 网关总限速的写入与回退，路由器按节点限速、排序和快捷命令（离线）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

# --- VPS
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME"
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
_ts_gateway_profile() { grep -Fxq 'mode = "server"' "$TS_CONF"; }
svc() { return 0; }
RESTARTS=0; OK=true; _ts_start() { echo r >>"$TEST_ROOT/restarts"; [[ -f "$TEST_ROOT/ok" ]]; }
touch "$TEST_ROOT/ok"
printf '%s\nmode = "server"\nstreams = true\npeers = "x"\n' "$TS_MARK" >"$TS_CONF"; chmod 600 "$TS_CONF"; cp "$TS_CONF" "$TEST_ROOT/orig"
_ts_limit 280 2>/dev/null || fail "set limit"
grep -Fxq 'max-rate = "280M"' "$TS_CONF" && [[ "$(_ts_limit_value)" == 280 && "$(stat -c %a "$TS_CONF")" == 600 ]] || fail "limit written"
_ts_limit 100 2>/dev/null; [[ $(grep -c '^max-rate' "$TS_CONF") == 1 && "$(_ts_limit_value)" == 100 ]] || fail "limit replaced"
for bad in abc -1 10001 1.5 '5"' 007; do _ts_limit "$bad" 2>/dev/null && fail "accepted $bad"; done
[[ "$(_ts_limit_value)" == 100 ]] || fail "bad value changed the limit"
rm "$TEST_ROOT/ok"; _ts_limit 50 2>/dev/null && fail "failed restart reported success"
[[ "$(_ts_limit_value)" == 100 ]] || fail "not rolled back"
touch "$TEST_ROOT/ok"; _ts_limit off 2>/dev/null; cmp -s "$TS_CONF" "$TEST_ROOT/orig" || fail "off must restore the original file"
[[ -z "$(find "$TS_HOME" -name '.limit.*')" ]] || fail "temporary files left"
sed -i '/^streams/d' "$TS_CONF"; _ts_limit 50 2>/dev/null && fail "accepted without streams"
# 传输方式：校验、端口占用、未监听 TCP 时还原
printf '%s\nlisten = ":15300-15301"\nmode = "server"\nstreams = true\npeers = "x"\n' "$TS_MARK" >"$TS_CONF"; cp "$TS_CONF" "$TEST_ROOT/orig"
sleep() { :; }; TCP=""; ss() { [[ -z "$TCP" ]] || echo LISTEN; }
_ts_start() { [[ "$(_ts_transport_value)" != auto || -n "${NOTCP:-}" ]] || TCP=1; }
_ts_transport auto >/dev/null 2>&1 || fail "enable fake-TCP"
grep -Fxq 'transport = "auto"' "$TS_CONF" || fail "transport written"
_ts_transport quic >/dev/null 2>&1 && fail "accepted a bad transport"
_ts_transport udp >/dev/null 2>&1; cmp -s "$TS_CONF" "$TEST_ROOT/orig" || fail "udp must restore the original file"
NOTCP=1; _ts_transport auto >/dev/null 2>&1 && fail "no TCP listener reported as success"; cmp -s "$TS_CONF" "$TEST_ROOT/orig" || fail "transport not rolled back"
TCP=1; _ts_transport auto >/dev/null 2>&1 && fail "TCP port in use accepted"
unset -f sleep ss; unset NOTCP
# FEC：写入、客户端配置同步、失败还原
printf '%s\nfec = true\nmode = "server"\npeers = "x"\n' "$TS_MARK" >"$TS_CONF"; cp "$TS_CONF" "$TEST_ROOT/orig"; mkdir -p "$TS_HOME/clients/a"
printf 'paths = 1\n\n[fec]\nenabled = true\n\n[obfs]\nenabled = true\n' >"$TS_HOME/clients/a/yamabiko.toml"
_ts_start() { [[ -f "$TEST_ROOT/ok" ]]; }
_ts_fec off >/dev/null 2>&1 && grep -Fxq 'fec = false' "$TS_CONF" && [[ "$(grep enabled "$TS_HOME/clients/a/yamabiko.toml" | tr '\n' ' ')" == "enabled = false enabled = true " ]] || fail "FEC off"
_ts_fec on >/dev/null 2>&1; cmp -s "$TS_CONF" "$TEST_ROOT/orig" || fail "FEC on"
_ts_fec maybe >/dev/null 2>&1 && fail "bad FEC value"
rm "$TEST_ROOT/ok"; _ts_fec off >/dev/null 2>&1 && fail "failed FEC restart"; cmp -s "$TS_CONF" "$TEST_ROOT/orig" || fail "FEC not rolled back"; touch "$TEST_ROOT/ok"
pass "gateway limit is validated, replaced, removed and rolled back"

# --- 路由器
R="$TEST_ROOT/router"; mkdir -p "$R"/{etc/init.d,etc/tsubasa-router/nodes/2,etc/tsubasa-router/nodes/3,usr/lib/tsubasa-router,usr/bin,tmp,stub}
printf '#!/bin/sh\nexit 0\n' >"$R/stub/logger"; printf '#!/bin/sh\ncase "$1" in list) exit 1;; esac\ncat >"%s/nft"\n' "$R" >"$R/stub/nft"
cp "$R/stub/logger" "$R/usr/lib/tsubasa-router/yamabiko"; cp "$ROOT_DIR/router/tsubasa-openwrt.sh" "$R/usr/lib/tsubasa-router/"; chmod 755 "$R"/stub/* "$R"/usr/lib/tsubasa-router/*
cat >"$TEST_ROOT/t.sh" <<'IN'
TR_TEST_SOURCE=1; TR_TEST_ROOT="$1"; . "$2"
die() { echo "not ok - $*" >&2; exit 1; }
restart_node() { echo "$N" >>"$TR_TEST_ROOT/rn"; }; wait_listen() { return 0; }; sleep() { :; }; listening() { return 0; }; probe() { return 0; }
write_init "$INIT"; n=0
C_KEY=k C_ADDR=10.0.0.3/24 C_FEC=true C_PATHS=3
for i in 1 2 3; do use_node $i; C_SERVER="192.0.2.$i:1"; write_conf "$CONF" $((17890 + i)); write_settings $((17890 + i)) "N$i"; done
use_node 1; printf 'probe=http://p/\n' >>"$SETTINGS"

# 单个节点：下载和连接限制立即生效，上传写入配置并只重启该节点
do_limit 2 down=100 up=20 conn=50 || die "limit"
use_node 2; grep -qx 'max-rate = "20M"' "$CONF" && [ "$(sed -n '/^max-rate/,/^$/p' "$CONF" | tail -n 1)" = "" ] || die "upload limit must be a top-level key"
[ "$(cat "$TR_TEST_ROOT/rn")" = 2 ] || die "only node 2 restarts"
grep -q 'oifname "lo" tcp sport 17892 limit rate over 12200 kbytes/second' "$TR_TEST_ROOT/nft" && grep -q 'tcp dport 17892 .* limit rate over 50/second' "$TR_TEST_ROOT/nft" || die "rules"
grep -q '17891\|17893' "$TR_TEST_ROOT/nft" && die "other nodes limited"
do_limit 2 down=80 2>/dev/null; [ "$(wc -l <"$TR_TEST_ROOT/rn")" = 1 ] || die "download change must not restart"
[ "$(setting up)" = 20 ] || die "unnamed values must be kept"
for bad in down=-1 down=1.5 up=abc conn=99999 paths=0 paths=9 speed=1 'down=5;x' down=007; do do_limit 2 "$bad" 2>/dev/null && die "accepted $bad"; done
[ "$(setting down)" = 80 ] || die "bad value saved"
printf '\n\n\n2\n' | do_limit 2 >/dev/null 2>&1; use_node 2; grep -qx 'paths = 2' "$CONF" && grep -qx 'max-rate = "20M"' "$CONF" || die "interactive paths"

# 传输方式：写进配置、只让该节点用 root；不通时换回
cp "$INIT" "$TR_TEST_ROOT/init.keep"; printf '#!/bin/sh\n%s\necho "$1" >>"%s/svc0"\n' "$MARK" "$TR_TEST_ROOT" >"$INIT"; chmod 755 "$INIT"
probe_wait() { [ ! -f "$TR_TEST_ROOT/notcp" ] || ! grep -q faketcp "$CONF"; }
do_limit 2 transport=tcp >/dev/null 2>&1 || die "transport"; use_node 2
grep -qx 'transport = "faketcp"' "$CONF" && [ "$(setting transport)" = faketcp ] && [ "$(setting down)" = 80 ] && grep -qx start "$TR_TEST_ROOT/svc0" || die "transport saved"
use_node 1; grep -qx 'transport = "udp"' "$CONF" || die "other node changed"
do_limit 2 transport=udp >/dev/null 2>&1; : >"$TR_TEST_ROOT/notcp"
do_limit 2 transport=auto >/dev/null 2>&1 && die "unreachable transport reported as success"
use_node 2; grep -qx 'transport = "udp"' "$CONF" && [ -z "$(setting transport)" ] || die "transport not rolled back"
do_limit 2 transport=quic >/dev/null 2>&1 && die "bad transport accepted"
rm "$TR_TEST_ROOT/notcp"; mv "$TR_TEST_ROOT/init.keep" "$INIT"

# 更换接入码后仍保留；改名和端口写入不丢设置
C_SERVER=192.0.2.9:1; write_conf "$CONF" 17892; tune_conf "$CONF"; grep -qx 'paths = 2' "$CONF" && [ "$(grep -c '^max-rate' "$CONF")" = 1 ] || die "tuning lost with a new code"
write_settings 17892 X; [ "$(setting down)/$(setting name)" = 80/X ] || die "settings lost"
do_limit all down=10 2>/dev/null; [ "$(grep -c 'sport' "$TR_TEST_ROOT/nft")" = 3 ] || die "all nodes"
# 统一改 paths 只动 paths，各节点自己的限速保留
do_limit 2 down=77 up=20 2>/dev/null; do_limit 3 down=33 2>/dev/null; : >"$TR_TEST_ROOT/rn"
do_paths 5 >/dev/null 2>&1 || die "paths"
for i in 1 2 3; do use_node $i; [ "$(conf_paths)" = 5 ] || die "paths of node $i"; done
[ "$(use_node 2; setting down 0)$(use_node 2; setting up 0)$(use_node 3; setting down 0)$(use_node 1; setting down 0)" = 77203310 ] || die "paths overwrote other limits"
[ "$(sort -u "$TR_TEST_ROOT/rn" | wc -l)" = 3 ] || die "paths must restart every changed node"
: >"$TR_TEST_ROOT/rn"; do_paths 5 >/dev/null 2>&1; [ ! -s "$TR_TEST_ROOT/rn" ] || die "unchanged paths restarted nodes"
printf '2\n1 3\n' | do_paths >/dev/null 2>&1; [ "$(use_node 1; conf_paths)$(use_node 2; conf_paths)$(use_node 3; conf_paths)" = 252 ] || die "paths of chosen nodes"
for bad in 0 9 x 2.5; do do_paths $bad >/dev/null 2>&1 && die "paths accepted $bad"; done; do_paths 3 9 >/dev/null 2>&1 && die "paths accepted a missing node"
do_limit all paths=3 >/dev/null 2>&1
# FEC：全部开关、只改部分、混淆等其他段不受影响、换接入码后保留、识别 VPS 端未开
: >"$TR_TEST_ROOT/rn"; do_fec off >/dev/null 2>&1 || die "fec off"
for i in 1 2 3; do use_node $i; [ "$(conf_fec)" = false ] && [ "$(sed -n '/^\[obfs\]/{n;p;}' "$CONF")" = "enabled = true" ] || die "fec of node $i"; done
[ "$(sort -u "$TR_TEST_ROOT/rn" | wc -l)" = 3 ] || die "fec must restart every changed node"
do_fec on 2 >/dev/null 2>&1; [ "$(use_node 1; conf_fec)$(use_node 2; conf_fec)$(use_node 3; conf_fec)" = falsetruefalse ] || die "fec of chosen nodes"
use_node 3; write_conf "$CONF" 17893; tune_conf "$CONF"; [ "$(conf_fec)" = false ] || die "fec lost with a new code"
for bad in "on 9" "on x" "maybe"; do do_fec $bad >/dev/null 2>&1 && die "fec accepted $bad"; done
[ -z "$(use_node 3; setting vpsfec)" ] || die "VPS wrongly marked"
use_node 3; set_setting fec ""; sed -i '/^\[fec\]/{n;s/true/false/;}' "$CONF"; C_FEC=false; write_conf "$CONF" 17893; C_FEC=true
do_fec on >/dev/null 2>"$TR_TEST_ROOT/e"; use_node 3; [ "$(conf_fec)" = true ] && [ "$(setting vpsfec)" = off ] && grep -q '「N3」的 VPS 没开 FEC' "$TR_TEST_ROOT/e" || die "VPS without FEC not reported"
# 表格的结论，数据由假的状态接口给出
stats() { fec_read() { F_GOT=$1 F_FIX=$2 F_LOSS=$3; }; eval "fec_read() { F_GOT=$1; F_FIX=$2; F_LOSS=$3; }"; POS=1; fec_row ${4:+"$4"}; }
use_node 1; FEC_IDS="1"; echo "1 500 40" >"$TR_TEST_ROOT/base"
stats 900 30 4.0 | grep -q '正常工作' && stats 900 0 0.0 | grep -q '没看到丢包' && stats 900 0 5.0 | grep -q '没起作用' && stats 50 0 5.0 | grep -q 'UDP 太少' || die "verdicts"
stats 900 40 5.0 "$TR_TEST_ROOT/base" | grep -q "$(printf '\t400\t0\t5.0%%\t').*没起作用" || die "increment"
stats 30 2 5.0 "$TR_TEST_ROOT/base" | grep -q "$(printf '\t30\t2\t')" || die "counters restarted during the test"
use_node 3; stats 900 0 0.0 | grep -q "$(printf '\t关\t900\t0\t-\t').*未启用" || die "VPS off"; stats 900 9 1.0 | grep -q 正常工作; [ -z "$(setting vpsfec)" ] || die "VPS mark must clear once packets are repaired"
do_limit all off 2>/dev/null; grep -q 'chain' "$TR_TEST_ROOT/nft" && die "off must remove the rules"
use_node 2; grep -q max-rate "$CONF" && die "upload limit left"
use_node 1; [ "$(setting probe)" = http://p/ ] || die "probe setting lost"

# 排序：序号跟随显示顺序
do_order 3 1 2 </dev/null 2>/dev/null; [ "$(each_node node_name | tr '\n' ' ')" = "N3 N1 X " ] || die "order"
[ "$(oc_payload_names 2>/dev/null; each_node oc_payload | grep -o "'name' => '[^']*'" | tr -d '\n')" = "'name' => 'N3''name' => 'N1''name' => 'X'" ] || die "OpenClash order"
for bad in "1 2" "1 1 2" "1 2 4" "a b c" "1 2 3 3"; do # shellcheck disable=SC2086
    do_order $bad </dev/null 2>/dev/null && die "bad order accepted: $bad"; done
do_rename 1 三 </dev/null 2>/dev/null; use_node 3; [ "$(setting name)" = 三 ] || die "rename by position"
printf 'y\n' | do_del 2 >/dev/null 2>&1; [ "$(each_node node_name | tr '\n' ' ')" = "三 X " ] || die "delete by position keeps the order"
use_node 1; [ -f "$CONF" ] || die "node 1 slot must be filled"

# 超过 9 个节点：两位数编号的排序、选取、上限和内存提醒
rm -rf "$ETC/nodes" "$ORDER"; i=2; while [ $i -le 32 ]; do use_node $i; mkdir -p "${CONF%/*}"; write_conf "$CONF" $((17890 + i)); write_settings $((17890 + i)) "M$i"; i=$((i + 1)); done
[ "$(node_count)" = 32 ] && [ "$(node_at 12)" = 12 ] && [ "$(nodes | tail -n 1)" = 32 ] || die "32 nodes"
[ "$(free_node)" = 33 ] || die "33rd node can be saved"
( MAX_NODES=32; ALL_IDS=$(seq 1 32); free_node >/dev/null 2>&1 ) && die "storage limit not enforced"
save_order "12 2 1"; [ "$(nodes | head -n 4 | tr '\n' ' ')" = "12 2 1 3 " ] && [ "$(node_count)" = 32 ] || die "two-digit order"
printf 'y\n' | do_del 1 >/dev/null 2>&1; [ "$(nodes | head -n 2 | tr '\n' ' ')" = "2 1 " ] && [ "$(free_node)" = 12 ] || die "delete a two-digit node"
save_order "100 099 x 1"; [ "$(nodes | head -n 1)" = 1 ] && [ "$(node_count)" = 31 ] || die "junk in the order file"
TR_MEMINFO="$TR_TEST_ROOT/mem"; echo 'MemAvailable:  409600 kB' >"$TR_MEMINFO"
memory_enough 5 4 && ! memory_enough 12 11 || die "memory check"
unset TR_MEMINFO

# 启用 / 停用：停用的节点保存但不运行、不限速、不进 OpenClash，且只增减有变化的进程
rm -rf "$ETC/nodes" "$ORDER"; for i in 2 3; do use_node $i; mkdir -p "${CONF%/*}"; write_conf "$CONF" $((17890 + i)); write_settings $((17890 + i)) "M$i"; set_setting down 10; done
use_node 1; NM1=$(node_name)
printf '#!/bin/sh\n%s\necho "$1" >>"%s/svc"\nexit 0\n' "$MARK" "$TR_TEST_ROOT" >"$INIT"; chmod 755 "$INIT"; probe_wait() { return 0; }
oc_attached() { return 0; }; oc_has_modules() { return 0; }; do_openclash() { echo "$1" >>"$TR_TEST_ROOT/oc"; }
do_switch off 2 </dev/null 2>/dev/null || die "disable"
[ "$(active_nodes | tr '\n' ' ')" = "1 3 " ] && [ "$(node_count)" = 3 ] || die "disabled node must stay saved"
[ "$(cat "$TR_TEST_ROOT/svc")" = start ] && [ -f "$TR_TEST_ROOT/oc" ] || die "must use start only, and refresh OpenClash"
each_active oc_payload | grep -q M2 && die "disabled node in OpenClash"
apply_limits; [ "$(grep -c sport "$TR_TEST_ROOT/nft")" = 1 ] || die "disabled node still limited"
use_node 2; [ "$(setting down)" = 10 ] && [ "$(node_state | sed 's/[^已停用]//g')" = 已停用 ] || die "settings of a disabled node"
write_settings 17892 M2x; is_off || die "rename enabled the node"; port_taken 17892 || true
do_switch off 1 3 </dev/null 2>/dev/null && die "last node disabled"; [ "$(active_count)" = 2 ] || die "partial disable"
printf '2 3\n' | do_switch toggle >/dev/null 2>&1; [ "$(active_nodes | tr '\n' ' ')" = "1 2 " ] || die "toggle several"
do_switch on 9 </dev/null 2>/dev/null && die "unknown node accepted"
do_switch on 2 </dev/null 2>/dev/null; [ "$(grep -c . "$TR_TEST_ROOT/svc")" = 2 ] || die "no-op must not touch the service"
( MAX_ACTIVE=2; do_switch on 3 </dev/null 2>/dev/null ) && die "active limit"
do_switch off 2 </dev/null 2>/dev/null; printf 'y\n' | do_del 1 >/dev/null 2>&1 && die "deleted the only active node"; [ "$(node_count)" = 3 ] || die "node lost"
write_init "$TR_TEST_ROOT/init"; grep -q "off=1" "$TR_TEST_ROOT/init" || die "service must skip disabled nodes"

# 快捷命令：不覆盖别人的 tsu
link_menu; menu_linked || die "tsu link"; unlink_menu; [ ! -e "$MENU_LINK" ] || die "unlink"
echo mine >"$MENU_LINK"; link_menu 2>/dev/null; unlink_menu; [ "$(cat "$MENU_LINK")" = mine ] || die "foreign tsu touched"; rm "$MENU_LINK"

# 脚本自更新：只接受完整且更新的版本
need_root() { :; }; need_curl() { :; }; NEW="$TR_TEST_ROOT/new.sh"; fetch_direct() { cp "$NEW" "$2"; }
sed 's/^SCRIPT_VER=.*/SCRIPT_VER="0.3.1"/' "$SELF" >"$NEW"; do_self_update 2>/dev/null; [ "$(script_ver)" = "$SCRIPT_VER" ] || die "downgraded"
sed 's/^SCRIPT_VER=.*/SCRIPT_VER="9.0.10"/' "$SELF" | head -n 300 >"$NEW"; do_self_update 2>/dev/null && die "truncated script accepted"
echo '<html>404</html>' >"$NEW"; do_self_update 2>/dev/null && die "html accepted"
sed 's/^SCRIPT_VER=.*/SCRIPT_VER="9.0.10"/' "$SELF" >"$NEW"; do_self_update >/dev/null 2>&1; [ "$(script_ver)" = 9.0.10 ] || die "not updated"
# 版本显示：新旧判断、查询失败、缓存期内不重复查询
bin_version() { echo 313.91; }; has() { [ "$1" = curl ] || command -v "$1" >/dev/null 2>&1; }
latest_rel() { echo x >>"$TR_TEST_ROOT/q"; echo 313.95; }; fetch_direct() { echo 'SCRIPT_VER="0.3.1"'; }
refresh_latest; wait; V=$(show_versions 2>&1)
printf '%s' "$V" | grep -q '脚本版本.*已是最新' && printf '%s' "$V" | grep -q 'yamabiko  313.91 .*有新版 313.95' || die "version lines: $V"
refresh_latest; wait; [ "$(wc -l <"$TR_TEST_ROOT/q")" -eq 1 ] || die "cache ignored"
echo "1 0.3.99 313.91" >"$VER_CACHE"; V=$(show_versions 2>&1); printf '%s' "$V" | grep -q '有新版 0.3.99' && printf '%s' "$V" | grep -q 'yamabiko.*已是最新' || die "newer script not shown"
refresh_latest; wait; [ "$(wc -l <"$TR_TEST_ROOT/q")" -eq 2 ] || die "expired cache not refreshed"
latest_rel() { return 1; }; fetch_direct() { return 1; }; rm "$VER_CACHE"; refresh_latest; wait
[ "$(show_versions 2>&1 | grep -c 暂时查不到)" = 2 ] || die "failed lookup"
printf 'junk $(id) ; x\n' >"$VER_CACHE"; show_versions 2>&1 | grep -q 暂时查不到 || die "bad cache content"
ver_newer 0.3.10 0.3.9 && ! ver_newer 0.3.9 0.3.10 && ! ver_newer 0.3.9 0.3.9 || die "version compare"
IN
# shellcheck source=openwrt_path.sh
source "$ROOT_DIR/tests/openwrt_path.sh"
# 用系统的 sh 而不是 busybox ash：后者会直接调用内置命令，查不出缺失
HOST_SH=$(command -v sh); BOX="$TEST_ROOT/box"
if openwrt_path "$BOX"; then RPATH="$R/stub:$BOX"; else RPATH="$R/stub:$PATH"; echo "# 没有 busybox，跳过命令清单检查"; fi
PATH="$RPATH" "$HOST_SH" "$TEST_ROOT/t.sh" "$R" "$ROOT_DIR/router/tsubasa-openwrt.sh" 2>"$TEST_ROOT/err" || { cat "$TEST_ROOT/err" >&2; exit 1; }
! grep "not found" "$TEST_ROOT/err" >&2 || fail "the script uses a command OpenWrt does not have"
# 有真实 nft 时检查语法（链名等保留字，桩程序查不出来）
if [ "$(id -u)" = 0 ] && command -v nft >/dev/null && unshare -n true 2>/dev/null; then
    printf 'port=17891\nname=a\ndown=5\nconn=9\n' >"$R/etc/tsubasa-router/settings"; rm -f "$R/nft"
    PATH="$R/stub:$PATH" sh -c 'TR_TEST_SOURCE=1; TR_TEST_ROOT="$1"; . "$2"; apply_limits' - "$R" "$ROOT_DIR/router/tsubasa-openwrt.sh"
    out=$(unshare -n nft -c -f "$R/nft" 2>&1) || fail "real nft rejects the rules: $out"
fi
pass "router limits per node, keeps settings, reorders nodes and updates itself safely"
