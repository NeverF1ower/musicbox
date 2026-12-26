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
#  • 节点放在一个独立的提供者里，追加到策略组的 use 末尾。mihomo 总是把 proxies 排在 use 前面，
#    直接写进 proxies 会排到订阅节点之前
#═══════════════════════════════════════════════════════════════════════════════

# 安装时使用与服务端相同的版本（写在接入码里），update 默认取最新版。
# YB_VER 是核对过的基准版本，校验值内置；其他版本的校验值取自官方 SHA256SUMS 文件。
YB_VER="312.25"
YB_SHA_AMD64="0a64c63fb0a39f3111e9b1ee84e5338de01bac38f0a60cdf50968acb76a1a875"
YB_SHA_ARM64="6e996da028a6dc513ecb57e3a0df61e8ddeddce0f38eb9d46e0c08c161a317e3"
YB_MIN="310.29"
YB_REPO="https://github.com/AFK-in-RL/yamabiko"
YB_RAW="https://raw.githubusercontent.com/AFK-in-RL/yamabiko/main"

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
NODE_DEFAULT="Tsubasa"
# 提供者名称。用了 include-all 的组按名称排序，U+1FABD 排在几乎所有名称之后
PROVIDER="🪽Tsubasa"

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

# 上游版本号形如 312.25
is_rel() { printf '%s\n' "$1" | grep -Eq '^[1-9][0-9]{2,3}\.[0-9]{2,3}$'; }

rel_ge() {  # a >= b
    is_rel "$1" && is_rel "$2" || return 1
    awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, "."); exit !(x[1] * 1000 + x[2] >= y[1] * 1000 + y[2]) }'
}

setting() {  # 键 默认值。不 source 配置文件
    _v=$(sed -n "s/^$1=//p" "$SETTINGS" 2>/dev/null | head -n 1)
    printf '%s\n' "${_v:-$2}"
}

socks_port() { setting port 17891; }

NODE=$(setting name "$NODE_DEFAULT")

write_settings() {  # 端口 名称。保留自定义的探测网址
    _probe=$(setting probe "")
    { printf 'port=%s\nname=%s\n' "$1" "$2"; [ -z "$_probe" ] || printf 'probe=%s\n' "$_probe"; } >"$SETTINGS.new" &&
        mv -f "$SETTINGS.new" "$SETTINGS"
}

#── 节点名称 ─────────────────────────────────────────────────────────────────
flag() {  # 两位国家代码 -> 国旗 emoji（两个区域指示符，U+1F1E6 起）
    for _l in $(printf '%s' "$1" | tr 'a-z' 'A-Z' | sed 's/./& /g'); do
        # shellcheck disable=SC2059  # 用八进制转义拼出字节
        printf "\\360\\237\\207\\$(printf '%o' $(($(printf '%d' "'$_l") + 101)))"
    done
}

valid_utf8() {  # 终端里退格删除 emoji 或汉字时可能只删掉半个字，留下的坏字节会让 OpenClash 无法启动
    if has hexdump; then
        printf '%s' "$1" | hexdump -v -e '1/1 "%u\n"' | awk '
            n { if ($1 < lo || $1 > hi) { bad = 1; exit } n--; lo = 128; hi = 191; next }
            { lo = 128; hi = 191 }
            $1 < 128 { next }
            $1 >= 194 && $1 <= 223 { n = 1; next }
            $1 >= 224 && $1 <= 239 { n = 2; if ($1 == 224) lo = 160; if ($1 == 237) hi = 159; next }
            $1 >= 240 && $1 <= 244 { n = 3; if ($1 == 240) lo = 144; if ($1 == 244) hi = 143; next }
            { bad = 1; exit }
            END { exit (bad || n) ? 1 : 0 }'
    else
        ruby -E UTF-8 -e 'exit ARGV[0].dup.force_encoding("UTF-8").valid_encoding?' -- "$1" 2>/dev/null
    fi
}

