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
# 内核缺失：退回旧写法
do_openclash "我的 组" </dev/null 2>/dev/null
grep -qx "    name: '我的 组'" "$OC_MOD" || die "group name"
grep -qx "    - 'vps.example.org'" "$OC_MOD" || die "fake-ip exclusion"
[ "$(oc_group)" = "我的 组" ] || die "group read back"
do_openclash "It's" </dev/null 2>/dev/null && die "unsafe group name accepted"
do_openclash "" </dev/null 2>/dev/null; grep -qx '    type: select' "$OC_MOD" || die "default group match"
# v0.3.6 及以前的模块没有 # group= 行
printf '%s\n[YAML]\nproxy-groups*:\n  where:\n    name: '"'It''s 组'"'\n' "$MARK" >"$OC_MOD"
[ "$(oc_group)" = "It's 组" ] || die "group of an old module"

# 内核支持 inline：放进独立提供者，追加到 use 末尾
core="$TR_TEST_ROOT/etc/openclash/core/clash_meta"; mkdir -p "${core%/*}"
printf '#!/bin/sh\nexit 0\n' >"$core"; chmod 755 "$core"
do_openclash "" </dev/null 2>/dev/null
[ "$(grep -c '^ruby_' "$OC_MOD")" = 2 ] && grep -q "g\['type'\] == 'select'" "$OC_MOD" && ! grep -q 'proxies+' "$OC_MOD" || die "provider module"
[ "$(sed -n '/^\[YAML\]/,$p' "$OC_MOD" | grep -c "'vps.example.org'")" = 1 ] || die "fake-ip exclusion with a provider"

# 名称：国旗缩写、保留设置、拒绝会破坏配置的输入
printf 'probe=http://example.org/x\n' >>"$SETTINGS"
do_rename ":us: 美国 [1.5x]" </dev/null 2>/dev/null || die "rename"
[ "$(sed -n 's/^name=//p' "$SETTINGS")" = "🇺🇸 美国 [1.5x]" ] || die "flag shorthand"
[ "$(socks_port)" = 17891 ] && [ "$(setting probe)" = http://example.org/x ] || die "rename lost other settings"
grep -q "'name' => '🇺🇸 美国 \[1.5x\]'" "$OC_MOD" && grep -q "|^(?:🇺🇸 美国 .1.5x.)\\$'" "$OC_MOD" || die "renamed node in module"
for bad in "it's" 'a"b' 'a\b' 'a$b' 'a`b' direct "$(printf '\360\237\207')" "$(printf 'x\277')" "$(printf 'a\033[Db')" "$(printf '%081d' 1)"; do
    do_rename "$bad" </dev/null 2>/dev/null && die "bad name accepted: $bad"
done
[ "$(sed -n 's/^name=//p' "$SETTINGS")" = "🇺🇸 美国 [1.5x]" ] || die "bad name changed the settings"

# 安装流程：接入码 → 端口 → 名称（坏字节重问）→ 接入
rm "$OC_MOD"; mv "$INIT" "$INIT.keep"; mkdir -p "$TR_TEST_ROOT/etc"; : >"$TR_TEST_ROOT/etc/rc.common"
( need_root() { :; }; arch_info() { :; }; room_for() { :; }; chown() { :; }; cron_set() { :; }; wait_listen() { return 0; }; listening() { return 1; }
  probe_wait() { return 0; }; fetch_bin() { cp "$BIN" "$1/yamabiko"; }; write_init() { cp "$INIT.keep" "$1"; }
  printf '%s\n\n香港\360\237\n:hk: 香港\ny\nn\n' "$code" | do_install "" >/dev/null 2>&1 ) || die "install"
[ "$(sed -n 's/^name=//p' "$SETTINGS")" = "🇭🇰 香港" ] && grep -q "'name' => '🇭🇰 香港'" "$OC_MOD" || die "name chosen during install"
write_conf "$CONF" 17891

# 多节点：同一条 install 命令添加第二台 VPS，不动第一个节点
stubs() { need_root() { :; }; arch_info() { :; }; room_for() { :; }; chown() { :; }; cron_set() { :; }; wait_listen() { return 0; }; listening() { return 1; }
  probe_wait() { return 0; }; fetch_bin() { echo fetched >"$TR_TEST_ROOT/fetched"; cp "$BIN" "$1/yamabiko"; }; write_init() { cp "$INIT.keep" "$1"; }; }
code2=$(echo "$code" | sed 's/\[2001:db8::1\]:15300/jp.example.org:24836/;s/10.233.53.3/10.44.1.3/')
rm -f "$TR_TEST_ROOT/fetched"; before=$(cat "$CONF")
( stubs; printf '%s\n1\n\n🇭🇰 香港\n:jp: 日本\nn\n' "$code2" | do_install "" >"$TR_TEST_ROOT/log" 2>&1 ) || { cat "$TR_TEST_ROOT/log" >&2; die "add node"; }
grep -q '已有节点叫' "$TR_TEST_ROOT/log" || die "duplicate name accepted"
[ "$(nodes | tr '\n' ' ')" = "1 2 " ] && [ "$(cat "$CONF")" = "$before" ] || die "first node changed"
[ ! -f "$TR_TEST_ROOT/fetched" ] || die "shared program downloaded again"
C2="$ETC/nodes/2/yamabiko.toml"
grep -qx 'socks-listen = "127.0.0.1:17892"' "$C2" && grep -q 'jp.example.org:24836' "$C2" || die "second node config"
[ "$(ls -l "$C2" | cut -c1-10)" = -rw-r----- ] || die "key file mode"
[ "$(grep -o "'name' => '[^']*'" "$OC_MOD" | tr '\n' ' ')" = "'name' => '🇭🇰 香港' 'name' => '🇯🇵 日本' " ] || die "both nodes, in order"
grep -q "|^(?:🇭🇰 香港|🇯🇵 日本)\\$'" "$OC_MOD" && grep -qx "    - 'jp.example.org'" "$OC_MOD" || die "filter and fake-ip for both"

# 负载均衡组：两个节点、名称、写进模块；新版 OpenClash 不处理转义，不能有反斜杠
pool() { do_balance "$@" </dev/null 2>/dev/null; }
pool add site 1 && die "a group of one node accepted"; pool add fast 1 2 && die "bad kind accepted"; pool add site 1 9 && die "missing node accepted"
pool add site 1 2 "name=🇯🇵 日本" && die "a node's name accepted"
pool add site 1 2 "name=:hk: 均衡" && pool add conn 1 2 && ! pool add conn 1 2 || die "add groups"
[ "$(cat "$POOLS" | tr '\n' '|')" = "site 1,2 🇭🇰 均衡|conn 1,2 Tsubasa 聚合|" ] || die "groups file: $(cat "$POOLS")"
line=$(grep '^ruby_edit' "$OC_MOD")
case "$line" in *\\*) die "backslash in the module" ;; esac
printf '%s' "$line" | grep -q "'name' => '🇭🇰 均衡', 'type' => 'load-balance', 'strategy' => 'consistent-hashing', 'use' => \['$PROVIDER'\], 'filter' => '^(?:🇭🇰 香港|🇯🇵 日本)\$'" || die "group in module"
printf '%s' "$line" | grep -q "'strategy' => 'round-robin'.*'empty-fallback' => 'REJECT'" || die "round-robin group"
[ "$(grep -c '^ruby_' "$OC_MOD")" = 2 ] || die "module lines"
( use_node 2; set_setting off 1; printf 'site 2 X\n' >>"$POOLS"; oc_attach "" >/dev/null 2>&1; grep -q "'X'" "$OC_MOD" && die "a group without active nodes must be left out"; set_setting off 0 ) || exit 1
pool del 3 && pool del 1 || die "delete"; pool_drop 1 2; [ "$(cat "$POOLS")" = "conn 1 Tsubasa 聚合" ] || die "ids after deleting node 1"
pool del 1; [ ! -e "$POOLS" ] && ! grep -q load-balance "$OC_MOD" || die "last group removed"

