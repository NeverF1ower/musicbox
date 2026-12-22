#!/bin/sh
# shellcheck shell=dash
#═══════════════════════════════════════════════════════════════════════════════
#  tsubasa-openwrt.sh —— 在 OpenWrt / ImmortalWrt 上运行 Yamabiko（Tsubasa 客户端），
#  以本机 SOCKS5 节点的形式接入 OpenClash。属于 musicbox 项目，配合 mb --tsubasa router 使用。
#
#    LAN 设备 ──> OpenClash(mihomo) ──socks5 127.0.0.1──> yamabiko ══ tsubasa ══> VPS 网关
#
#  • 只依赖 OpenWrt 自带的 BusyBox 与 curl（OpenClash 本身就依赖 curl）
#  • 进程以 nobody:nogroup 运行。OpenClash 的防火墙规则对 gid 65534 一律放行，因此不会回环
#  • 看门狗经 SOCKS5 真实访问外网来判断是否存活。yamabiko 的 /healthz 恒为 ok，不能用于判断
#  • OpenClash 侧只新增一个独立的覆写模块，不修改订阅、已有模块和自定义脚本
#═══════════════════════════════════════════════════════════════════════════════

YB_VER="301.01"
YB_SHA_AMD64="e704a4a0efd5deaefc78bfa07a96b0a82385dc956b71562e9b429457c824a298"
YB_SHA_ARM64="befe014d1e7db1bb7b51e5b173298b7f0f960edbdde643832fd2836224eb4261"
YB_URL="https://github.com/AFK-in-RL/yamabiko/releases/download"

# R 仅供测试使用，正常为空
R="${TR_TEST_ROOT:-}"
NAME="tsubasa-router"
LIB="$R/usr/lib/$NAME"
BIN="$LIB/yamabiko"
SELF="$LIB/tsubasa-openwrt.sh"
ETC="$R/etc/$NAME"
CONF="$ETC/yamabiko.toml"
SETTINGS="$ETC/settings"
INIT="$R/etc/init.d/$NAME"
LINK="$R/usr/bin/$NAME"
CRON="$R/etc/crontabs/root"
CRON_TAG="#$NAME-watchdog"
STATE="$R/tmp/$NAME.state"
OC_INIT="$R/etc/init.d/openclash"
OC_MOD_NAME="musicbox_tsubasa"
OC_MOD="$R/etc/openclash/overwrite/$OC_MOD_NAME"
MARK="# Managed by musicbox: tsubasa-router"
NODE="Tsubasa"

info() { printf '  \033[36m→\033[0m %s\n' "$*" >&2; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*" >&2; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*" >&2; }
err()  { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; }

ask_yes() {  # 默认否
    printf '  %s [y/N]: ' "$1" >&2
    read -r _a || return 1
    case "$_a" in y|Y|yes|YES) return 0 ;; esac
    return 1
}

has() { command -v "$1" >/dev/null 2>&1; }