parse_name() {  # 输入 -> N_NAME，把 :us: 换成国旗
    N_NAME=$(printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    while _cc=$(printf '%s' "$N_NAME" | grep -Eo ':[A-Za-z]{2}:' | head -n 1) && [ -n "$_cc" ]; do
        N_NAME="${N_NAME%%"$_cc"*}$(flag "$(printf '%s' "$_cc" | tr -d ':')")${N_NAME#*"$_cc"}"
    done
    [ -n "$N_NAME" ] || { err "名称不能为空"; return 1; }
    [ "$(printf '%s' "$N_NAME" | wc -c)" -le 80 ] || { err "名称太长（最多约 25 个汉字）"; return 1; }
    [ "$(printf '%s' "$N_NAME" | tr -d '\000-\037\177')" = "$N_NAME" ] && valid_utf8 "$N_NAME" || {
        err "名称里有残缺或不可见的字符，请整行重新输入，不要用退格修改"; return 1; }
    case "$N_NAME" in *\'*|*\"*|*\\*|*\`*|*'$'*) err "名称不能含引号、反斜杠、反引号和 \$"; return 1 ;; esac
    case "$(printf '%s' "$N_NAME" | tr 'a-z' 'A-Z')" in
        DIRECT|REJECT|REJECT-DROP|PASS|PASS-RULE|COMPATIBLE|GLOBAL) err "$N_NAME 是 OpenClash 的保留名称"; return 1 ;;
    esac
}

ask_name() {  # 交互输入 -> N_NAME，回车保留当前名称
    info "节点名称可以带国旗，例如 🇺🇸 美国 Tsubasa。不方便输入国旗时写成 :us: 美国 Tsubasa"
    while :; do
        printf '  节点名称 [%s]: ' "$NODE" >&2
        read -r _n || _n=""
        parse_name "${_n:-$NODE}" && return 0
    done
}

installed() { [ -x "$BIN" ] && [ -f "$CONF" ] && [ -f "$INIT" ] && grep -Fxq "$MARK" "$INIT"; }

need_installed() { installed || { err "尚未安装，请先执行 install"; return 1; }; }

need_root() { [ "$(id -u)" = 0 ] || { err "请用 root 运行"; exit 1; }; }

#── 接入码 ───────────────────────────────────────────────────────────────────
# mbrt2,<服务器:端口>,<隧道地址/24>,<密钥>,<fec>,<paths>,<服务端版本>
# 不用 base64：精简固件未必带解码工具。
parse_code() {
    _c=$(printf '%s' "$1" | tr -d ' \r\n\t')
    case "$_c" in
        mbrt2,*) ;;
        mbrt1,*) err "这是旧版接入码。请在 VPS 上更新 musicbox，执行 mb --tsubasa upgrade，再用 mb --tsubasa router 重新获取"; return 1 ;;
        *) err "接入码格式不对，应以 mbrt2, 开头"; return 1 ;;
    esac
    [ "$(printf '%s' "$_c" | tr -cd ',' | wc -c)" -eq 6 ] || { err "接入码不完整"; return 1; }
    C_SERVER=$(printf '%s' "$_c" | cut -d, -f2)
    C_ADDR=$(printf '%s' "$_c" | cut -d, -f3)
    C_KEY=$(printf '%s' "$_c" | cut -d, -f4)
    C_FEC=$(printf '%s' "$_c" | cut -d, -f5)
    C_PATHS=$(printf '%s' "$_c" | cut -d, -f6)
    C_VER=$(printf '%s' "$_c" | cut -d, -f7)
    printf '%s\n' "$C_KEY" | grep -Eq '^[0-9a-f]{64}$' || { err "接入码中的密钥无效"; return 1; }
    printf '%s\n' "$C_ADDR" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}/24$' || { err "接入码中的隧道地址无效"; return 1; }
    printf '%s\n' "$C_SERVER" | grep -Eq '^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\]):[0-9]+$' || {
        err "接入码中的服务器地址无效"; return 1; }
    is_port "${C_SERVER##*:}" || { err "接入码中的端口无效"; return 1; }
    case "$C_FEC" in true|false) ;; *) err "接入码中的 FEC 无效"; return 1 ;; esac
    case "$C_PATHS" in [1-8]) ;; *) err "接入码中的 paths 无效"; return 1 ;; esac
    rel_ge "$C_VER" "$YB_MIN" || { err "接入码中的服务端版本无效"; return 1; }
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
        x86_64)  A=amd64 ;;
        aarch64) A=arm64 ;;
        *) err "上游只提供 x86_64 和 aarch64 程序，本机为 $(uname -m)"; return 1 ;;
    esac
}