# 网站分流：域名清理、非法输入、同站替换、具体网站在前、停用和删除
site() { do_site "$@" </dev/null 2>/dev/null; }
printf '#!/bin/sh\ncase "$(cat "$5" 2>/dev/null)" in *nosuch*) exit 1 ;; esac\nexit 0\n' >"$core"; : >"$TR_TEST_ROOT/etc/openclash/GeoSite.dat"
site add 1 netflix && die "a category without geosite data accepted"; echo x >"$TR_TEST_ROOT/etc/openclash/GeoSite.dat"
pool add site 1 2 name=G
site add 1 netflix 'https://WWW.Example.com:443/a?b' && site add b1 chatgpt && site add 2 example.com || die "add sites"
for bad in nosuch 'a,b.com' 'x;y' 'a.com,DIRECT' "a'b.com" '$(id)' .; do site add 1 "$bad" && die "accepted site $bad"; done
site add 9 a.com && die "missing node"; site add b9 a.com && die "missing group"
[ "$(tr '\n' '|' <"$ROUTES")" = "domain example.com node:2|geo netflix node:1|geo openai pool:G|" ] || die "routes: $(cat "$ROUTES")"
line=$(grep "^ruby_edit.*'rules'" "$OC_MOD")
[ "$line" = "ruby_edit \"\$CONFIG_FILE\" \"['rules']\" \"['DOMAIN-SUFFIX,example.com,$PROVIDER 分流 🇯🇵 日本', 'GEOSITE,netflix,$PROVIDER 分流 🇭🇰 香港', 'GEOSITE,openai,G'] + (Value['rules'] || [])\"" ] || die "rules: $line"
[ "$(grep -o "'hidden' => true" "$OC_MOD" | wc -l)" = 2 ] || die "one hidden group per node"
( use_node 2; set_setting off 1; oc_attach "" >/dev/null 2>&1; grep -q 'example.com,' "$OC_MOD" && die "rule of a disabled node must be left out"; set_setting off 0 ) || exit 1
pool del 1; grep -q pool: "$ROUTES" && die "rules of a deleted group kept"
route_drop 1 2; [ "$(cat "$ROUTES")" = "domain example.com node:1" ] || die "ids after deleting node 1"
site del 2 && die "bad index"; site del 1 && [ ! -e "$ROUTES" ] && ! grep -q "'rules'" "$OC_MOD" || die "last rule removed"
printf '#!/bin/sh\nexit 0\n' >"$core"