is_port() {
    case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#1}" -le 5 ] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

setting() {  # 键 默认值。不 source 配置文件
    _v=$(sed -n "s/^$1=//p" "$SETTINGS" 2>/dev/null | head -n 1)
    printf '%s\n' "${_v:-$2}"
}

socks_port() { setting port 17891; }

installed() { [ -x "$BIN" ] && [ -f "$CONF" ] && [ -f "$INIT" ] && grep -Fxq "$MARK" "$INIT"; }

need_installed() { installed || { err "尚未安装，请先执行 install"; return 1; }; }

need_root() { [ "$(id -u)" = 0 ] || { err "请用 root 运行"; exit 1; }; }

#── 接入码 ───────────────────────────────────────────────────────────────────
# mbrt1,<服务器:端口>,<隧道地址/24>,<密钥>,<fec>,<paths>
# 不用 base64：精简固件未必带解码工具。
parse_code() {
    _c=$(printf '%s' "$1" | tr -d ' \r\n\t')
    case "$_c" in mbrt1,*) ;; *) err "接入码格式不对，应以 mbrt1, 开头"; return 1 ;; esac
    [ "$(printf '%s' "$_c" | tr -cd ',' | wc -c)" -eq 5 ] || { err "接入码不完整"; return 1; }
    C_SERVER=$(printf '%s' "$_c" | cut -d, -f2)
    C_ADDR=$(printf '%s' "$_c" | cut -d, -f3)
    C_KEY=$(printf '%s' "$_c" | cut -d, -f4)
    C_FEC=$(printf '%s' "$_c" | cut -d, -f5)
    C_PATHS=$(printf '%s' "$_c" | cut -d, -f6)
    printf '%s\n' "$C_KEY" | grep -Eq '^[0-9a-f]{64}$' || { err "接入码中的密钥无效"; return 1; }
    printf '%s\n' "$C_ADDR" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}/24$' || { err "接入码中的隧道地址无效"; return 1; }
    printf '%s\n' "$C_SERVER" | grep -Eq '^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\]):[0-9]+$' || {
        err "接入码中的服务器地址无效"; return 1; }
    is_port "${C_SERVER##*:}" || { err "接入码中的端口无效"; return 1; }
    case "$C_FEC" in true|false) ;; *) err "接入码中的 FEC 无效"; return 1 ;; esac
    case "$C_PATHS" in [1-8]) ;; *) err "接入码中的 paths 无效"; return 1 ;; esac
}

write_conf() {  # 目标文件 SOCKS端口
    cat >"$1" <<EOF
$MARK
socks-listen = "127.0.0.1:$2"
password = "$C_KEY"
exits = ["musicbox=$C_SERVER"]
tun-addr = "$C_ADDR"
transport = "udp"
paths = $C_PATHS

[fec]
enabled = $C_FEC

[obfs]
enabled = true

[streams]
tcp = true
udp = false
EOF
}

conf_server() { sed -n 's/^exits = \["musicbox=\(.*\)"\]$/\1/p' "$CONF" 2>/dev/null; }

# 服务器若为域名则输出域名，IP 不输出
conf_domain() {
    _h=$(conf_server); _h=${_h%:*}
    case "$_h" in ''|\[*) return 1 ;; esac
    printf '%s\n' "$_h" | grep -Eq '^[0-9.]+$' && return 1
    printf '%s\n' "$_h"
}

# OpenClash 的 fake-ip 会让 yamabiko 解析到 198.18/15 的假地址
domain_is_fake() {
    nslookup "$1" 127.0.0.1 2>/dev/null | sed '1,2d' | grep -Eq '198\.(18|19)\.[0-9]+\.[0-9]+'
}

#── 下载 ─────────────────────────────────────────────────────────────────────
arch_info() {
    case "$(uname -m)" in
        x86_64)  A=amd64; SHA=$YB_SHA_AMD64 ;;
        aarch64) A=arm64; SHA=$YB_SHA_ARM64 ;;
        *) err "上游只提供 x86_64 和 aarch64 程序，本机为 $(uname -m)"; return 1 ;;
    esac
}

bin_version() { "${1:-$BIN}" -version 2>/dev/null | awk 'NR==1 {print $2}'; }

# 下载、核对 SHA-256 并试运行，成功后程序在 $1/yamabiko。TR_MIRROR 可指定 GitHub 加速前缀，
# TR_FILE 可指定手动下载好的压缩包；两者都会核对 SHA-256，镜像被篡改也不会安装。
fetch_bin() {
    _d="$1"; arch_info || return 1
    _n="yamabiko-$YB_VER-linux-$A"
    if [ -n "${TR_FILE:-}" ]; then
        cp "$TR_FILE" "$_d/y.tgz" || { err "读取 $TR_FILE 失败"; return 1; }
    else
        has curl || { err "缺少 curl，请先执行 opkg update && opkg install curl ca-bundle（新版固件用 apk add）"; return 1; }
        info "下载 $_n"
        curl -fL --retry 2 --connect-timeout 15 -m 600 -sS -o "$_d/y.tgz" \
            "${TR_MIRROR:-}$YB_URL/v$YB_VER/$_n.tar.gz" || {
            err "下载失败。可设置 TR_MIRROR=<加速前缀> 重试，或手动下载 $_n.tar.gz 后用 TR_FILE=<路径> 安装"
            return 1; }
    fi
    [ "$(sha256sum "$_d/y.tgz" | awk '{print $1}')" = "$SHA" ] || { err "SHA-256 不符，已放弃安装"; return 1; }
    tar xzf "$_d/y.tgz" -C "$_d" "$_n/yamabiko" 2>/dev/null || { err "解压失败，请检查 /tmp 剩余空间"; return 1; }
    mv "$_d/$_n/yamabiko" "$_d/yamabiko" && chmod 755 "$_d/yamabiko" || return 1
    rm -rf "${_d:?}/y.tgz" "${_d:?}/$_n"
    [ "$(bin_version "$_d/yamabiko")" = "$YB_VER" ] || { err "程序无法在本机运行"; return 1; }
}