bin_version() { "${1:-$BIN}" -version 2>/dev/null | awk 'NR==1 {print $2}'; }

# 线协议版本。不同则两端完全不能连接。
bin_wire() { "${1:-$BIN}" -version 2>/dev/null | sed -n '1s/.*(wire protocol \([0-9][0-9]*\);.*/\1/p'; }

need_curl() {
    has curl || { err "缺少 curl，请先执行 opkg update && opkg install curl ca-bundle（新版固件用 apk add）"; return 1; }
}

# 直接从 GitHub 取小文件；不通且隧道可用时改经隧道取。校验值绝不经 TR_MIRROR，否则镜像可以同时伪造两者。
fetch_direct() {  # curl 参数...
    curl -fsSL --connect-timeout 10 -m 30 "$@" 2>/dev/null && return 0
    [ -x "$BIN" ] && listening "$(socks_port)" || return 1
    curl -fsSL --connect-timeout 10 -m 30 --socks5-hostname "127.0.0.1:$(socks_port)" "$@" 2>/dev/null
}

latest_rel() {
    _l=$(fetch_direct -I -o /dev/null -w '%{url_effective}\n' "$YB_REPO/releases/latest" | tail -n 1)
    _l=${_l##*/tag/v}
    is_rel "$_l" || _l=$(fetch_direct "$YB_RAW/CHANGELOG.md" |
        sed -n 's/^## \([0-9][0-9]*\.[0-9][0-9]*\) .*$/\1/p' | head -n 1)
    is_rel "$_l" && printf '%s\n' "$_l"
}

want_sha() {  # 版本 架构 包名
    case "$1/$2" in
        "$YB_VER/amd64") printf '%s\n' "$YB_SHA_AMD64"; return 0 ;;
        "$YB_VER/arm64") printf '%s\n' "$YB_SHA_ARM64"; return 0 ;;
    esac
    _s=$(fetch_direct "$YB_REPO/releases/download/v$1/SHA256SUMS-$1" |
        awk -v f="$3.tar.gz" '{n = $2; sub(/^\*/, "", n)} n == f {print $1}')
    printf '%s\n' "$_s" | grep -Eq '^[0-9a-f]{64}$' && printf '%s\n' "$_s"
}