# 同一台 VPS 的新接入码只更新对应节点
code3=$(echo "$code2" | sed 's/cccc,/cccd,/')
( stubs; printf '%s\ny\n\n\nn\n' "$code3" | do_install "" >/dev/null 2>&1 ) || die "update node"
[ "$(node_count)" = 2 ] && grep -q 'cccd"' "$C2" && [ "$(cat "$CONF")" = "$before" ] || die "wrong node updated"
[ "$(sed -n 's/^name=//p' "$ETC/nodes/2/settings")" = "🇯🇵 日本" ] || die "name lost on update"

# 添加失败要回到原状
( stubs; wait_listen() { return 1; }; do_logs() { :; }; printf '%s\n1\n\n第三\n' "$(echo "$code" | sed 's/2001:db8::1/2001:db8::9/')" | do_install "" >/dev/null 2>&1 ) && die "failed add reported success"
[ "$(node_count)" = 2 ] && [ ! -e "$ETC/nodes/3" ] || die "failed add left files"

# 按编号改名；看门狗只重启不通的节点
do_rename 2 "东京" </dev/null 2>/dev/null; [ "$(sed -n 's/^name=//p' "$ETC/nodes/2/settings")" = 东京 ] || die "rename by number"
use_node 1
[ "$(sed -n 's/^name=//p' "$SETTINGS")" = "🇭🇰 香港" ] || die "rename touched the other node"
( probe() { [ "$N" = 1 ]; }; restart_node() { echo "$N" >>"$TR_TEST_ROOT/one"; }; i=0; while [ $i -lt 3 ]; do do_watchdog; i=$((i + 1)); done )
[ "$(cat "$TR_TEST_ROOT/one")" = 2 ] && [ ! -f "$STATE" ] || die "watchdog must restart only the broken node"

# 删除节点 1 后由节点 2 补位，端口和名称不变
( stubs; do_del 1 </dev/null >/dev/null 2>&1 ); [ "$(node_count)" = 2 ] || die "deleted without confirmation"
( stubs; printf 'y\nn\n' | do_del 1 >/dev/null 2>&1 ) || die "delete"
use_node 1; [ "$(nodes)" = 1 ] && [ "$NODE" = 东京 ] && [ "$(socks_port)" = 17892 ] && grep -q jp.example.org "$CONF" || die "promotion"
grep -q 香港 "$OC_MOD" && die "deleted node still in OpenClash"
( stubs; do_del 1 </dev/null >/dev/null 2>&1 ) && die "last node deleted"
rm "$INIT.keep"; rm -f "$STATE" "$STATE.2"; write_settings 17891 Tsubasa
echo mine >"$OC_MOD"; do_openclash "" </dev/null 2>/dev/null && die "foreign module overwritten"
[ "$(cat "$OC_MOD")" = mine ] || die "foreign module changed"
probe() { return 1; }
i=0; while [ $i -lt 21 ]; do do_watchdog; i=$((i + 1)); done
[ "$(wc -l <"$TR_TEST_ROOT/restarts")" -eq 3 ] || die "backoff: expected restarts after 3, 6 and 12 failures"
: >"$ETC/stopped"; do_watchdog; [ "$(cat "$STATE")" = "0 24" ] || die "watchdog ran while stopped"
rm "$ETC/stopped"; probe() { return 0; }; do_watchdog; [ ! -f "$STATE" ] || die "state kept after recovery"
IN
# shellcheck source=openwrt_path.sh
source "$ROOT_DIR/tests/openwrt_path.sh"
# 用系统的 sh 而不是 busybox ash：后者会直接调用内置命令，查不出缺失
HOST_SH=$(command -v sh); BOX="$TEST_ROOT/box"
if openwrt_path "$BOX"; then RPATH="$R/stub:$BOX"; else RPATH="$R/stub:$PATH"; echo "# 没有 busybox，跳过命令清单检查"; fi
PATH="$RPATH" "$HOST_SH" "$TEST_ROOT/router_test.sh" "$R" "$code" "$ROUTER" 2>"$TEST_ROOT/err" || { cat "$TEST_ROOT/err" >&2; exit 1; }
! grep "not found" "$TEST_ROOT/err" >&2 || fail "the script uses a command OpenWrt does not have"
pass "router script parses codes strictly, names the node, writes the OpenClash module safely, manages several VPS, and backs off restarts"
echo "all router client tests passed"