room_for() {  # 需要的 KB
    _free=$(df -Pk "$R/usr" 2>/dev/null | awk 'NR==2 {print $4}')
    case "$_free" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_free" -ge "$1" ] || { err "存储空间不足：约需 $(( $1 / 1024 )) MB，剩余 $(( _free / 1024 )) MB"; return 1; }
}

#── 服务 ─────────────────────────────────────────────────────────────────────
write_init() {
    cat >"$1" <<EOF
#!/bin/sh /etc/rc.common
$MARK

START=95
STOP=10
USE_PROCD=1

start_service() {
    [ -x "$BIN" ] && [ -f "$CONF" ] || return 1
    procd_open_instance
    procd_set_param command "$BIN" -config "$CONF"
    # gid 65534：OpenClash 的规则跳过该组，yamabiko 到 VPS 的流量不会再被代理一次
    procd_set_param user nobody
    procd_set_param group nogroup
    procd_set_param limits nofile="65535 65535"
    procd_set_param respawn 3600 5 0
    procd_set_param no_new_privs 1
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
    chmod 755 "$1"
}

listening() { netstat -lnt 2>/dev/null | grep -Eq "[:.]$1[[:space:]]"; }

wait_listen() {
    _i=0
    while [ "$_i" -lt 15 ]; do
        listening "$(socks_port)" && return 0
        sleep 1; _i=$((_i + 1))
    done
    return 1
}

# 经 SOCKS5 真实访问一次。域名在隧道另一端解析，所以同时验证了 DNS。
probe() {
    for _u in $(setting probe "http://cp.cloudflare.com/generate_204 http://www.gstatic.com/generate_204"); do
        _r=$(curl -s -o /dev/null -m 8 -w '%{http_code}' --socks5-hostname "127.0.0.1:$(socks_port)" "$_u" 2>/dev/null)
        case "$_r" in 200|204) return 0 ;; esac
    done
    return 1
}

probe_wait() {  # 秒
    _end=$(( $(date +%s) + $1 ))
    while :; do
        probe && return 0
        [ "$(date +%s)" -lt "$_end" ] || return 1
        sleep 2
    done
}

cron_set() {  # on | off
    mkdir -p "${CRON%/*}"; touch "$CRON"
    sed -i "/$CRON_TAG\$/d" "$CRON"
    [ "$1" = off ] || printf '*/2 * * * * %s watchdog >/dev/null 2>&1 %s\n' "$SELF" "$CRON_TAG" >>"$CRON"
    chmod 600 "$CRON"
    if [ -x "$R/etc/init.d/cron" ]; then
        "$R/etc/init.d/cron" enable 2>/dev/null
        "$R/etc/init.d/cron" restart >/dev/null 2>&1
    fi
}