# 下载、核对 SHA-256 并试运行，成功后程序在 $1/yamabiko。TR_MIRROR 可指定 GitHub 加速前缀，
# TR_FILE 可指定手动下载好的压缩包；两者都会核对官方 SHA-256。
fetch_bin() {  # 目录 版本
    _d="$1"; _v="$2"; arch_info && need_curl || return 1
    _n="yamabiko-$_v-linux-$A"
    SHA=$(want_sha "$_v" "$A" "$_n") || {
        err "取不到 $_v 的官方校验值，请检查能否访问 GitHub"; return 1; }
    if [ -n "${TR_FILE:-}" ]; then
        cp "$TR_FILE" "$_d/y.tgz" || { err "读取 $TR_FILE 失败"; return 1; }
    else
        info "下载 $_n"
        curl -fL --retry 2 --connect-timeout 15 -m 600 -sS -o "$_d/y.tgz" \
            "${TR_MIRROR:-}$YB_REPO/releases/download/v$_v/$_n.tar.gz" || {
            err "下载失败。可设置 TR_MIRROR=<加速前缀> 重试，或手动下载 $_n.tar.gz 后用 TR_FILE=<路径> 安装"
            return 1; }
    fi
    [ "$(sha256sum "$_d/y.tgz" | awk '{print $1}')" = "$SHA" ] || { err "SHA-256 不符，已放弃（需要的是 $_n.tar.gz）"; return 1; }
    tar xzf "$_d/y.tgz" -C "$_d" "$_n/yamabiko" 2>/dev/null || { err "解压失败，请检查 /tmp 剩余空间"; return 1; }
    mv "$_d/$_n/yamabiko" "$_d/yamabiko" && chmod 755 "$_d/yamabiko" || return 1
    rm -rf "${_d:?}/y.tgz" "${_d:?}/$_n"
    [ "$(bin_version "$_d/yamabiko")" = "$_v" ] || { err "程序无法在本机运行"; return 1; }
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
    - {name: '$NODE', type: socks5, server: 127.0.0.1, port: $(socks_port), udp: true}

  再把「$NODE」加进需要的策略组。
EOF
}

oc_has_modules() { [ -f "$OC_INIT" ] && grep -q config_overwrite "$OC_INIT" && [ -d "${OC_MOD%/*}" ] && has uci; }

# 当前接入的策略组，空表示所有 select 组。旧版模块没有 # group= 行，从 YAML 里取
oc_group() {
    if grep -q '^# group=' "$OC_MOD"; then sed -n 's/^# group=//p' "$OC_MOD" | head -n 1
    else sed -n "s/^    name: '\(.*\)'\$/\1/p" "$OC_MOD" | sed "s/''/'/g"; fi
}

# 用内核自带的配置检查确认支持 inline 提供者，不联网
oc_core_inline() {
    for _core in "$R/etc/openclash/core/clash_meta" "$R/tmp/etc/openclash/core/clash_meta"; do
        [ -x "$_core" ] || continue
        _d=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
        cat >"$_d/config.yaml" <<'EOF'
proxy-providers: {t: {type: inline, payload: [{name: a, type: socks5, server: 127.0.0.1, port: 1080}]}}
proxy-groups: [{name: g, type: select, use: [t]}]
rules: ['MATCH,g']
EOF
        _wait=""; ! has timeout || _wait="timeout 30"
        $_wait "$_core" -t -d "$_d" -f "$_d/config.yaml" >/dev/null 2>&1; _rc=$?
        rm -rf "$_d"
        return $_rc
    done
    return 1
}

oc_write_last() {  # 策略组
    # 正则里把名称中的特殊字符写成 .，避免转义在各版本 OpenClash 中的差异
    _rx=$(printf '%s' "$NODE" | sed 's/[][().*+?^{}|/]/./g')
    if [ -n "$1" ]; then _cond="g['name'] == '$1'"; else _cond="g['type'] == 'select'"; fi
    printf '[Overwrite]\n'
    printf 'ruby_merge_hash "$CONFIG_FILE" "[%s]" "%s"\n' "'proxy-providers'" \
        "'$PROVIDER' => {'type' => 'inline', 'payload' => [{'name' => '$NODE', 'type' => 'socks5', 'server' => '127.0.0.1', 'port' => $(socks_port), 'udp' => true}]}"
    # 选中的组：追加到 use 末尾，组内有 filter 时放行本节点。
    # 其余组：include-all 会自动包含所有提供者，用 exclude-filter 排除，避免进入自动测速组。
    printf 'ruby_edit "$CONFIG_FILE" "[%s]" "%s"\n' "'proxy-groups'" \
        "(Value['proxy-groups'] || []).map{|g| if g.is_a?(Hash) then if $_cond then g['use'] = (g['use'].is_a?(Array) ? g['use'] : []).reject{|x| x == '$PROVIDER'} + ['$PROVIDER']; if g['filter'].is_a?(String) && !g['filter'].empty? then g['filter'] = g['filter'] + '|^$_rx\$'; end; elsif g['include-all'] || g['include-all-providers'] then g['exclude-filter'] = (g['exclude-filter'].to_s.empty? ? '' : g['exclude-filter'].to_s + '|') + '^$_rx\$'; end; end; g}"
}

oc_write_plain() {  # 策略组。内核不支持 inline 时的写法，会排在订阅节点之前
    if [ -n "$1" ]; then _where="name: '$1'"; else _where="type: select"; fi
    printf "[YAML]\nproxies+:\n  - name: '%s'\n    type: socks5\n    server: 127.0.0.1\n    port: %s\n    udp: true\n" "$NODE" "$(socks_port)"
    printf "proxy-groups*:\n  where:\n    %s\n  set:\n    proxies+:\n      - '%s'\n" "$_where" "$NODE"
}

oc_attach() {  # 策略组
    _g="$1"; _last=yes
    oc_core_inline || _last=no
    {
        printf '%s\n# group=%s\n# 新增本机节点并放到策略组最后，不改变任何组当前的选择\n' "$MARK" "$_g"
        if [ "$_last" = yes ]; then oc_write_last "$_g"; else oc_write_plain "$_g"; fi
        # 服务器是域名时排除 fake-ip，否则 yamabiko 会解析到假地址
        if _dom=$(conf_domain); then
            [ "$_last" = no ] || printf '[YAML]\n'
            printf 'dns:\n  fake-ip-filter+:\n    - %s\n' "'$_dom'"
        fi
    } >"$OC_MOD.new" && chmod 644 "$OC_MOD.new" && mv -f "$OC_MOD.new" "$OC_MOD" || return 1
    _s="openclash.$OC_MOD_NAME"
    uci -q delete "$_s"
    uci set "$_s=config_overwrite" && uci set "$_s.name=$OC_MOD_NAME" && uci set "$_s.type=file" &&
        uci set "$_s.enable=1" && uci set "$_s.order=90" && uci add_list "$_s.config=all" &&
        uci commit openclash || { err "写入 OpenClash 设置失败"; return 1; }
    if [ -n "$_g" ]; then ok "已接入 OpenClash：节点「$NODE」加入策略组「$_g」"
    else ok "已接入 OpenClash：节点「$NODE」加入所有手动选择（select）策略组"; fi
    [ "$_last" = yes ] || warn "OpenClash 内核缺失或版本较旧，节点可能排在订阅节点前面。更新内核后重新执行 $NAME openclash"
}

do_openclash() {  # [策略组名]，不填则加入所有 select 组
    need_installed || return 1
    if ! oc_has_modules; then
        warn "没有检测到支持「覆写模块」的 OpenClash，无法自动接入"
        print_manual_node; return 1
    fi
    if [ -e "$OC_MOD" ] && ! grep -Fxq "$MARK" "$OC_MOD"; then
        err "$OC_MOD 不是本脚本创建的，拒绝覆盖"; return 1
    fi
    case "${1:-}" in *'$'*|*\'*|*\"*|*\\*|*\`*|*'
'*) err "策略组名称含不支持的字符"; return 1 ;; esac
    oc_attach "${1:-}" || return 1
    oc_restart
}

do_rename() {  # [新名称]
    need_installed || return 1
    if [ -n "${1:-}" ]; then parse_name "$1" || return 1; else ask_name; fi
    _old="$NODE"; NODE="$N_NAME"
    write_settings "$(socks_port)" "$NODE" || return 1
    if ! oc_attached; then ok "节点名称：$NODE"; return 0; fi
    if ! oc_has_modules || ! oc_attach "$(oc_group)"; then
        NODE="$_old"; write_settings "$(socks_port)" "$NODE"; err "未能更新 OpenClash，名称保持 $NODE"; return 1
    fi
    [ "$_old" = "$NODE" ] || info "改名后，正在使用「$_old」的策略组会回到组内第一个节点，请重新选择"
    oc_restart
}