# 每 2 分钟一次。连续 3 次不通才重启；重启后仍不通则间隔翻倍（最长约 48 分钟），
# 避免 VPS 或宽带本身断线时反复重启。
do_watchdog() {
    installed || return 0
    "$INIT" enabled 2>/dev/null || return 0
    [ ! -f "$ETC/stopped" ] || return 0
    _fails=0; _limit=3
    [ ! -f "$STATE" ] || read -r _fails _limit <"$STATE"
    case "$_fails" in ''|*[!0-9]*) _fails=0 ;; esac
    case "$_limit" in ''|*[!0-9]*) _limit=3 ;; esac
    if probe; then
        [ ! -f "$STATE" ] || { logger -t "$NAME" "隧道已恢复"; rm -f "$STATE"; }
        return 0
    fi
    _fails=$((_fails + 1))
    if [ "$_fails" -ge "$_limit" ]; then
        logger -t "$NAME" "经 SOCKS5 连续 $_fails 次无法访问外网，重启 yamabiko"
        "$INIT" restart
        _fails=0; _limit=$((_limit * 2)); [ "$_limit" -le 24 ] || _limit=24
    fi
    printf '%s %s\n' "$_fails" "$_limit" >"$STATE"
}

#── OpenClash ────────────────────────────────────────────────────────────────
print_manual_node() {
    cat >&2 <<EOF

  请在 OpenClash 使用的配置里手动加入：

  proxies:
    - {name: $NODE, type: socks5, server: 127.0.0.1, port: $(socks_port), udp: true}

  再把 $NODE 加进需要的策略组。
EOF
}

oc_has_modules() { [ -f "$OC_INIT" ] && grep -q config_overwrite "$OC_INIT" && [ -d "${OC_MOD%/*}" ] && has uci; }

do_openclash() {  # [策略组名]，不填则加入所有 select 组
    need_installed || return 1
    _g="${1:-}"
    if ! oc_has_modules; then
        warn "没有检测到支持「覆写模块」的 OpenClash，无法自动接入"
        print_manual_node; return 1
    fi
    if [ -e "$OC_MOD" ] && ! grep -Fxq "$MARK" "$OC_MOD"; then
        err "$OC_MOD 不是本脚本创建的，拒绝覆盖"; return 1
    fi
    case "$_g" in *'$'*|*'
'*) err "策略组名称含不支持的字符"; return 1 ;; esac
    if [ -n "$_g" ]; then
        _where="name: '$(printf '%s' "$_g" | sed "s/'/''/g")'"
    else
        _where="type: select"
    fi
    {
        printf '%s\n' "$MARK"
        printf '# 新增本机 Tsubasa 节点，并追加到策略组末尾。不改变任何组当前的选择。\n[YAML]\n'
        printf 'proxies+:\n  - name: %s\n    type: socks5\n    server: 127.0.0.1\n    port: %s\n    udp: true\n' \
            "$NODE" "$(socks_port)"
        printf 'proxy-groups*:\n  where:\n    %s\n  set:\n    proxies+:\n      - %s\n' "$_where" "$NODE"
        # 服务器是域名时排除 fake-ip，否则 yamabiko 会解析到假地址
        if _dom=$(conf_domain); then printf 'dns:\n  fake-ip-filter+:\n    - %s\n' "'$_dom'"; fi
    } >"$OC_MOD.new" && chmod 644 "$OC_MOD.new" && mv -f "$OC_MOD.new" "$OC_MOD" || return 1
    _s="openclash.$OC_MOD_NAME"
    uci -q delete "$_s"
    uci set "$_s=config_overwrite" && uci set "$_s.name=$OC_MOD_NAME" && uci set "$_s.type=file" &&
        uci set "$_s.enable=1" && uci set "$_s.order=90" && uci add_list "$_s.config=all" &&
        uci commit openclash || { err "写入 OpenClash 设置失败"; return 1; }
    if [ -n "$_g" ]; then ok "已接入 OpenClash：节点 $NODE 加入策略组「$_g」"
    else ok "已接入 OpenClash：节点 $NODE 加入所有手动选择（select）策略组"; fi
    oc_restart
}

oc_restart() {
    if ask_yes "现在重启 OpenClash 使其生效? 全屋网络会中断约半分钟"; then
        "$OC_INIT" restart >/dev/null 2>&1 && ok "OpenClash 已重启，请在面板里选择节点 $NODE"
    else
        info "稍后在 OpenClash 页面点「应用配置」或重启即可生效，然后在面板里选择节点 $NODE"
    fi
}

oc_attached() { [ -f "$OC_MOD" ] && grep -Fxq "$MARK" "$OC_MOD"; }