oc_restart() {
    if ask_yes "现在重启 OpenClash 使其生效? 全屋网络会中断约半分钟"; then
        "$OC_INIT" restart >/dev/null 2>&1 && ok "OpenClash 已重启，请在面板里选择节点「$NODE」"
    else
        info "稍后在 OpenClash 页面点「应用配置」或重启即可生效，然后在面板里选择节点「$NODE」"
    fi
}

oc_attached() { [ -f "$OC_MOD" ] && grep -Fxq "$MARK" "$OC_MOD"; }

do_openclash_off() {
    oc_attached || { info "未接入 OpenClash"; return 0; }
    rm -f "$OC_MOD"
    if has uci; then uci -q delete "openclash.$OC_MOD_NAME" && uci commit openclash; fi
    ok "已从 OpenClash 移除节点「$NODE」"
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
    ask_name
    room_for 18000 || return 1

    _t=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    # shellcheck disable=SC2064  # 立即展开临时目录
    trap "rm -rf '$_t'" EXIT INT TERM
    fetch_bin "$_t" "$C_VER" || return 1
    if [ "$_re" = yes ]; then
        mkdir "$_t/old" && cp -p "$BIN" "$_t/old/yamabiko" && cp -p "$CONF" "$_t/old/yamabiko.toml" &&
            cp -p "$SETTINGS" "$_t/old/settings" && cp -p "$INIT" "$_t/old/init" || return 1
        "$INIT" stop >/dev/null 2>&1
    fi

    mkdir -p "$LIB" "$ETC" "$R/usr/bin" || return 1
    # 经 /usr/bin 下的链接运行时 $0 就是已安装的脚本，内容相同则不复制
    cmp -s "$0" "$SELF" || cp "$0" "$SELF" || return 1
    chmod 755 "$SELF"
    NODE="$N_NAME"
    write_settings "$_p" "$NODE" || return 1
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
    ok "yamabiko $C_VER 已运行（与服务端同版本）：127.0.0.1:$_p → $C_SERVER，开机自启，看门狗每 2 分钟检查一次"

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
        do_openclash "$(oc_group)"
    elif oc_has_modules; then
        ask_yes "把节点「$NODE」接入 OpenClash，放在所有手动选择（select）策略组的最后?" && do_openclash ""
    else
        print_manual_node
    fi
    info "以后用 $NAME 命令管理（status / test / logs / rename / update / uninstall）"
}

# 从新下载的脚本执行时，顺便更新已安装的脚本
sync_self() {
    case "$0" in *tsubasa-openwrt.sh) ;; *) return 0 ;; esac
    [ ! -f "$0" ] || ! installed || cmp -s "$0" "$SELF" || { cp "$0" "$SELF" && chmod 755 "$SELF"; }
}