do_openclash_off() {
    oc_attached || { info "未接入 OpenClash"; return 0; }
    rm -f "$OC_MOD"
    if has uci; then uci -q delete "openclash.$OC_MOD_NAME" && uci commit openclash; fi
    ok "已从 OpenClash 移除节点 $NODE"
    [ "${1:-}" = quiet ] || oc_restart
}

#── 安装 / 更新 / 卸载 ───────────────────────────────────────────────────────
rollback_install() {  # 备份目录 是否为重装
    [ ! -x "$INIT" ] || "$INIT" stop >/dev/null 2>&1
    if [ "$2" = yes ]; then
        cp -p "$1/old/yamabiko" "$BIN"; cp -p "$1/old/yamabiko.toml" "$CONF"
        cp -p "$1/old/settings" "$SETTINGS"; cp -p "$1/old/init" "$INIT"
        "$INIT" start >/dev/null 2>&1
        warn "已恢复原来的程序和配置"
    else
        [ ! -x "$INIT" ] || "$INIT" disable 2>/dev/null
        cron_set off
        rm -rf "$LIB" "$ETC"; rm -f "$INIT" "$LINK"
    fi
}

do_install() {
    need_root
    _code="${1:-}"; _re=no
    arch_info || return 1
    [ -f "$R/etc/rc.common" ] && [ -d "$R/etc/init.d" ] || { err "本脚本只适用于 OpenWrt / ImmortalWrt（procd）"; return 1; }
    case "$0" in *tsubasa-openwrt.sh|*.sh) [ -f "$0" ] ;; *) false ;; esac || [ -f "$SELF" ] || {
        err "请先把脚本保存成文件再运行，不要用管道方式执行"; return 1; }
    if [ -e "$INIT" ] && ! grep -Fxq "$MARK" "$INIT"; then err "$INIT 不是本脚本创建的，拒绝覆盖"; return 1; fi
    if installed; then
        _re=yes
        ask_yes "已安装过，用新的接入码覆盖?" || return 0
    fi
    if [ -z "$_code" ]; then
        info "在 VPS 上执行 mb --tsubasa router 获取接入码"
        printf '  粘贴接入码: ' >&2; read -r _code || return 1
    fi
    parse_code "$_code" || return 1
    printf '  本机 SOCKS5 端口 [%s]: ' "$(socks_port)" >&2; read -r _p || _p=""
    _p="${_p:-$(socks_port)}"
    is_port "$_p" && [ "$_p" -ge 1024 ] || { err "端口应在 1024–65535 之间"; return 1; }
    if listening "$_p" && { [ "$_re" = no ] || [ "$_p" != "$(socks_port)" ]; }; then err "端口 $_p 已被占用"; return 1; fi
    room_for 18000 || return 1

    _t=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    # shellcheck disable=SC2064  # 立即展开临时目录
    trap "rm -rf '$_t'" EXIT INT TERM
    fetch_bin "$_t" || return 1
    if [ "$_re" = yes ]; then
        mkdir "$_t/old" && cp -p "$BIN" "$_t/old/yamabiko" && cp -p "$CONF" "$_t/old/yamabiko.toml" &&
            cp -p "$SETTINGS" "$_t/old/settings" && cp -p "$INIT" "$_t/old/init" || return 1
        "$INIT" stop >/dev/null 2>&1
    fi

    mkdir -p "$LIB" "$ETC" "$R/usr/bin" || return 1
    # 经 /usr/bin 下的链接运行时 $0 就是已安装的脚本，内容相同则不复制
    cmp -s "$0" "$SELF" || cp "$0" "$SELF" || return 1
    chmod 755 "$SELF"
    _probe=$(setting probe "")
    { printf 'port=%s\n' "$_p"; [ -z "$_probe" ] || printf 'probe=%s\n' "$_probe"; } >"$SETTINGS"
    (umask 077; write_conf "$_t/conf" "$_p") || return 1
    # 密钥只有 root 和服务所在的组可读
    if ! { cp "$_t/yamabiko" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" &&
           cp "$_t/conf" "$CONF" && chown root:nogroup "$ETC" "$CONF" && chmod 750 "$ETC" && chmod 640 "$CONF" &&
           write_init "$INIT" && ln -sf "$SELF" "$LINK"; }; then
        err "写入文件失败，正在回退"; rollback_install "$_t" "$_re"; return 1
    fi
    rm -f "$STATE" "$ETC/stopped"
    "$INIT" enable; "$INIT" start
    if ! wait_listen; then
        err "yamabiko 没有正常启动，正在回退"; do_logs >&2; rollback_install "$_t" "$_re"; return 1
    fi
    cron_set on
    ok "yamabiko $YB_VER 已运行：127.0.0.1:$_p → $C_SERVER，开机自启，看门狗每 2 分钟检查一次"

    if probe_wait 25; then
        ok "隧道已连通"
    else
        warn "服务已启动，但暂时无法经隧道访问外网。请检查 VPS 的 UDP 端口是否放行、商家映射是否正确"
        if _dom=$(conf_domain) && domain_is_fake "$_dom"; then
            warn "$_dom 被解析成了 fake-ip。接入 OpenClash 后脚本会自动排除该域名，也可以在 VPS 上改用 IP"
        fi
        info "修好后执行 $NAME test 复查。看门狗会自动重试，无需重装"
    fi
    if oc_attached; then
        # 端口或服务器可能变了，按新值重写模块，保留原来选择的策略组
        do_openclash "$(sed -n "s/^    name: '\(.*\)'\$/\1/p" "$OC_MOD" | sed "s/''/'/g")"
    elif oc_has_modules; then
        ask_yes "把节点 $NODE 接入 OpenClash 的所有手动选择（select）策略组?" && do_openclash ""
    else
        print_manual_node
    fi
    info "以后用 $NAME 命令管理（status / test / logs / update / uninstall）"
}

do_update() {
    need_root; need_installed || return 1
    _cur=$(bin_version)
    # 从新下载的脚本执行时，顺便更新已安装的脚本
    if [ -f "$0" ] && ! cmp -s "$0" "$SELF"; then cp "$0" "$SELF" && chmod 755 "$SELF"; fi
    if [ "$_cur" = "$YB_VER" ]; then
        info "yamabiko 已是 $YB_VER。要更新到更新的版本，请先重新下载本脚本"; return 0
    fi
    room_for 18000 || return 1
    _t=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    # shellcheck disable=SC2064
    trap "rm -rf '$_t'" EXIT INT TERM
    fetch_bin "$_t" || { info "现有服务未改动"; return 1; }
    # 更新前本来就不通，则更新后不通不算新版本的问题
    _was=no; probe && _was=yes
    cp -p "$BIN" "$_t/prev" && cp "$_t/yamabiko" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" || return 1
    "$INIT" restart
    if wait_listen && { [ "$_was" = no ] || probe_wait 25; }; then
        ok "yamabiko $_cur → $YB_VER"; return 0
    fi
    err "新版本未通过检查，换回 $_cur"
    cp "$_t/prev" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" && "$INIT" restart
    return 1
}

do_uninstall() {
    need_root
    installed || [ -d "$LIB" ] || { info "尚未安装"; return 0; }
    ask_yes "卸载 yamabiko、配置（含密钥）和看门狗?" || return 0
    _oc=no; oc_attached && _oc=yes
    do_openclash_off quiet
    if [ -f "$INIT" ] && grep -Fxq "$MARK" "$INIT"; then
        "$INIT" stop >/dev/null 2>&1; "$INIT" disable 2>/dev/null; rm -f "$INIT"
    fi
    cron_set off
    rm -rf "$LIB" "$ETC"; rm -f "$LINK" "$STATE"
    ok "已卸载。VPS 上对应的客户端可用 mb --tsubasa client-del <名称> 移除"
    [ "$_oc" = no ] || oc_restart
}