do_update() {  # [版本]，默认最新版
    need_root; need_installed && need_curl || return 1
    _cur=$(bin_version)
    sync_self
    _want="${1:-}"; _want=${_want#v}
    if [ -n "$_want" ]; then
        rel_ge "$_want" "$YB_MIN" || { err "版本号应形如 $YB_VER，最低 $YB_MIN"; return 1; }
    else
        _want=$(latest_rel) || { warn "查询不到最新版，使用内置的 $YB_VER"; _want=$YB_VER; }
        if [ "$_cur" != "$_want" ] && rel_ge "$_cur" "$_want"; then _want=$_cur; fi
    fi
    if [ "$_cur" = "$_want" ]; then info "yamabiko 已是 $_cur"; return 0; fi
    room_for 18000 || return 1
    _t=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    # shellcheck disable=SC2064
    trap "rm -rf '$_t'" EXIT INT TERM
    fetch_bin "$_t" "$_want" || { info "现有服务未改动"; return 1; }
    # 更新前本来就不通，则更新后不通不算新版本的问题
    _was=no; probe && _was=yes
    if [ "$(bin_wire)" != "$(bin_wire "$_t/yamabiko")" ] && [ "$_was" = yes ]; then
        err "$_want 换了新协议，而现在的隧道是通的，说明 VPS 仍是旧协议。现在更新会断线，已取消"
        info "请先在 VPS 上执行 mb --tsubasa upgrade（隧道会断开），再回来执行本命令"
        return 1
    fi
    cp -p "$BIN" "$_t/prev" && cp "$_t/yamabiko" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" || return 1
    "$INIT" restart
    if wait_listen && { [ "$_was" = no ] || probe_wait 25; }; then
        rm -f "$STATE"
        ok "yamabiko $_cur → $_want"
        if [ "$_was" = no ]; then
            if probe_wait 25; then ok "隧道已恢复连通"
            else warn "更新后仍不通。请确认 VPS 上的 Tsubasa 也是同一代版本（mb --tsubasa status）"; fi
        fi
        return 0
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
    info "如果 VPS 刚升级过 Tsubasa，可能换了新协议，执行 $NAME update 试试"
    if _dom=$(conf_domain) && domain_is_fake "$_dom"; then
        warn "$_dom 被解析成了 fake-ip，请执行 $NAME openclash，或把它加入 OpenClash 的 fake-ip-filter"
    fi
    return 1
}

do_status() {
    need_installed || return 1
    info "yamabiko $(bin_version)（协议版本 $(bin_wire)），SOCKS5 127.0.0.1:$(socks_port)，服务器 $(conf_server)"
    if [ -f "$ETC/stopped" ]; then warn "已手动停止"
    elif listening "$(socks_port)"; then ok "进程正在运行"
    else err "进程没有运行"; fi
    [ -f "$ETC/stopped" ] || do_test
    if grep -q "$CRON_TAG\$" "$CRON" 2>/dev/null; then ok "看门狗已开启"; else warn "看门狗未开启"; fi
    if oc_attached; then ok "已接入 OpenClash，节点名称「$NODE」"; else info "未接入 OpenClash"; fi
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
  update [版本]        更新 yamabiko，默认最新版，失败自动换回；VPS 仍是旧协议时会拦住
  openclash [策略组]   接入 OpenClash；不写策略组则加入所有手动选择组，放在组内最后
  openclash-off        从 OpenClash 移除
  rename [名称]        修改节点名称，可带国旗（:us: 会换成 🇺🇸）
  status | test | logs | start | stop | restart | uninstall
下载慢时: TR_MIRROR=<GitHub 加速前缀> 或 TR_FILE=<本地压缩包>，都会核对 SHA-256
EOF
}

menu() {
    while :; do
        printf '\n  Tsubasa 路由器客户端（yamabiko → OpenClash）\n' >&2
        printf '   1 安装 / 更换接入码\n   2 状态\n   3 接入 OpenClash\n   4 从 OpenClash 移除\n   5 更新 yamabiko\n' >&2
        printf '   6 重启\n   7 停止\n   8 日志\n   9 卸载\n  10 修改节点名称\n   0 退出\n  请选择: ' >&2
        read -r _m || return 0
        case "$_m" in
            1) ( do_install "" ) ;;
            2) do_status ;;
            3) printf '  策略组名称（留空加入所有手动选择组）: ' >&2; read -r _grp || _grp=""; do_openclash "$_grp" ;;
            4) do_openclash_off ;;
            5) ( do_update "" ) ;;
            6) do_service restart ;;
            7) do_service stop ;;
            8) do_logs ;;
            9) do_uninstall ;;
            10) do_rename "" ;;
            0) return 0 ;;
            *) err "无效选择" ;;
        esac
    done
}

[ -z "${TR_TEST_SOURCE:-}" ] || return 0
case "${1:-menu}" in
    menu) need_root; sync_self; menu ;;
    install) do_install "${2:-}" ;;
    update) do_update "${2:-}" ;;
    openclash) need_root; sync_self; do_openclash "${2:-}" ;;
    rename) need_root; sync_self; do_rename "${2:-}" ;;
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