do_test() {
    need_installed || return 1
    if probe; then
        _ip=$(curl -s -m 8 --socks5-hostname "127.0.0.1:$(socks_port)" https://api.ipify.org 2>/dev/null)
        ok "隧道正常${_ip:+，出口 IP $_ip}"; return 0
    fi
    err "经 127.0.0.1:$(socks_port) 无法访问外网"
    listening "$(socks_port)" || info "SOCKS5 端口没有监听，执行 $NAME restart 后再试"
    if _dom=$(conf_domain) && domain_is_fake "$_dom"; then
        warn "$_dom 被解析成了 fake-ip，请执行 $NAME openclash，或把它加入 OpenClash 的 fake-ip-filter"
    fi
    return 1
}

do_status() {
    need_installed || return 1
    info "yamabiko $(bin_version)（脚本内置 $YB_VER），SOCKS5 127.0.0.1:$(socks_port)，服务器 $(conf_server)"
    if [ -f "$ETC/stopped" ]; then warn "已手动停止"
    elif listening "$(socks_port)"; then ok "进程正在运行"
    else err "进程没有运行"; fi
    [ -f "$ETC/stopped" ] || do_test
    if grep -q "$CRON_TAG\$" "$CRON" 2>/dev/null; then ok "看门狗已开启"; else warn "看门狗未开启"; fi
    if oc_attached; then ok "已接入 OpenClash（覆写模块 $OC_MOD_NAME）"; else info "未接入 OpenClash"; fi
    return 0
}

do_logs() { logread 2>/dev/null | grep -E "yamabiko|$NAME" | tail -n 40; }

do_service() {
    need_root; need_installed || return 1
    case "$1" in
        stop) : >"$ETC/stopped"; "$INIT" stop; "$INIT" disable 2>/dev/null; ok "已停止，重启路由器后也不会自动运行。恢复请用 start" ;;
        start|restart)
            rm -f "$ETC/stopped" "$STATE"; "$INIT" enable; "$INIT" "$1"
            if wait_listen; then ok "已启动"; else err "启动失败，请查看日志"; return 1; fi ;;
    esac
}

usage() {
    cat >&2 <<EOF
用法: $NAME <命令>
  install [接入码]     安装，或用新接入码覆盖（接入码在 VPS 上用 mb --tsubasa router 获取）
  update               更新 yamabiko 到脚本内置版本，失败自动换回
  openclash [策略组]   接入 OpenClash；不写策略组则加入所有手动选择组
  openclash-off        从 OpenClash 移除
  status | test | logs | start | stop | restart | uninstall
下载慢时: TR_MIRROR=<GitHub 加速前缀> 或 TR_FILE=<本地压缩包>，都会核对 SHA-256
EOF
}

menu() {
    while :; do
        printf '\n  Tsubasa 路由器客户端（yamabiko → OpenClash）\n' >&2
        printf '   1 安装 / 更换接入码\n   2 状态\n   3 接入 OpenClash\n   4 从 OpenClash 移除\n   5 更新 yamabiko\n' >&2
        printf '   6 重启\n   7 停止\n   8 日志\n   9 卸载\n   0 退出\n  请选择: ' >&2
        read -r _m || return 0
        case "$_m" in
            1) ( do_install "" ) ;;
            2) do_status ;;
            3) printf '  策略组名称（留空加入所有手动选择组）: ' >&2; read -r _grp || _grp=""; do_openclash "$_grp" ;;
            4) do_openclash_off ;;
            5) ( do_update ) ;;
            6) do_service restart ;;
            7) do_service stop ;;
            8) do_logs ;;
            9) do_uninstall ;;
            0) return 0 ;;
            *) err "无效选择" ;;
        esac
    done
}

[ -z "${TR_TEST_SOURCE:-}" ] || return 0
case "${1:-menu}" in
    menu) need_root; menu ;;
    install) do_install "${2:-}" ;;
    update) do_update ;;
    openclash) need_root; do_openclash "${2:-}" ;;
    openclash-off) need_root; do_openclash_off ;;
    status) do_status ;;
    test) do_test ;;
    logs) do_logs ;;
    start|stop|restart) do_service "$1" ;;
    watchdog) do_watchdog ;;
    uninstall) do_uninstall ;;
    -h|--help|help) usage ;;
    *) usage; exit 1 ;;
esac
