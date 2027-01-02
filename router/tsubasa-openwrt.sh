#!/bin/sh
# shellcheck shell=dash
#═══════════════════════════════════════════════════════════════════════════════
#  tsubasa-openwrt.sh —— 在 OpenWrt / ImmortalWrt 上运行 Yamabiko（Tsubasa 客户端），
#  以本机 SOCKS5 节点的形式接入 OpenClash。属于 musicbox 项目，配合 mb --tsubasa router 使用。
#
#    LAN 设备 ──> OpenClash(mihomo) ──socks5 127.0.0.1──> yamabiko ══ tsubasa ══> VPS 网关
#
#  • 可接入多台 VPS，每台一个节点、一个 yamabiko 进程、一个 SOCKS5 端口，程序文件共用
#  • 只依赖 OpenWrt 自带的 BusyBox 与 curl（OpenClash 本身就依赖 curl）
#  • 进程以 nobody:nogroup 运行。OpenClash 的防火墙规则对 gid 65534 一律放行，因此不会回环
#  • 看门狗经 SOCKS5 真实访问外网来判断是否存活。yamabiko 的 /healthz 恒为 ok，不能用于判断
#  • OpenClash 侧只新增一个独立的覆写模块，不修改订阅、已有模块和自定义脚本
#  • 节点放在一个独立的提供者里，追加到策略组的 use 末尾。mihomo 总是把 proxies 排在 use 前面，
#    直接写进 proxies 会排到订阅节点之前
#  • 下载限速用 nftables 限制路由器本机（lo）上的 SOCKS5 连接。接收变慢后 VPS 会自动降速，
#    不在公网线路上丢包，因此不会增加重传。上传限速用 yamabiko 自己的 max-rate
#═══════════════════════════════════════════════════════════════════════════════

SCRIPT_VER="0.3.21"
END_MARK="# END tsubasa-openwrt.sh"      # 最后一行，用来确认下载完整
SCRIPT_URL="https://raw.githubusercontent.com/NeverF1ower/musicbox/main/router/tsubasa-openwrt.sh"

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
INIT="$R/etc/init.d/$NAME"
LINK="$R/usr/bin/$NAME"
MENU_LINK="$R/usr/bin/tsu"      # 菜单快捷命令
ORDER="$ETC/order"
NFT_TABLE="tsubasa_router"
VER_CACHE="$R/tmp/$NAME.latest"    # 时间 最新脚本 最新 yamabiko
VPS_CACHE="$R/tmp/$NAME.vps"          # 各 VPS 的 Tsubasa 版本，每个节点一个文件
RUN="$R/tmp/$NAME.run"                # 每个节点一个目录：状态接口 ctl.sock 和线路记录
FEC_PORT=28200                       # FEC 测试时临时使用的本机 UDP 端口起点
VPS_PORT=19531                       # VPS 上 mb --tsubasa remote 的端口，只在隧道内监听
CRON="$R/etc/crontabs/root"
CRON_TAG="#$NAME-watchdog"
OC_INIT="$R/etc/init.d/openclash"
OC_MOD_NAME="musicbox_tsubasa"
OC_MOD="$R/etc/openclash/overwrite/$OC_MOD_NAME"
MARK="# Managed by musicbox: tsubasa-router"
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

#── 节点 ─────────────────────────────────────────────────────────────────────
# 节点 1 的文件直接放在 $ETC（与单节点版本相同），其余在 $ETC/nodes/<编号>。
MAX_NODES=99      # 可保存的节点数
MAX_ACTIVE=32     # 同时启用的节点数，每个启用的节点有一个常驻进程
ALL_IDS=""; _x=1; while [ "$_x" -le "$MAX_NODES" ]; do ALL_IDS="$ALL_IDS $_x"; _x=$((_x + 1)); done

node_dir() { if [ "$1" = 1 ]; then printf '%s\n' "$ETC"; else printf '%s/nodes/%s\n' "$ETC" "$1"; fi; }

# 按显示顺序输出编号。order 文件里没有的排在后面
nodes() {
    _seen=" "
    # 不调用 node_dir，避免每个编号都开一个子 shell
    for _x in $(cat "$ORDER" 2>/dev/null) $ALL_IDS; do
        case "$_seen" in *" $_x "*) continue ;; esac
        case "$_x" in 1) [ -f "$ETC/yamabiko.toml" ] ;; [1-9]|[1-9][0-9]) [ -f "$ETC/nodes/$_x/yamabiko.toml" ] ;; *) false ;; esac || continue
        _seen="$_seen$_x "; printf '%s\n' "$_x"
    done
}

save_order() {  # 编号列表
    printf '%s\n' "$1" | tr '\n' ' ' >"$ORDER.new" && mv -f "$ORDER.new" "$ORDER"
}

node_count() { nodes | wc -l | tr -d ' '; }

# 停用的节点只保存配置（settings 里 off=1），不运行，也不写进 OpenClash
active_nodes() {
    for _y in $(nodes); do grep -qx 'off=1' "$(node_dir "$_y")/settings" 2>/dev/null || printf '%s\n' "$_y"; done
}

active_count() { active_nodes | wc -l | tr -d ' '; }

use_node() {  # 编号
    N=$1; _nd=$(node_dir "$N")
    CONF="$_nd/yamabiko.toml"; SETTINGS="$_nd/settings"
    if [ "$N" = 1 ]; then STATE="$R/tmp/$NAME.state"; NODE=$(setting name Tsubasa)
    else STATE="$R/tmp/$NAME.state.$N"; NODE=$(setting name "Tsubasa $N"); fi
}

socks_port() { setting port $((17890 + N)); }

each_node() {  # 命令...  按顺序在子 shell 里对每个节点执行，任一失败则返回失败。POS 是显示序号
    _bad=0; POS=0
    for _e in $(nodes); do POS=$((POS + 1)); ( use_node "$_e"; "$@" ) || _bad=1; done
    return $_bad
}

each_active() {  # 同 each_node，只对启用的节点
    _bad=0
    for _e in $(active_nodes); do ( use_node "$_e"; "$@" ) || _bad=1; done
    return $_bad
}

is_off() { [ "$(setting off 0)" = 1 ]; }

node_name() { printf '%s\n' "$NODE"; }
quoted_name() { printf '「%s」' "$NODE"; }

node_state() {
    if is_off; then printf '\033[90m已停用\033[0m'
    elif [ -f "$ETC/stopped" ]; then printf '已停止'
    elif ! listening "$(socks_port)"; then printf '\033[31m未就绪\033[0m'
    elif [ -f "$STATE" ]; then printf '\033[31m不通\033[0m'
    else printf '\033[32m运行中\033[0m'; fi
}

node_row() {  # 表格的一行，字段用制表符隔开
    _lt=$(limit_text | sed 's/≤//g; s/ · / /g'); [ "$_lt" != 不限速 ] || _lt=不限
    printf '%s\t%s\t%b\t%b\t%s\t%s\t%s\t%s\n' "$POS" "$NODE" "$(node_state)" "$(vps_text)" "$(socks_port)" "$(conf_paths)" "$_lt" "$(conf_server)"
}

term_cols() { { stty size </dev/tty; } 2>/dev/null | awk '{print $2}'; }   # 没有 stty 时为空

# 按显示宽度对齐的表格。逐字节解析 UTF-8，不依赖系统语言设置（OpenWrt 的 awk 按字节处理）。
# 边框只用 ASCII：制表符号和 ≤ 在一些中文字体里占两格，会错位。
# 国旗换成两位国家代码：很多 SSH 终端显示不了国旗，宽度也不一致。窗口太窄时省去后面的列。
show_nodes() { { printf '#\t节点\t状态\tTsubasa\t本机端口\tpaths\t限速\t服务器\n'; each_node node_row; } | draw_table; }

draw_table() {  # 标准输入为制表符分隔的 8 列。窗口太窄时从右边开始省略
    _tw=$(term_cols)
    LC_ALL=C awk -F '\t' -v cols="${_tw:-0}" '
        function scan(s,   n, i, c, k, cp) {   # 结果：W 显示宽度，T 换掉国旗后的文字
            W = 0; T = ""; n = length(s)
            for (i = 1; i <= n; i += k) {
                c = ord[substr(s, i, 1)]; k = 1
                if (c == 27) {                 # 颜色代码不占宽度
                    while (i + k <= n && substr(s, i + k, 1) != "m") k++
                    k++; T = T substr(s, i, k); continue
                }
                if (c >= 240) { k = 4; cp = c - 240 } else if (c >= 224) { k = 3; cp = c - 224 }
                else if (c >= 192) { k = 2; cp = c - 192 } else cp = c
                for (c = 1; c < k; c++) cp = cp * 64 + ord[substr(s, i + c, 1)] - 128
                if (cp >= 127462 && cp <= 127487) { T = T sprintf("%c", cp - 127397); W++; continue }
                T = T substr(s, i, k)
                if ((cp >= 768 && cp <= 879) || (cp >= 8203 && cp <= 8207) || (cp >= 65024 && cp <= 65039) || cp >= 917504) continue
                W += ((cp >= 4352 && cp <= 4447) || (cp >= 11904 && cp <= 42191) || (cp >= 44032 && cp <= 55203) ||
                      (cp >= 63744 && cp <= 64255) || (cp >= 65072 && cp <= 65135) || (cp >= 65280 && cp <= 65376) ||
                      (cp >= 65504 && cp <= 65510) || index(" 9889 9989 10024 10060 10067 10068 10071 11088 11093 ", " " cp " ") || (cp >= 126976 && cp <= 262141)) ? 2 : 1
            }
        }
        function rep(s, n,   r) { r = ""; while (n-- > 0) r = r s; return r }
        function rule(   j, o) { o = "+"; for (j = 1; j <= nc; j++) o = o rep("-", w[j] + 2) "+"; printf "  %s\n", o }
        BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
        { for (j = 1; j <= 8; j++) { scan($j); t[NR, j] = T; d[NR, j] = W; if (W > w[j]) w[j] = W } }
        END {
            for (nc = 8; nc > 4; nc--) { tot = 3; for (j = 1; j <= nc; j++) tot += w[j] + 3; if (cols + 0 < 20 || tot <= cols) break }
            rule()
            for (i = 1; i <= NR; i++) {
                o = ""
                for (j = 1; j <= nc; j++) o = o "| " t[i, j] rep(" ", w[j] - d[i, j]) " "
                printf "  %s|\n", o
                if (i == 1) rule()
            }
            rule()
        }' >&2
}

node_at() {  # 显示序号 -> 编号
    case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac
    nodes | sed -n "$1p" | grep .
}

pick_node() {  # 提示语 [序号]。只有一个节点时直接选中
    if [ "$(node_count)" = 1 ]; then use_node "$(nodes)"; return 0; fi
    _k="${2:-}"
    if [ -z "$_k" ]; then
        show_nodes
        printf '  %s（序号，回车取消）: ' "$1" >&2
        read -r _k || _k=""
        [ -n "$_k" ] || { info "已取消"; return 1; }
    fi
    _k2=$(node_at "$_k") || { err "没有序号为 $_k 的节点"; return 1; }
    use_node "$_k2"
}

use_node 1

write_settings() {  # 端口 名称。其余设置保留
    { printf 'port=%s\nname=%s\n' "$1" "$2"; grep -v '^port=\|^name=' "$SETTINGS" 2>/dev/null; } >"$SETTINGS.new"
    mv -f "$SETTINGS.new" "$SETTINGS"
}

set_setting() {  # 键 值，值为空或 0 则删除
    { grep -v "^$1=" "$SETTINGS" 2>/dev/null; case "$2" in ''|0) ;; *) printf '%s=%s\n' "$1" "$2" ;; esac; } >"$SETTINGS.new"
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
    if (_self=$N; for _e in $(nodes); do use_node "$_e"; [ "$N" = "$_self" ] || node_name; done) | grep -Fxq -- "$N_NAME"; then
        err "已有节点叫「$N_NAME」，请换一个名称"; return 1
    fi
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

# 把本节点的上传限速、多路径数、传输方式和 FEC 写进配置。更换接入码后也会重新套用
tune_conf() {  # 文件
    _up=$(setting up 0); _pt=$(setting paths 0); _tr=$(setting transport udp)
    sed -i "s/^transport = .*/transport = \"$_tr\"/" "$1" || return 1
    sed -i '/^max-rate = /d' "$1" || return 1
    [ "$_pt" = 0 ] || sed -i "s/^paths = .*/paths = $_pt/" "$1" || return 1
    case "$(setting fec)" in on) _fc=true ;; off) _fc=false ;; *) _fc="" ;; esac
    [ -z "$_fc" ] || sed -i "/^\[fec\]/,/^enabled = /s/^enabled = .*/enabled = $_fc/" "$1" || return 1
    [ "$_up" = 0 ] || sed -i "s/^paths = .*/&\\
max-rate = \"${_up}M\"/" "$1"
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
up_port() { ! listening "$(socks_port)" || socks_port; }

fetch_direct() {  # curl 参数...
    curl -fsSL --connect-timeout 10 -m 30 "$@" 2>/dev/null && return 0
    [ -x "$BIN" ] || return 1
    _sp=$(each_active up_port | head -n 1)
    [ -n "$_sp" ] && curl -fsSL --connect-timeout 10 -m 30 --socks5-hostname "127.0.0.1:$_sp" "$@" 2>/dev/null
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
    local conf id user dir want
    [ -x "$BIN" ] || return 1
    # 默认只有 208 KB，高速下载时瞬间到达的数据放不下。上游建议 4–8 MB
    [ "\$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo 8388608)" -ge 8388608 ] ||
        { echo 8388608 >/proc/sys/net/core/rmem_max; } 2>/dev/null
    for conf in "$ETC/yamabiko.toml" "$ETC"/nodes/*/yamabiko.toml; do
        [ -f "\$conf" ] || continue
        grep -qx 'off=1' "\${conf%/*}/settings" 2>/dev/null && continue
        id="\${conf%/yamabiko.toml}"; id="\${id##*/}"
        case "\$id" in [0-9]*) ;; *) id=1 ;; esac
        # fake-TCP 要用原始套接字，只有这种节点以 root 运行，其余为 nobody。所属组不变
        user=nobody; ! grep -q '^transport = "faketcp' "\$conf" || user=root
        # 状态接口和线路记录放在内存里。目录建不了就不写 control，否则 yamabiko 不肯启动
        dir="$RUN/\$id"; want=""
        mkdir -p "\$dir" && chmod 755 "$RUN" && chmod 700 "\$dir" && chown -R "\$user:nogroup" "\$dir" && want="control = \"unix:\$dir/ctl.sock\""
        if [ "\$(grep '^control = ' "\$conf")" != "\$want" ]; then
            ( umask 077; awk -v w="\$want" '/^control = / { next } { print } /^transport = / && w { print w }' "\$conf" >"\$conf.new" ) &&
                [ -s "\$conf.new" ] && cat "\$conf.new" >"\$conf"
            rm -f "\$conf.new"
        fi
        procd_open_instance "node\$id"
        procd_set_param command "$BIN" -config "\$conf"
        # gid 65534：OpenClash 的规则跳过该组，yamabiko 到 VPS 的流量不会再被代理一次
        procd_set_param user "\$user"
        procd_set_param group nogroup
        procd_set_param env XDG_CACHE_HOME="\$dir"
        procd_set_param limits nofile="65535 65535"
        procd_set_param respawn 3600 5 0
        procd_set_param no_new_privs 1
        procd_set_param stdout 1
        procd_set_param stderr 1
        procd_close_instance
    done
    [ ! -x "$SELF" ] || "$SELF" limits >/dev/null 2>&1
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

# 有一个节点在监听即可。其余的可能只是对应的 VPS 连不上
any_listen() {
    for _e in $(active_nodes); do ( use_node "$_e"; wait_listen ) && return 0; done
    return 1
}

down_nodes() { listening "$(socks_port)" || quoted_name; }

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
    # 其他程序清空过防火墙规则时补回限速
    [ -z "$(each_active limit_rules)" ] || nft list table inet "$NFT_TABLE" >/dev/null 2>&1 || apply_limits
    for _e in $(active_nodes); do ( use_node "$_e"; watch_node ) & done
    wait
}

watch_node() {
    _fails=0; _limit=3
    [ ! -f "$STATE" ] || read -r _fails _limit <"$STATE"
    case "$_fails" in ''|*[!0-9]*) _fails=0 ;; esac
    case "$_limit" in ''|*[!0-9]*) _limit=3 ;; esac
    if probe; then
        [ ! -f "$STATE" ] || { logger -t "$NAME" "节点「$NODE」已恢复"; rm -f "$STATE"; }
        return 0
    fi
    _fails=$((_fails + 1))
    if [ "$_fails" -ge "$_limit" ]; then
        logger -t "$NAME" "节点「$NODE」连续 $_fails 次无法访问外网，重启它的 yamabiko"
        restart_node
        _fails=0; _limit=$((_limit * 2)); [ "$_limit" -le 24 ] || _limit=24
    fi
    printf '%s %s\n' "$_fails" "$_limit" >"$STATE"
}

# 多节点时只结束本节点的进程，由 procd 在 5 秒后拉起，不影响其他节点
restart_node() {
    if [ "$(node_count)" -gt 1 ] && _pid=$(pgrep -f "^$BIN -config $CONF\$" 2>/dev/null) && [ -n "$_pid" ]; then
        # shellcheck disable=SC2086
        kill -9 $_pid
    else
        "$INIT" restart
    fi
}

#── 限速 ─────────────────────────────────────────────────────────────────────
limit_text() {
    _t1=$(setting down 0); _t2=$(setting up 0); _t3=$(setting conn 0); _o=""
    [ "$_t1" = 0 ] || _o="$_o 下载≤${_t1}M"
    [ "$_t2" = 0 ] || _o="$_o 上传≤${_t2}M"
    [ "$_t3" = 0 ] || _o="$_o 新连接≤${_t3}/秒"
    _o="${_o:- 不限速}"
    case "$(setting transport udp)" in faketcp) _o="$_o · TCP 伪装" ;; faketcp-auto) _o="$_o · 自动传输" ;; esac
    printf '%s' "$_o" | sed 's/^ //'
}

limit_rules() {
    _pn=$(socks_port); _dn=$(setting down 0); _cn=$(setting conn 0)
    if [ "$_dn" != 0 ]; then
        _bu=$((_dn * 122 / 50)); [ "$_bu" -ge 256 ] || _bu=256
        # 1 Mbit/s = 122 KiB/s
        printf '    oifname "lo" tcp sport %s limit rate over %s kbytes/second burst %s kbytes drop\n' "$_pn" $((_dn * 122)) "$_bu"
    fi
    [ "$_cn" = 0 ] || printf '    oifname "lo" tcp dport %s tcp flags & (syn | ack) == syn limit rate over %s/second burst %s packets drop\n' "$_pn" "$_cn" $((_cn * 2))
}

apply_limits() {
    _rules=$(each_active limit_rules)
    if ! has nft; then
        [ -z "$_rules" ] || { err "系统没有 nft（OpenWrt 22.03 起自带），下载限速和新连接限制不可用"; return 1; }
        return 0
    fi
    # 先声明再删除，保证表不存在时也不报错；整段一次生效
    {
        printf 'table inet %s {}\ndelete table inet %s\n' "$NFT_TABLE" "$NFT_TABLE"
        [ -z "$_rules" ] || printf 'table inet %s {\n  chain node_limit {\n    type filter hook output priority 0; policy accept;\n%s\n  }\n}\n' "$NFT_TABLE" "$_rules"
    } | nft -f - 2>/dev/null || { err "写入限速规则失败，固件可能缺少 nftables 的 limit 支持"; return 1; }
}

is_limit() {  # 值 上限
    case "$1" in 0) return 0 ;; ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#1}" -le 5 ] && [ "$1" -le "$2" ]
}

ask_limit() {  # 提示 当前值 上限 -> L_VAL，直接回车则为空，表示不改
    while :; do
        printf '  %s [%s]: ' "$1" "$2" >&2
        read -r L_VAL || L_VAL=""
        [ -n "$L_VAL" ] || return 0
        is_limit "$L_VAL" "$3" && return 0
        err "请输入 0–$3 的整数"
    done
}

conf_fec() { sed -n '/^\[fec\]/,/^enabled = /s/^enabled = //p' "$CONF"; }   # true 或 false

conf_paths() { _cp=$(sed -n 's/^paths = //p' "$CONF"); printf '%s\n' "${_cp:-1}"; }

tr_name() { case "$1" in faketcp) echo "TCP 伪装" ;; faketcp-auto) echo "自动" ;; *) echo UDP ;; esac; }

# 换传输方式后重启节点。先用 start 让 procd 换成对应的用户，再确保进程读到新配置
apply_transport() {  # 原来的方式
    "$INIT" start; restart_node; sleep 1
    if wait_listen && probe_wait 25; then return 0; fi
    err "「$NODE」用 $(tr_name "$(setting transport udp)") 连不上，正在换回 $(tr_name "$1")"
    info "请确认 VPS 已执行 mb --tsubasa transport auto，并在安全组（NAT 机为端口映射）放行同一端口的 TCP"
    if [ "$1" = udp ]; then set_setting transport ""; else set_setting transport "$1"; fi
    tune_conf "$CONF"; "$INIT" start; restart_node; sleep 1; wait_listen
    return 1
}

do_limit() {  # [序号...|all] [off | down= up= conn= paths= transport= fec=]。没提到的项目各节点保持原样
    need_installed || return 1
    _tg=""
    while [ $# -gt 0 ]; do case "$1" in all|a|[0-9]*) _tg="$_tg $1"; shift ;; *) break ;; esac; done
    if [ -z "$_tg" ] && [ $# = 0 ] && [ "$(node_count)" -gt 1 ]; then
        show_nodes
        printf '  设置哪些节点（序号，可多个，a 表示全部，回车取消）: ' >&2
        read -r _tg || _tg=""
        [ -n "$_tg" ] || { info "已取消"; return 0; }
    fi
    _ids=""
    case " $_tg " in
        "  "|*" a "*|*" all "*) _ids=$(nodes) ;;
        *) for _k in $_tg; do _k2=$(node_at "$_k") || { err "没有序号为 $_k 的节点"; return 1; }; _ids="$_ids $_k2"; done ;;
    esac
    N_down=; N_up=; N_conn=; N_paths=; N_tr=; N_fec=
    if [ $# = 0 ]; then
        # shellcheck disable=SC2086
        set -- $_ids
        if [ $# = 1 ]; then
            use_node "$1"; _d1=$(setting down 0); _d2=$(setting up 0); _d3=$(setting conn 0); _d4=$(conf_paths)
            case "$(setting transport udp)" in faketcp) _d5=2 ;; faketcp-auto) _d5=3 ;; *) _d5=1 ;; esac
        else _d1=不变; _d2=不变; _d3=不变; _d4=不变; _d5=不变; fi
        set --
        info "每个节点单独计算，单位 Mbit/s，0 表示不限，回车保留当前值"
        ask_limit "下载限速" "$_d1" 10000; N_down=$L_VAL
        ask_limit "上传限速" "$_d2" 10000; N_up=$L_VAL
        ask_limit "每秒最多新建连接数（家用建议 50–200）" "$_d3" 10000; N_conn=$L_VAL
        while :; do ask_limit "多路径数 paths（1–8，一般用 2–3）" "$_d4" 8; [ "$L_VAL" = 0 ] || break; done
        N_paths=$L_VAL
        info "传输方式：1 UDP（默认）  2 TCP 伪装（运营商限制 UDP 时用）  3 自动选择。2 和 3 需要 VPS 先执行 mb --tsubasa transport auto"
        while :; do ask_limit "传输方式" "$_d5" 3; [ "$L_VAL" = 0 ] || break; done
        case "$L_VAL" in 1) N_tr=udp ;; 2) N_tr=faketcp ;; 3) N_tr=faketcp-auto ;; esac
    fi
    for _kv in "$@"; do
        case "$_kv" in *=) err "$_kv 缺少数值"; return 1 ;; esac
        case "$_kv" in
            off) N_down=0; N_up=0; N_conn=0 ;;
            down=*) N_down=${_kv#*=} ;; up=*) N_up=${_kv#*=} ;; conn=*) N_conn=${_kv#*=} ;; paths=*) N_paths=${_kv#*=} ;;
            transport=udp) N_tr=udp ;; transport=tcp) N_tr=faketcp ;; transport=auto) N_tr=faketcp-auto ;;
            fec=on|fec=off) N_fec=${_kv#*=} ;;
            *) err "不认识的参数 $_kv，可用 down= up= conn= paths= fec=on|off transport=udp|tcp|auto 或 off"; return 1 ;;
        esac
    done
    is_limit "${N_down:-0}" 10000 && is_limit "${N_up:-0}" 10000 && is_limit "${N_conn:-0}" 10000 && is_limit "${N_paths:-1}" 8 && [ "$N_paths" != 0 ] || {
        err "数值无效：速度和连接数为 0–10000 的整数，paths 为 1–8"; return 1; }
    [ "${N_down:-0}${N_conn:-0}" = 00 ] || has nft || { err "系统没有 nft（OpenWrt 22.03 起自带），只能设置上传限速和 paths"; return 1; }
    _ret=0
    for _id in $_ids; do
        use_node "$_id"
        _otr=$(setting transport udp); _ntr=${N_tr:-$_otr}
        [ -z "$N_tr" ] || if [ "$N_tr" = udp ]; then set_setting transport ""; else set_setting transport "$N_tr"; fi
        [ -z "$N_down" ] || set_setting down "$N_down"
        [ -z "$N_up" ] || set_setting up "$N_up"
        [ -z "$N_conn" ] || set_setting conn "$N_conn"
        [ -z "$N_paths" ] || [ "$N_paths" = "$(conf_paths)" ] || set_setting paths "$N_paths"
        if [ -n "$N_fec" ]; then
            # 脚本以前不改 FEC，所以没设置过又是关闭的，说明接入码里就是关闭，即 VPS 没开
            [ -n "$(setting fec)" ] || [ "$(conf_fec)" != false ] || set_setting vpsfec off
            set_setting fec "$N_fec"
        fi
        _old_conf=$(cat "$CONF"); tune_conf "$CONF" || return 1
        # 上传限速、paths 和 FEC 写在配置里，改动后要重启该节点。下载和连接限制立即生效
        if [ "$_old_conf" != "$(cat "$CONF")" ] && [ ! -f "$ETC/stopped" ] && ! is_off; then
            info "正在重启节点「$NODE」"
            if [ "$_otr" != "$_ntr" ]; then apply_transport "$_otr" || _ret=1
            else restart_node; sleep 1; wait_listen || warn "节点「$NODE」没有就绪，请稍后查看状态"; fi
        fi
        ok "「$NODE」$(limit_text)，paths $(conf_paths)，FEC $(onoff "$(conf_fec)")"
    done
    apply_limits && return $_ret
}

do_paths() {  # [数量] [序号...|all]，默认全部节点
    need_installed || return 1
    _np="${1:-}"; [ $# = 0 ] || shift
    if [ -z "$_np" ]; then
        show_nodes
        info "每条 path 是到 VPS 的一条 UDP 连接。一般用 2–4，线路不丢包时加多没有好处"
        while :; do ask_limit "统一设为几条（1–8，回车取消）" "不变" 8; [ "$L_VAL" = 0 ] || break; done
        _np=$L_VAL
        [ -n "$_np" ] || { info "已取消"; return 0; }
        if [ "$(node_count)" -gt 1 ]; then
            printf '  用于哪些节点（序号，可多个，回车为全部）: ' >&2
            read -r _ps || _ps=""
            # shellcheck disable=SC2086
            set -f; set -- $_ps; set +f
        fi
    fi
    [ $# -gt 0 ] || set -- all
    for _k in "$@"; do case "$_k" in all|a) ;; ''|*[!0-9]*) err "没有序号为 $_k 的节点"; return 1 ;; esac; done
    do_limit "$@" "paths=$_np"
}

#── FEC ──────────────────────────────────────────────────────────────────────
# FEC 要两端都开才有用，并且只管 UDP（游戏、通话、QUIC）。网页和下载的 TCP 走流模式，自带另一套修复
onoff() { if [ "$1" = true ]; then echo 开; else echo 关; fi; }

fec_read() {  # 从状态接口读本次运行的累计值 -> F_GOT 收到 UDP 包 F_FIX 补回 F_LOSS 线路丢包%
    F_GOT=; F_FIX=; F_LOSS=
    [ -S "$RUN/$N/ctl.sock" ] || return 1
    _fs=$(curl -q -s -m 3 --unix-socket "$RUN/$N/ctl.sock" http://localhost/status 2>/dev/null | tr -d ' ",' | awk -F: '
        /^loss_pct:/ && l == "" { l = $2 } /^delivered:/ && d == "" { d = $2 } /^recovered:/ && r == "" { r = $2 }
        END { if (d ~ /^[0-9]+$/ && r ~ /^[0-9]+$/ && l ~ /^[0-9.e+-]+$/) printf "%d %d %.1f", d, r, l }')
    [ -n "$_fs" ] || return 1
    read -r F_GOT F_FIX F_LOSS <<EOF
$_fs
EOF
}

fec_base() { ! fec_read || printf '%s %s %s\n' "$N" "$F_GOT" "$F_FIX"; }

fec_row() {  # [测试前的数值文件]。给出文件时只显示这次测试的增量
    if [ -n "${1:-}" ]; then case " $FEC_IDS " in *" $N "*) ;; *) return 0 ;; esac; fi
    _fn=$(onoff "$(conf_fec)"); _fv=开; [ "$(setting vpsfec)" != off ] || _fv=关
    if is_off || [ -f "$ETC/stopped" ]; then _ft="\033[90m未运行\033[0m"
    elif ! fec_read; then _ft="\033[90m读不到数据\033[0m"
    else
        if [ -n "${1:-}" ] && read -r _b1 _b2 <<EOF
$(sed -n "s/^$N //p" "$1")
EOF
        then [ "${_b1:-0}" -gt "$F_GOT" ] || { F_GOT=$((F_GOT - ${_b1:-0})); F_FIX=$((F_FIX - ${_b2:-0})); }; fi
        if [ "$F_FIX" -gt 0 ]; then
            _ft="\033[32m正常工作\033[0m"
            # 补回过包，说明 VPS 也开着
            if [ "$_fv" = 关 ]; then _fv=开; set_setting vpsfec ""; fi
        elif [ "$_fn" = 关 ] || [ "$_fv" = 关 ]; then _ft="\033[33m未启用\033[0m"; F_LOSS=    # 不开 FEC 时程序不统计丢包
        elif [ "$F_GOT" -lt 100 ]; then _ft="\033[90mUDP 太少，看不出\033[0m"
        elif awk -v l="$F_LOSS" 'BEGIN { exit !(l < 0.5) }'; then _ft="没看到丢包，没补包"
        elif [ "$F_GOT" -lt 300 ]; then _ft="\033[90mUDP 太少，看不出\033[0m"
        else _ft="\033[31m没起作用\033[0m"; fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%b\n' "$POS" "$NODE" "$_fn" "$_fv" "${F_GOT:--}" "${F_FIX:--}" "$([ -z "$F_LOSS" ] && echo - || echo "$F_LOSS%")" "$_ft"
}

fec_table() { { printf '#\t节点\t路由器\tVPS\t收到UDP\t补回\t线路丢包\tFEC\n'; each_node fec_row "${1:-}"; } | draw_table; }

fec_ready() {  # 旧版脚本启动的进程没有状态接口，重启一次才有
    [ ! -f "$ETC/stopped" ] || { err "服务处于停止状态，请先执行 $NAME start"; return 1; }
    _miss=""; for _id in $(active_nodes); do [ -S "$RUN/$_id/ctl.sock" ] || _miss=1; done
    [ -n "$_miss" ] || return 0
    ask_yes "读取 FEC 数据需要先重启一次节点（断开几秒，以后不用）?" || return 1
    "$INIT" restart; any_listen || { err "启动失败，请查看日志"; return 1; }
    for _id in $(active_nodes); do ( use_node "$_id"; wait_listen ) || :; done
}

# 经各节点发 DNS 查询（UDP），由 OpenClash 内核转成 SOCKS5。每个节点约 400 个包，只在测试时运行几十秒
fec_traffic() (  # 节点编号...
    _core=$(oc_core) && has nslookup || return 1
    _d=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    _mp=""; trap '[ -z "$_mp" ] || kill "$_mp" 2>/dev/null; rm -rf "$_d"' EXIT
    trap 'exit 1' INT TERM
    {
        printf 'mode: rule\nlog-level: silent\nipv6: false\nproxies:\n'
        for _id in "$@"; do use_node "$_id"; printf '  - {name: n%s, type: socks5, server: 127.0.0.1, port: %s, udp: true}\n' "$_id" "$(socks_port)"; done
        printf 'tunnels:\n'
        for _id in "$@"; do printf '  - {network: [udp], address: "127.0.0.1:%s", target: "%s:53", proxy: n%s}\n' $((FEC_PORT + _id)) "${TR_FEC_DNS:-1.1.1.1}" "$_id"; done
        printf 'rules: ["MATCH,DIRECT"]\n'
    } >"$_d/config.yaml"
    "$_core" -d "$_d" -f "$_d/config.yaml" >/dev/null 2>&1 &
    _mp=$!
    sleep 3; kill -0 "$_mp" 2>/dev/null || return 1
    _end=$(($(date +%s) + 60)); _i=0
    while [ "$_i" -lt 20 ] && [ "$(date +%s)" -lt "$_end" ]; do
        _i=$((_i + 1)); _ps=""
        for _id in "$@"; do
            for _j in 1 2 3 4 5 6 7 8 9 10; do
                nslookup example.com "127.0.0.1:$((FEC_PORT + _id))" >/dev/null 2>&1 &
                _ps="$_ps $!"
            done
        done
        # shellcheck disable=SC2086
        wait $_ps
    done
    return 0
)

fec_test() {  # [序号...]，默认全部启用的节点
    fec_ready || return 1
    FEC_IDS=""
    if [ $# = 0 ] || [ "$1" = all ]; then FEC_IDS=$(active_nodes | tr '\n' ' ')
    else for _k in "$@"; do
        _k2=$(node_at "$_k") || { err "没有序号为 $_k 的节点"; return 1; }
        active_nodes | grep -Fxq "$_k2" || { err "序号 $_k 的节点已停用"; return 1; }
        FEC_IDS="$FEC_IDS$_k2 "
    done; fi
    _bf=$(mktemp "$R/tmp/$NAME.XXXXXX") || return 1
    each_active fec_base >"$_bf"
    info "正在经各节点收发 UDP 测试包，最多 1 分钟"
    # shellcheck disable=SC2086
    if ! fec_traffic $FEC_IDS; then
        rm -f "$_bf"
        warn "找不到 OpenClash 内核或内核没能启动，不能自动发送测试包"
        info "可以让 speed.cloudflare.com 走要测的节点，用浏览器打开它测完（含 UDP 丢包测试），再执行 $NAME fec 查看"
        return 1
    fi
    sleep 1; fec_table "$_bf"; rm -f "$_bf"
    info "没丢包时不会补包，可在晚上高峰再测。若确定线路丢包却没补，在 VPS 上用 mb --tsubasa fec 看是否开启"
    fec_note
}

fec_note() {
    info "FEC 只管 UDP（游戏、通话等）。网页和下载走 TCP，有自带的修复，不受这个开关影响"
    _vo=""; for _id in $(nodes); do use_node "$_id"; [ "$(setting vpsfec)" != off ] || _vo="$_vo「$NODE」"; done
    use_node 1
    [ -z "$_vo" ] || warn "${_vo}的 VPS 没开 FEC，路由器这端单独开没有用。请在 VPS 上执行 mb --tsubasa fec on"
}

do_fec() {  # [show | test | on | off] [序号...|all]
    need_installed || return 1
    _fa="${1:-show}"; [ $# = 0 ] || shift
    for _k in "$@"; do case "$_k" in all|a) ;; ''|*[!0-9]*) err "没有序号为 $_k 的节点"; return 1 ;; esac; done
    case "$_fa" in
        show) fec_ready || return 1; fec_table; info "数值从节点启动时累计。要马上确认是否生效，用 $NAME fec test"; fec_note ;;
        test) fec_test "$@" ;;
        on|off)
            [ $# -gt 0 ] || set -- all
            do_limit "$@" "fec=$_fa" || return 1
            fec_note ;;
        *) err "用法: $NAME fec [show | test [序号...] | on [序号...] | off [序号...]]"; return 1 ;;
    esac
}

menu_paths() {
    need_installed || return 1
    printf '  1 统一设置 paths        2 查看 FEC 状态        3 测试 FEC 是否生效\n' >&2
    printf '  4 全部开启 FEC          5 全部关闭 FEC         6 只改部分节点的 FEC\n  请选择（回车取消）: ' >&2
    read -r _m2 || return 0
    case "$_m2" in
        1) do_paths ;; 2) do_fec show ;; 3) do_fec test ;; 4) do_fec on ;; 5) do_fec off ;;
        6)
            show_nodes
            printf '  哪些节点（序号，可多个，回车取消）: ' >&2; read -r _ps || _ps=""
            [ -n "$_ps" ] || return 0
            printf '  1 开启  2 关闭: ' >&2; read -r _m2 || return 0
            # shellcheck disable=SC2086
            set -f; set -- $_ps; set +f
            case "$_m2" in 1) do_fec on "$@" ;; 2) do_fec off "$@" ;; *) info "已取消" ;; esac ;;
    esac
}

#── OpenClash 负载均衡组 ─────────────────────────────────────────────────────
# $ETC/pools 每行一个组："site|conn 编号,编号,... 名称"。由内核的 load-balance 组实现，
# 复用已有的节点进程，不增加常驻进程。编号是节点编号，不是显示序号。
POOLS="$ETC/pools"

pool_count() { if [ -f "$POOLS" ]; then grep -c . "$POOLS"; else echo 0; fi; }
pool_kind() { if [ "$1" = site ]; then echo 按网站分担; else echo 按连接分担; fi; }

pool_nodes() {  # 编号列表 命令...  只对启用的节点，按显示顺序
    _pi=",$1,"; shift
    for _pe in $(active_nodes); do case "$_pi" in *",$_pe,"*) ( use_node "$_pe"; "$@" ) ;; esac; done
}

pool_each() {  # 命令...  参数后面追加：类型 编号列表 名称。没有启用节点的组跳过：空组会变成直连
    [ -f "$POOLS" ] || return 0
    while read -r _pm _pl2 _pn; do
        [ -n "$_pn" ] && [ -n "$(pool_nodes "$_pl2" node_name)" ] || continue
        "$@" "$_pm" "$_pl2" "$_pn"
    done <"$POOLS"
}

country_of() {  # 每行一个名称 -> 开头国旗对应的国家代码，没有国旗则为 -
    LC_ALL=C awk 'BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
        function letter(p) { return substr($0, p, 3) == sprintf("%c%c%c", 240, 159, 135) ? ord[substr($0, p + 3, 1)] - 101 : 0 }
        { a = letter(1); b = letter(5); if (a > 64 && a < 91 && b > 64 && b < 91) printf "%c%c\n", a, b; else print "-" }'
}

pool_name() { printf "'%s', " "$3"; }

pool_ruby() {
    if [ "$1" = site ]; then _st=consistent-hashing; else _st=round-robin; fi
    printf "{'name' => '%s', 'type' => 'load-balance', 'strategy' => '%s', 'use' => ['%s'], 'filter' => '^%s\$', 'url' => 'http://www.gstatic.com/generate_204', 'interval' => 300, 'empty-fallback' => 'REJECT'}, " \
        "$3" "$_st" "$PROVIDER" "$(name_regex "$(pool_nodes "$2" node_name)")"
}

pool_drop() {  # 被删的编号 [补位的编号，改为 1]
    [ -f "$POOLS" ] || return 0
    awk -v gone="$1" -v move="${2:-}" '{
        n = split($2, a, ","); o = ""
        for (i = 1; i <= n; i++) if (a[i] != gone) o = o (o == "" ? "" : ",") (a[i] == move ? 1 : a[i])
        if (o != "") { $2 = o; print } }' "$POOLS" >"$POOLS.new" && mv -f "$POOLS.new" "$POOLS"
    [ -s "$POOLS" ] || rm -f "$POOLS"
}

pool_list() {
    _pc=0
    [ ! -f "$POOLS" ] || while read -r _pm _pl2 _pn; do
        _pc=$((_pc + 1)); _pq=$(pool_nodes "$_pl2" quoted_name)
        printf '  %s. %s   %s   %s\n' "$_pc" "$_pn" "$(pool_kind "$_pm")" "${_pq:-节点都已停用，暂不生效}" >&2
    done <"$POOLS"
}

pool_apply() {
    if ! oc_attached; then info "尚未接入 OpenClash，接入后生效：菜单 7，或 $NAME openclash"; return 0; fi
    do_openclash "$(oc_group)"
}

pool_add() {  # 类型 序号...  [name=名称]
    _pm="$1"; shift; _ids=""; _nm=""; _fl=""
    for _k in "$@"; do
        case "$_k" in name=*) _nm=${_k#*=}; continue ;; esac
        if [ "$_k" = all ] || [ "$_k" = a ]; then _ids=$(active_nodes | tr '\n' ',' | sed 's/,$//'); continue; fi
        _k2=$(node_at "$_k") || { err "没有序号为 $_k 的节点"; return 1; }
        case ",$_ids," in *",$_k2,"*) ;; *) _ids="$_ids${_ids:+,}$_k2" ;; esac
    done
    [ "$(pool_nodes "$_ids" node_name | grep -c .)" -ge 2 ] || { err "至少要选两个启用的节点"; return 1; }
    # 名称开头的国旗都相同时沿用
    _fl=$(pool_nodes "$_ids" node_name | country_of | sort -u)
    case "$_fl" in [A-Z][A-Z]) _fl=$(flag "$_fl") ;; *) _fl=""; warn "所选节点看起来不在同一个国家。网站可能看到不同国家的 IP，要求重新登录" ;; esac
    _df="${_fl:+$_fl }Tsubasa $(if [ "$_pm" = site ]; then echo 均衡; else echo 聚合; fi)"
    if [ -z "$_nm" ]; then printf '  组的名称 [%s]: ' "$_df" >&2; read -r _nm || _nm=""; fi
    N=0; parse_name "${_nm:-$_df}" || return 1
    if [ -f "$POOLS" ] && cut -d ' ' -f 3- "$POOLS" | grep -Fxq -- "$N_NAME"; then err "已有同名的组「$N_NAME」"; return 1; fi
    printf '%s %s %s\n' "$_pm" "$_ids" "$N_NAME" >>"$POOLS" || return 1
    ok "已添加「$N_NAME」：$(pool_kind "$_pm")，$(pool_nodes "$_ids" quoted_name)"
    pool_apply
}

do_balance() {  # [list | add site|conn 序号... [name=] | del 序号]
    need_installed || return 1
    case "${1:-}" in
        list) if [ "$(pool_count)" = 0 ]; then info "还没有负载均衡组"; else pool_list; fi; return 0 ;;
        add)
            shift; _k="${1:-}"; [ $# = 0 ] || shift
            case "$_k" in site|conn) pool_add "$_k" "$@" ;; *) err "用法: $NAME balance add site|conn 序号... [name=名称]"; return 1 ;; esac
            return ;;
        del)
            case "${2:-}" in ''|*[!0-9]*|0*) err "用法: $NAME balance del 序号"; return 1 ;; esac
            [ "$2" -le "$(pool_count)" ] || { err "没有序号为 $2 的组"; return 1; }
            _pn=$(sed -n "$2p" "$POOLS" | cut -d ' ' -f 3-)
            sed -i "$2d" "$POOLS" || return 1; [ -s "$POOLS" ] || rm -f "$POOLS"
            if [ -f "$ROUTES" ] && awk -v t="pool:$_pn" '{ x = $0; sub(/^[^ ]* [^ ]* /, "", x); if (x == t) f = 1 } END { exit !f }' "$ROUTES"; then
                awk -v t="pool:$_pn" '{ x = $0; sub(/^[^ ]* [^ ]* /, "", x); if (x != t) print }' "$ROUTES" >"$ROUTES.new" && mv -f "$ROUTES.new" "$ROUTES"
                [ -s "$ROUTES" ] || rm -f "$ROUTES"
                info "指向这个组的网站分流也已删除"
            fi
            ok "已删除「$_pn」，节点不受影响"; pool_apply; return ;;
        '') ;;
        *) err "用法: $NAME balance [list | add site|conn 序号... | del 序号]"; return 1 ;;
    esac
    [ "$(node_count)" -gt 1 ] || { info "只有一个节点，不需要负载均衡"; return 0; }
    info "把几个节点合成 OpenClash 里的一个选项，流量由它们分担"
    if [ "$(pool_count)" != 0 ]; then
        pool_list
        printf '  1 新增  2 删除  回车返回: ' >&2; read -r _k || _k=""
        case "$_k" in
            1) ;;
            2) printf '  删除第几个: ' >&2; read -r _k || _k=""; do_balance del "$_k"; return ;;
            *) return 0 ;;
        esac
    fi
    show_nodes
    printf '  用哪些节点（序号，用空格隔开，建议选同一国家，回车取消）: ' >&2; read -r _ps || _ps=""
    [ -n "$_ps" ] || { info "已取消"; return 0; }
    info "1 按网站分担：同一网站固定走一台，适合日常使用。2 按连接分担：每条连接轮流走各台，多线程下载可叠加带宽，但网站会看到多个 IP"
    printf '  选择 [1]: ' >&2; read -r _k || _k=""
    case "${_k:-1}" in 1) _k=site ;; 2) _k=conn ;; *) err "无效选择"; return 1 ;; esac
    # shellcheck disable=SC2086
    set -f; set -- $_ps; set +f
    pool_add "$_k" "$@"
}

#── 网站分流 ─────────────────────────────────────────────────────────────────
# $ETC/routes 每行一条："domain|geo 值 node:编号|pool:组名"。规则放在最前面。
# 规则不能直接指向提供者里的节点，每个用到的节点各建一个隐藏的策略组。
ROUTES="$ETC/routes"
GEO_NAMES="netflix disney hbo primevideo youtube spotify tiktok openai anthropic category-ai-chat-!cn google telegram twitter facebook instagram github steam paypal"

route_count() { if [ -f "$ROUTES" ]; then grep -c . "$ROUTES"; else echo 0; fi; }

route_target() {  # 目标 -> 规则里写的策略组名。节点停用或组不存在时失败，该条规则不写入
    case "$1" in
        node:*) active_nodes | grep -Fxq "${1#node:}" && ( use_node "${1#node:}"; printf '%s 分流 %s\n' "$PROVIDER" "$NODE" ) ;;
        pool:*) pool_each pool_plain | grep -Fxe "${1#pool:}" ;;
    esac
}

pool_plain() { printf '%s\n' "$3"; }

route_label() {  # 目标 -> 显示名称
    case "$1" in
        node:*) ( use_node "${1#node:}"; printf '节点「%s」' "$NODE"; ! is_off || printf '（已停用，暂不生效）' ) ;;
        pool:*) printf '均衡组「%s」' "${1#pool:}"; route_target "$1" >/dev/null || printf '（没有启用的节点，暂不生效）' ;;
    esac
}

route_rules() {
    [ -f "$ROUTES" ] || return 0
    while read -r _rk _rv _rt; do
        _rg=$(route_target "$_rt") || continue
        if [ "$_rk" = geo ]; then _rk=GEOSITE; else _rk=DOMAIN-SUFFIX; fi
        printf "'%s,%s,%s', " "$_rk" "$_rv" "$_rg"
    done <"$ROUTES"
}

route_groups() {  # 每个用到的节点一个策略组
    [ -f "$ROUTES" ] || return 0
    sed -n 's/^[a-z]* [^ ]* node:\([0-9]*\)$/\1/p' "$ROUTES" | sort -un | while read -r _re; do
        _rg=$(route_target "node:$_re") || continue
        printf "{'name' => '%s', 'type' => 'select', 'use' => ['%s'], 'filter' => '^%s\$', 'hidden' => true, 'empty-fallback' => 'REJECT'}, " \
            "$_rg" "$PROVIDER" "$(use_node "$_re"; name_regex "$NODE")"
    done
}

route_drop() {  # 被删的节点编号 [补位的编号，改为 1]
    [ -f "$ROUTES" ] || return 0
    awk -v gone="node:$1" -v move="node:${2:-}" '$3 == gone { next } $3 == move { $3 = "node:1" } { print }' "$ROUTES" >"$ROUTES.new" && mv -f "$ROUTES.new" "$ROUTES"
    [ -s "$ROUTES" ] || rm -f "$ROUTES"
}

route_list() {
    _rc=0
    [ ! -f "$ROUTES" ] || while read -r _rk _rv _rt; do
        _rc=$((_rc + 1)); if [ "$_rk" = geo ]; then _rk="类型"; else _rk="网站"; fi
        printf '  %s. %s %s → %s\n' "$_rc" "$_rk" "$_rv" "$(route_label "$_rt")" >&2
    done <"$ROUTES"
}

geo_ok() {  # 用内核确认分类存在。写入不存在的分类会让 OpenClash 整份配置加载失败
    _gf=""; for _k3 in GeoSite.dat geosite.dat; do [ ! -s "$R/etc/openclash/$_k3" ] || { _gf="$R/etc/openclash/$_k3"; break; }; done
    [ -n "$_gf" ] || { err "找不到 OpenClash 的 GeoSite 数据，请先在 OpenClash 里更新 GeoSite 数据库，或改填网站域名"; return 1; }
    _core=$(oc_core) || { err "找不到 OpenClash 内核"; return 1; }
    _d=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    ln -s "$_gf" "$_d/GeoSite.dat"; printf "rules: ['GEOSITE,%s,DIRECT', 'MATCH,DIRECT']\n" "$1" >"$_d/config.yaml"
    _wait=""; ! has timeout || _wait="timeout 30"
    $_wait "$_core" -t -d "$_d" -f "$_d/config.yaml" >/dev/null 2>&1; _rc=$?
    rm -rf "$_d"
    [ "$_rc" = 0 ] || err "OpenClash 的分类数据里没有「$1」，请改填网站域名"
    return $_rc
}

route_spec() {  # 输入 -> "domain|geo 值"
    _sp=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#[/?].*##; s#:[0-9]*$##; s#^\*\.##; s#^www\.##; s#^\.##')
    case "$_sp" in
        ai) _sp='category-ai-chat-!cn' ;; chatgpt) _sp=openai ;; claude) _sp=anthropic ;; x) _sp=twitter ;;
    esac
    if printf '%s\n' "$_sp" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$'; then printf 'domain %s\n' "$_sp"
    elif printf '%s\n' "$_sp" | grep -Eq '^[a-z][a-z0-9!@-]{0,40}$'; then geo_ok "$_sp" && printf 'geo %s\n' "$_sp"
    else err "不认识「$1」。请填域名（如 example.com）或类型名（如 netflix）"; return 1; fi
}

route_add() {  # 目标(序号 或 b序号) 网站...
    _tg="$1"; shift
    case "$_tg" in
        b[1-9]|b[1-9][0-9])
            _pn=$(sed -n "${_tg#b}p" "$POOLS" 2>/dev/null | cut -d ' ' -f 3-)
            [ -n "$_pn" ] || { err "没有第 ${_tg#b} 个均衡组"; return 1; }
            _to="pool:$_pn" ;;
        *) _k2=$(node_at "$_tg") || { err "没有序号为 $_tg 的节点"; return 1; }; _to="node:$_k2" ;;
    esac
    [ $# -gt 0 ] || { err "请填写网站域名或类型"; return 1; }
    : >"$ROUTES.add"
    for _k in "$@"; do
        _sp=$(route_spec "$_k") || { rm -f "$ROUTES.add"; return 1; }
        grep -Fxq "$_sp" "$ROUTES.add" || printf '%s\n' "$_sp" >>"$ROUTES.add"
    done
    # 同一网站只保留最新的一条
    { [ ! -f "$ROUTES" ] || awk 'NR == FNR { n[$1 " " $2]; next } !(($1 " " $2) in n)' "$ROUTES.add" "$ROUTES"
      while read -r _sp; do printf '%s %s\n' "$_sp" "$_to"; done <"$ROUTES.add"; } >"$ROUTES.new"
    # 具体网站排在类型前面，否则会先命中类型
    { grep '^domain ' "$ROUTES.new"; grep '^geo ' "$ROUTES.new"; } >"$ROUTES"; rm -f "$ROUTES.add" "$ROUTES.new"
    ok "已设置：$* → $(route_label "$_to")"
    pool_apply
}

do_site() {  # [list | add 序号|b序号 网站... | del 序号...]
    need_installed || return 1
    case "${1:-}" in
        list) if [ "$(route_count)" = 0 ]; then info "还没有分流规则"; else route_list; fi; return 0 ;;
        add) shift; [ $# -ge 2 ] || { err "用法: $NAME site add 节点序号|b均衡组序号 网站..."; return 1; }; route_add "$@"; return ;;
        del)
            shift; [ $# -gt 0 ] || { err "用法: $NAME site del 序号..."; return 1; }
            for _k in "$@"; do
                case "$_k" in ''|*[!0-9]*|0*) err "没有第 $_k 条"; return 1 ;; esac
                [ "$_k" -le "$(route_count)" ] || { err "没有第 $_k 条"; return 1; }
            done
            awk -v del=" $* " 'index(del, " " NR " ") == 0' "$ROUTES" >"$ROUTES.new" && mv -f "$ROUTES.new" "$ROUTES"
            [ -s "$ROUTES" ] || rm -f "$ROUTES"
            ok "已删除"; pool_apply; return ;;
        '') ;;
        *) err "用法: $NAME site [list | add 序号|b序号 网站... | del 序号...]"; return 1 ;;
    esac
    info "让指定的网站固定走某个节点或均衡组，优先于 OpenClash 里的其他规则"
    if [ "$(route_count)" != 0 ]; then
        route_list
        printf '  1 新增或修改  2 删除  回车返回: ' >&2; read -r _k || _k=""
        case "$_k" in
            1) ;;
            2) printf '  删除哪几条（序号，用空格隔开）: ' >&2; read -r _ps || _ps=""
               # shellcheck disable=SC2086
               set -f; set -- $_ps; set +f; do_site del "$@"; return ;;
            *) return 0 ;;
        esac
    fi
    show_nodes
    if [ "$(pool_count)" != 0 ]; then info "均衡组（用 b1、b2 表示）："; pool_list; fi
    printf '  走哪个节点（序号，或 b1 表示第 1 个均衡组，回车取消）: ' >&2; read -r _k || _k=""
    [ -n "$_k" ] || { info "已取消"; return 0; }
    info "可填网站域名（包含其子域名），也可填类型：$GEO_NAMES"
    printf '  哪些网站（可多个，用空格隔开）: ' >&2; read -r _ps || _ps=""
    [ -n "$_ps" ] || { info "已取消"; return 0; }
    # shellcheck disable=SC2086
    set -f; set -- $_ps; set +f
    route_add "$_k" "$@"
}

#── OpenClash ────────────────────────────────────────────────────────────────
print_manual_node() {
    printf '\n  请在 OpenClash 使用的配置里手动加入：\n\n  proxies:\n' >&2
    each_active manual_line
    printf '\n  再把它们加进需要的策略组。\n' >&2
}

manual_line() { printf "    - {name: '%s', type: socks5, server: 127.0.0.1, port: %s, udp: true}\n" "$NODE" "$(socks_port)" >&2; }

oc_has_modules() { [ -f "$OC_INIT" ] && grep -q config_overwrite "$OC_INIT" && [ -d "${OC_MOD%/*}" ] && has uci; }

# 当前接入的策略组，空表示所有 select 组。旧版模块没有 # group= 行，从 YAML 里取
oc_group() {
    if grep -q '^# group=' "$OC_MOD"; then sed -n 's/^# group=//p' "$OC_MOD" | head -n 1
    else sed -n "s/^    name: '\(.*\)'\$/\1/p" "$OC_MOD" | sed "s/''/'/g"; fi
}

oc_core() {
    for _oc2 in "$R/etc/openclash/core/clash_meta" "$R/tmp/etc/openclash/core/clash_meta"; do
        [ ! -x "$_oc2" ] || { printf '%s\n' "$_oc2"; return 0; }
    done
    return 1
}

# 用内核自带的配置检查确认支持 inline 提供者，不联网
oc_core_inline() {
    for _core in $(oc_core); do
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

oc_payload() { printf "{'name' => '%s', 'type' => 'socks5', 'server' => '127.0.0.1', 'port' => %s, 'udp' => true}, " "$NODE" "$(socks_port)"; }

# 正则里把名称中的特殊字符写成 .，避免转义在各版本 OpenClash 中的差异
name_regex() { printf '(?:%s)' "$(printf '%s\n' "$1" | sed 's/[][().*+?^{}|/]/./g' | tr '\n' '|' | sed 's/|$//')"; }

oc_write_last() {  # 策略组
    _rx=$(name_regex "$(each_active node_name)")
    _pl=$(each_active oc_payload); _pl=${_pl%, }
    if [ -n "$1" ]; then _cond="g['name'] == '$1'"; else _cond="g['type'] == 'select'"; fi
    _pnm=$(pool_each pool_name); _pnm=${_pnm%, }; _prb=$(pool_each pool_ruby); _prb=${_prb%, }
    # 负载均衡组：先去掉同名的组，再加到末尾，并写进选中的策略组
    _pre=""; _add=""; _suf=""
    if [ -n "$_pnm" ]; then
        _pre=".reject{|g| g.is_a?(Hash) && [$_pnm].include?(g['name'])}"
        _add="g['proxies'] = ((g['proxies'].is_a?(Array) ? g['proxies'] : []) - [$_pnm]) + [$_pnm]; "
        _suf=" + [$_prb]"
    fi
    _rgr=$(route_groups); _rgr=${_rgr%, }; _rru=$(route_rules); _rru=${_rru%, }
    [ -z "$_rgr" ] || _suf="$_suf + [$_rgr]"
    printf '[Overwrite]\n'
    printf 'ruby_merge_hash "$CONFIG_FILE" "[%s]" "%s"\n' "'proxy-providers'" \
        "'$PROVIDER' => {'type' => 'inline', 'payload' => [$_pl]}"
    # 选中的组：追加到 use 末尾，组内有 filter 时放行本节点。
    # 其余组：include-all 会自动包含所有提供者，用 exclude-filter 排除，避免进入自动测速组。
    printf 'ruby_edit "$CONFIG_FILE" "[%s]" "%s"\n' "'proxy-groups'" \
        "(Value['proxy-groups'] || [])$_pre.map{|g| if g.is_a?(Hash) then if $_cond then ${_add}g['use'] = (g['use'].is_a?(Array) ? g['use'] : []).reject{|x| x == '$PROVIDER'} + ['$PROVIDER']; if g['filter'].is_a?(String) && !g['filter'].empty? then g['filter'] = g['filter'] + '|^$_rx\$'; end; elsif g['include-all'] || g['include-all-providers'] then g['exclude-filter'] = (g['exclude-filter'].to_s.empty? ? '' : g['exclude-filter'].to_s + '|') + '^$_rx\$'; end; end; g}$_suf"
    [ -z "$_rru" ] || printf 'ruby_edit "$CONFIG_FILE" "[%s]" "%s"\n' "'rules'" "[$_rru] + (Value['rules'] || [])"
}

oc_write_plain() {  # 策略组。内核不支持 inline 时的写法，会排在订阅节点之前
    if [ -n "$1" ]; then _where="name: '$1'"; else _where="type: select"; fi
    printf '[YAML]\nproxies+:\n'
    each_active oc_plain_proxy
    printf 'proxy-groups*:\n  where:\n    %s\n  set:\n    proxies+:\n' "$_where"
    each_active oc_plain_name
}

oc_plain_proxy() { printf "  - name: '%s'\n    type: socks5\n    server: 127.0.0.1\n    port: %s\n    udp: true\n" "$NODE" "$(socks_port)"; }
oc_plain_name() { printf "      - '%s'\n" "$NODE"; }

oc_domains() { ! _dom=$(conf_domain) || printf "    - '%s'\n" "$_dom"; }

oc_attach() {  # 策略组
    _g="$1"; _last=yes
    oc_core_inline || _last=no
    {
        printf '%s\n# group=%s\n# 新增本机节点并放到策略组最后，不改变任何组当前的选择\n' "$MARK" "$_g"
        if [ "$_last" = yes ]; then oc_write_last "$_g"; else oc_write_plain "$_g"; fi
        # 服务器是域名时排除 fake-ip，否则 yamabiko 会解析到假地址
        _doms=$(each_active oc_domains | sort -u)
        if [ -n "$_doms" ]; then
            [ "$_last" = no ] || printf '[YAML]\n'
            printf 'dns:\n  fake-ip-filter+:\n%s\n' "$_doms"
        fi
    } >"$OC_MOD.new" && chmod 644 "$OC_MOD.new" && mv -f "$OC_MOD.new" "$OC_MOD" || return 1
    _s="openclash.$OC_MOD_NAME"
    uci -q delete "$_s"
    uci set "$_s=config_overwrite" && uci set "$_s.name=$OC_MOD_NAME" && uci set "$_s.type=file" &&
        uci set "$_s.enable=1" && uci set "$_s.order=90" && uci add_list "$_s.config=all" &&
        uci commit openclash || { err "写入 OpenClash 设置失败"; return 1; }
    if [ -n "$_g" ]; then ok "已接入 OpenClash：节点$(each_active quoted_name)加入策略组「$_g」"
    else ok "已接入 OpenClash：节点$(each_active quoted_name)加入所有手动选择（select）策略组"; fi
    [ "$_last" = yes ] || warn "OpenClash 内核缺失或版本较旧，节点可能排在订阅节点前面。更新内核后重新执行 $NAME openclash"
    [ -z "$(pool_each pool_name)" ] || if [ "$_last" = yes ]; then ok "负载均衡组也已加入"; else warn "内核较旧，负载均衡组没有写入"; fi
    [ -z "$(route_rules)" ] || if [ "$_last" = yes ]; then ok "网站分流也已写入"; else warn "内核较旧，网站分流没有写入"; fi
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

do_rename() {  # [序号] [新名称]
    need_installed || return 1
    _want_n=""
    if [ -n "${1:-}" ] && node_at "$1" >/dev/null; then _want_n="$1"; shift; fi
    pick_node "修改哪个节点" "$_want_n" || return 1
    if [ -n "${1:-}" ]; then parse_name "$1" || return 1; else ask_name; fi
    _old="$NODE"; NODE="$N_NAME"
    write_settings "$(socks_port)" "$NODE" || return 1
    if ! oc_attached || is_off; then ok "节点名称：$NODE"; return 0; fi
    if ! oc_has_modules || ! oc_attach "$(oc_group)"; then
        NODE="$_old"; write_settings "$(socks_port)" "$NODE"; err "未能更新 OpenClash，名称保持 $NODE"; return 1
    fi
    [ "$_old" = "$NODE" ] || info "改名后，正在使用「$_old」的策略组会回到组内第一个节点，请重新选择"
    oc_restart
}

do_switch() {  # on|off|toggle [序号...]
    need_installed || return 1
    _act="$1"; shift; _sel="$*"
    if [ -z "$_sel" ]; then
        show_nodes
        case "$_act" in
            on) _hint="启用哪些节点" ;; off) _hint="停用哪些节点" ;;
            *) _hint="切换哪些节点（启用的会停用，停用的会启用）" ;;
        esac
        printf '  %s，可输入多个序号，用空格隔开，如 2 3（回车取消）: ' "$_hint" >&2
        read -r _sel || _sel=""
        [ -n "$_sel" ] || { info "已取消"; return 0; }
    fi
    _run=$(active_count); _on=""; _off=""; _got=" "
    for _q in $_sel; do
        _w=$(node_at "$_q") || { err "没有序号为 $_q 的节点"; return 1; }
        case "$_got" in *" $_w "*) continue ;; esac
        _got="$_got$_w "
        if active_nodes | grep -Fxq "$_w"; then [ "$_act" = on ] || _off="$_off $_w"
        else [ "$_act" = off ] || _on="$_on $_w"; fi
    done
    [ -n "$_on$_off" ] || { info "没有需要改变的节点"; return 0; }
    # shellcheck disable=SC2086
    _tot=$((_run + $(set -- $_on; echo $#) - $(set -- $_off; echo $#)))
    [ "$_tot" -ge 1 ] || { err "至少要保留一个启用的节点。全部停止请用 $NAME stop"; return 1; }
    [ "$_tot" -le "$MAX_ACTIVE" ] || { err "最多同时启用 $MAX_ACTIVE 个节点"; return 1; }
    if [ -n "$_on" ] && ! memory_enough "$_tot" "$_run"; then
        warn "可用内存 $_av MB 偏少，全部节点同时启动时可能不够用"
        ask_yes "仍然启用?" || return 0
    fi
    for _id in $_on $_off; do
        use_node "$_id"; rm -f "$STATE"
        case " $_on " in *" $_id "*) set_setting off 0 ;; *) set_setting off 1; ok "已停用「$NODE」，名称、密钥和限速都保留" ;; esac
    done
    if [ -f "$ETC/stopped" ]; then
        info "服务处于停止状态，执行 $NAME start 后生效"
    else
        "$INIT" start   # procd 只增减有变化的进程，其他节点不断线
        for _id in $_on; do
            use_node "$_id"
            if wait_listen && probe_wait 25; then ok "已启用「$NODE」，隧道已连通"
            else warn "已启用「$NODE」，但暂时连不上，请稍后用 $NAME status 查看"; fi
        done
    fi
    if oc_attached; then
        [ -z "$_off" ] || info "正在使用已停用节点的策略组会回到组内第一个节点"
        do_openclash "$(oc_group)"
    fi
}

do_order() {  # [新顺序]，如 3 1 2
    need_installed || return 1
    _n=$(node_count)
    [ "$_n" -gt 1 ] || { info "只有一个节点，不需要排序"; return 0; }
    _new="$*"
    if [ -z "$_new" ]; then
        show_nodes
        printf '  按想要的顺序输入序号，用空格隔开，如 %s（回车取消）: ' "$(nodes | sed -n '=' | sort -rn | tr '\n' ' ' | sed 's/ $//')" >&2
        read -r _new || _new=""
        [ -n "$_new" ] || { info "已取消"; return 0; }
    fi
    _ord=""; _got=" "
    for _q in $_new; do
        _w=$(node_at "$_q") || { err "没有序号为 $_q 的节点"; return 1; }
        case "$_got" in *" $_w "*) err "序号 $_q 重复了"; return 1 ;; esac
        _got="$_got$_w "; _ord="$_ord $_w"
    done
    # shellcheck disable=SC2086
    set -- $_ord
    [ $# = "$_n" ] || { err "共有 $_n 个节点，请写全所有序号"; return 1; }
    save_order "${_ord# }" || return 1
    ok "新的顺序：$(each_node quoted_name)"
    if oc_attached && oc_has_modules; then oc_attach "$(oc_group)" && oc_restart; fi
}

oc_restart() {
    if ask_yes "现在重启 OpenClash 使其生效? 全屋网络会中断约半分钟"; then
        "$OC_INIT" restart >/dev/null 2>&1 && ok "OpenClash 已重启，请在面板里选择节点"
    else
        info "稍后在 OpenClash 页面点「应用配置」或重启即可生效，然后在面板里选择节点"
    fi
}

oc_attached() { [ -f "$OC_MOD" ] && grep -Fxq "$MARK" "$OC_MOD"; }

do_openclash_off() {
    oc_attached || { info "未接入 OpenClash"; return 0; }
    rm -f "$OC_MOD"
    if has uci; then uci -q delete "openclash.$OC_MOD_NAME" && uci commit openclash; fi
    ok "已从 OpenClash 移除节点$(each_active quoted_name)"
    [ "${1:-}" = quiet ] || oc_restart
}

#── 安装 / 更新 / 卸载 ───────────────────────────────────────────────────────
rollback_install() {  # 备份目录 fresh|replace|add
    [ ! -x "$INIT" ] || [ "$2" = add ] || "$INIT" stop >/dev/null 2>&1
    case "$2" in
        replace)
            cp -p "$1/old/yamabiko" "$BIN"; cp -p "$1/old/yamabiko.toml" "$CONF"
            cp -p "$1/old/settings" "$SETTINGS"; cp -p "$1/old/init" "$INIT"
            "$INIT" start >/dev/null 2>&1
            warn "已恢复原来的程序和配置" ;;
        add)
            [ "$N" = 1 ] || rm -rf "${ETC:?}/nodes/${N:?}"
            cp -p "$1/old/init" "$INIT"; "$INIT" start >/dev/null 2>&1
            any_listen
            warn "没有添加，原有节点不受影响" ;;
        *)
            [ ! -x "$INIT" ] || "$INIT" disable 2>/dev/null
            cron_set off
            unlink_menu; rm -rf "$LIB" "$ETC"; rm -f "$INIT" "$LINK" ;;
    esac
}

# 每个节点平时约占 15 MB，启动时为计算密钥短暂用到约 75 MB，而服务重启时所有节点同时启动
memory_enough() {  # 启用后的总数 现在运行的数量
    _av=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "${TR_MEMINFO:-/proc/meminfo}" 2>/dev/null)
    [ -z "$_av" ] || [ $(($1 * 75 - $2 * 15)) -le "$_av" ]
}

free_node() {  # 第一个空编号
    for _x in $ALL_IDS; do
        [ -f "$(node_dir "$_x")/yamabiko.toml" ] || { printf '%s\n' "$_x"; return 0; }
    done
    err "最多保存 $MAX_NODES 个节点"; return 1
}

port_taken() {  # 端口。被其他节点登记或已被监听
    (_self=$N; for _e in $(nodes); do use_node "$_e"; [ "$N" = "$_self" ] || socks_port; done) | grep -Fxq "$1" || listening "$1"
}

node_of_server() {  # 服务器 -> 编号
    for _e in $(nodes); do
        ( use_node "$_e"; [ "$(conf_server)" = "$1" ] ) && { printf '%s\n' "$_e"; return 0; }
    done
    return 1
}

# 已安装时决定是更新、添加还是替换。结果在 MODE 和当前节点
choose_mode() {
    if _e=$(node_of_server "$C_SERVER"); then
        use_node "$_e"; MODE=replace
        ask_yes "这台 VPS 已经是节点「$NODE」，用新的接入码更新它?" || return 1
        return 0
    fi
    info "路由器上已有 $(node_count) 个节点："
    show_nodes
    printf '  1 添加为新节点（默认）  2 替换现有节点  0 取消: ' >&2
    read -r _k || _k=0
    case "${_k:-1}" in
        1) MODE=add; _e=$(free_node) || return 1
           _ac=$(active_count)
           [ "$_ac" -lt "$MAX_ACTIVE" ] || { err "已启用 $_ac 个节点，达到上限。请先停用一个：$NAME off"; return 1; }
           if ! memory_enough $((_ac + 1)) "$_ac"; then
               warn "可用内存 $_av MB 偏少，全部节点同时启动时可能不够用"
               ask_yes "仍然添加?" || return 1
           fi
           use_node "$_e" ;;
        2) MODE=replace; pick_node "替换哪个节点" || return 1 ;;
        *) info "已取消"; return 1 ;;
    esac
}

same_generation() { is_rel "$1" && is_rel "$2" && [ $(( ${1%.*} / 10 )) = $(( ${2%.*} / 10 )) ]; }   # 312.25 与 314.02 同代

do_install() {
    need_root
    _code="${1:-}"; MODE=fresh; use_node 1
    arch_info || return 1
    [ -f "$R/etc/rc.common" ] && [ -d "$R/etc/init.d" ] || { err "本脚本只适用于 OpenWrt / ImmortalWrt（procd）"; return 1; }
    case "$0" in *tsubasa-openwrt.sh|*.sh) [ -f "$0" ] ;; *) false ;; esac || [ -f "$SELF" ] || {
        err "请先把脚本保存成文件再运行，不要用管道方式执行"; return 1; }
    if [ -e "$INIT" ] && ! grep -Fxq "$MARK" "$INIT"; then err "$INIT 不是本脚本创建的，拒绝覆盖"; return 1; fi
    if [ -z "$_code" ]; then
        info "在 VPS 上执行 mb --tsubasa router 获取接入码"
        printf '  粘贴接入码: ' >&2; read -r _code || return 1
    fi
    parse_code "$_code" || return 1
    if installed; then choose_mode || return 0; fi

    _cur=""; [ "$MODE" = fresh ] || _cur=$(bin_version)
    _dp=$(socks_port)
    if [ "$MODE" = add ]; then while port_taken "$_dp"; do _dp=$((_dp + 1)); done; fi
    printf '  本机 SOCKS5 端口 [%s]: ' "$_dp" >&2; read -r _p || _p=""
    _p="${_p:-$_dp}"
    is_port "$_p" && [ "$_p" -ge 1024 ] || { err "端口应在 1024–65535 之间"; return 1; }
    if { [ "$MODE" != replace ] || [ "$_p" != "$(socks_port)" ]; } && port_taken "$_p"; then err "端口 $_p 已被占用"; return 1; fi
    ask_name

    _t=$(mktemp -d "$R/tmp/$NAME.XXXXXX") || return 1
    # shellcheck disable=SC2064  # 立即展开临时目录
    trap "rm -rf '$_t'" EXIT INT TERM
    # 程序由所有节点共用。已有程序时，只在唯一的节点被替换、且版本与服务端不同时才更换
    if [ "$MODE" = fresh ] || { [ "$MODE" = replace ] && [ "$(node_count)" = 1 ] && [ "$_cur" != "$C_VER" ]; }; then
        room_for 18000 && fetch_bin "$_t" "$C_VER" || return 1
    else
        cp "$BIN" "$_t/yamabiko" || return 1
        same_generation "$_cur" "$C_VER" ||
            warn "路由器上是 $_cur，这台 VPS 是 $C_VER，协议可能不同。所有节点共用一个程序，各台 VPS 需要是同一代版本"
    fi
    if [ "$MODE" != fresh ]; then
        mkdir "$_t/old" && cp -p "$INIT" "$_t/old/init" || return 1
        if [ "$MODE" = replace ]; then
            cp -p "$BIN" "$_t/old/yamabiko" && cp -p "$CONF" "$_t/old/yamabiko.toml" &&
                cp -p "$SETTINGS" "$_t/old/settings" || return 1
        fi
        # 添加时不停服务：procd 只启动新增的进程，已有节点不断线
        if [ "$MODE" = replace ]; then
            [ "$(active_count)" -le 1 ] || info "服务即将重启，所有节点会断开几秒"
            "$INIT" stop >/dev/null 2>&1
        fi
    fi

    mkdir -p "$LIB" "$ETC" "$R/usr/bin" "${CONF%/*}" || return 1
    # 经 /usr/bin 下的链接运行时 $0 就是已安装的脚本，内容相同则不复制
    cmp -s "$0" "$SELF" || cp "$0" "$SELF" || return 1
    chmod 755 "$SELF"
    NODE="$N_NAME"
    # 密钥只有 root 和服务所在的组可读
    _vf=""; [ "$C_FEC" != false ] || _vf=off
    if ! { write_settings "$_p" "$NODE" && set_setting off 0 && set_setting vpsfec "$_vf" && (umask 077; write_conf "$_t/conf" "$_p") && tune_conf "$_t/conf" &&
           { cmp -s "$_t/yamabiko" "$BIN" || { cp "$_t/yamabiko" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; } &&
           cp "$_t/conf" "$CONF" && chown root:nogroup "$ETC" "$CONF" && chmod 750 "$ETC" && chmod 640 "$CONF" &&
           { [ "$N" = 1 ] || { chown root:nogroup "$ETC/nodes" "${CONF%/*}" && chmod 750 "$ETC/nodes" "${CONF%/*}"; }; } &&
           write_init "$INIT" && ln -sf "$SELF" "$LINK"; }; then
        err "写入文件失败，正在回退"; rollback_install "$_t" "$MODE"; return 1
    fi
    rm -f "$STATE" "$ETC/stopped"
    link_menu
    "$INIT" enable; "$INIT" start
    if ! wait_listen; then
        err "连不上这台 VPS，正在回退。请检查 VPS 的 UDP 端口是否放行、接入码是否已失效"; do_logs >&2; rollback_install "$_t" "$MODE"; return 1
    fi
    cron_set on
    [ "$MODE" != add ] || save_order "$(nodes | grep -Fxv "$N") $N"
    ok "节点「$NODE」已运行（yamabiko $(bin_version)）：127.0.0.1:$_p → $C_SERVER，开机自启，看门狗每 2 分钟检查一次"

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
        # 节点、端口或服务器可能变了，按新值重写模块，保留原来选择的策略组
        do_openclash "$(oc_group)"
    elif oc_has_modules; then
        ask_yes "把节点「$NODE」接入 OpenClash，放在所有手动选择（select）策略组的最后?" && do_openclash ""
    else
        print_manual_node
    fi
    if menu_linked; then info "以后输入 tsu 打开菜单，可以改名、排序、限速、添加其他 VPS"
    else info "以后输入 $NAME 打开菜单，可以改名、排序、限速、添加其他 VPS"; fi
}

do_del() {  # [序号]
    need_installed || return 1
    if [ "$(node_count)" = 1 ]; then info "只有一个节点。全部移除请用 $NAME uninstall，换 VPS 请用 $NAME install"; return 1; fi
    pick_node "删除哪个节点" "${1:-}" || return 1
    if [ "$(active_nodes)" = "$N" ]; then err "其他节点都已停用，请先启用一个再删除「$NODE」：$NAME on"; return 1; fi
    # 删除节点 1 时由另一个节点补位，需要整体重启；其余情况 procd 只结束这一个进程
    _note=""; [ "$N" != 1 ] || _note=" 其他节点会断开几秒"
    ask_yes "删除节点「$NODE」（$(conf_server)）及其密钥?$_note" || return 0
    _gone="$NODE"
    [ "$N" != 1 ] || [ -f "$ETC/stopped" ] || "$INIT" stop >/dev/null 2>&1
    _ord=$(nodes | grep -Fxv "$N")
    rm -f "$CONF" "$SETTINGS" "$STATE"
    if [ "$N" = 1 ]; then
        # 节点 1 的位置要一直有文件，由排在最前的节点补上
        _e=$(printf '%s\n' "$_ord" | head -n 1); _nd=$(node_dir "$_e")
        mv -f "$_nd/settings" "$ETC/settings" && mv -f "$_nd/yamabiko.toml" "$ETC/yamabiko.toml" || return 1
        rm -f "$R/tmp/$NAME.state.$_e"; rmdir "$_nd" 2>/dev/null
        pool_drop 1 "$_e"; route_drop 1 "$_e"
        _ord=$(printf '%s\n' "$_ord" | sed "s/^$_e\$/1/")
    else
        rmdir "${CONF%/*}" 2>/dev/null
        pool_drop "$N"; route_drop "$N"
    fi
    save_order "$_ord"
    use_node 1
    [ -f "$ETC/stopped" ] || { "$INIT" start; any_listen || warn "剩下的节点没有就绪，请查看 $NAME status"; }
    ok "已删除节点「$_gone」。VPS 上对应的客户端可用 mb --tsubasa client-del <名称> 移除"
    ! oc_attached || do_openclash "$(oc_group)"
}

menu_linked() { [ -L "$MENU_LINK" ] && [ "$(readlink "$MENU_LINK")" = "$SELF" ]; }

link_menu() {  # 系统里已有别的 tsu 命令时不覆盖
    menu_linked && return 0
    if [ -e "$MENU_LINK" ] || [ -L "$MENU_LINK" ]; then warn "系统里已有 tsu 命令，没有覆盖。请用 $NAME 打开菜单"; return 0; fi
    ln -s "$SELF" "$MENU_LINK"
}

unlink_menu() { ! menu_linked || rm -f "$MENU_LINK"; }

# 从新下载的脚本执行时更新已安装的脚本，并补齐服务文件和快捷命令
sync_self() {
    installed || return 0
    case "$0" in
        *tsubasa-openwrt.sh)
            # 不用较旧的下载文件覆盖已更新过的脚本
            if [ -f "$0" ] && ! cmp -s "$0" "$SELF" && ! ver_newer "$(script_ver)" "$SCRIPT_VER"; then
                cp "$0" "$SELF.new" && chmod 755 "$SELF.new" && mv -f "$SELF.new" "$SELF"
            fi ;;
    esac
    write_init "$INIT.new" && if cmp -s "$INIT.new" "$INIT"; then rm -f "$INIT.new"; else mv -f "$INIT.new" "$INIT"; fi
    link_menu
}

script_ver() { sed -n 's/^SCRIPT_VER="\([0-9.]*\)"$/\1/p' "$SELF" 2>/dev/null | head -n 1; }   # 已安装脚本的版本

ver_newer() {  # a 比 b 新，形如 0.3.10
    awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, "."); for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}

do_self_update() {
    need_root; need_installed && need_curl || return 1
    _f=$(mktemp "$R/tmp/$NAME.XXXXXX") || return 1
    if ! fetch_direct -o "$_f" "$SCRIPT_URL"; then rm -f "$_f"; err "下载脚本失败，请检查能否访问 GitHub"; return 1; fi
    _nv=$(sed -n 's/^SCRIPT_VER="\([0-9.]*\)"$/\1/p' "$_f" | head -n 1)
    if [ -z "$_nv" ] || ! grep -Fxq "MARK=\"$MARK\"" "$_f" || [ "$(tail -n 1 "$_f")" != "$END_MARK" ] || ! sh -n "$_f" 2>/dev/null; then
        rm -f "$_f"; err "下载到的脚本不完整，没有更新"; return 1
    fi
    if ver_newer "$_nv" "$SCRIPT_VER"; then
        cp "$_f" "$SELF.new" && chmod 755 "$SELF.new" && mv -f "$SELF.new" "$SELF" || { rm -f "$_f"; return 1; }
        rm -f "$_f"; "$SELF" sync; ok "脚本 $SCRIPT_VER → $_nv"
    else
        rm -f "$_f"; info "脚本已是最新（$SCRIPT_VER）"
    fi
}

probe_id() { ! probe || printf '%s\n' "$N"; }
clear_state() { rm -f "$STATE"; }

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
    _was=no; _up=$(each_active probe_id)
    [ -z "$_up" ] || _was=yes
    if [ "$(bin_wire)" != "$(bin_wire "$_t/yamabiko")" ] && [ "$_was" = yes ]; then
        err "$_want 换了新协议，而现在有节点是通的，说明对应的 VPS 仍是旧协议。现在更新会断线，已取消"
        info "请先在所有 VPS 上执行 mb --tsubasa upgrade（隧道会断开），再回来执行本命令"
        return 1
    fi
    cp -p "$BIN" "$_t/prev" && cp "$_t/yamabiko" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" || return 1
    "$INIT" restart
    # 更新前能用的节点，更新后必须仍然能用。本来就连不上的 VPS 不影响更新（连不上时 yamabiko 不监听端口）
    if [ "$_was" = no ] && any_listen ||
        { [ "$_was" = yes ] && ( for _e in $_up; do use_node "$_e"; wait_listen && probe_wait 25 || exit 1; done ); }; then
        each_node clear_state
        ok "yamabiko $_cur → $_want"
        if [ "$_was" = no ]; then
            if each_active probe_wait 25; then ok "隧道已恢复连通"
            else warn "更新后仍不通。请确认 VPS 上的 Tsubasa 也是同一代版本（mb --tsubasa status）"; fi
        fi
        return 0
    fi
    err "新版本未通过检查，换回 $_cur"
    cp "$_t/prev" "$BIN.new" && chmod 755 "$BIN.new" && mv -f "$BIN.new" "$BIN" && "$INIT" restart
    any_listen
    return 1
}

do_uninstall() {
    need_root
    installed || [ -d "$LIB" ] || { info "尚未安装"; return 0; }
    ask_yes "卸载 yamabiko、全部 $(node_count) 个节点的配置（含密钥）和看门狗?" || return 0
    _oc=no; oc_attached && _oc=yes
    do_openclash_off quiet
    if [ -f "$INIT" ] && grep -Fxq "$MARK" "$INIT"; then
        "$INIT" stop >/dev/null 2>&1; "$INIT" disable 2>/dev/null; rm -f "$INIT"
    fi
    cron_set off
    each_node clear_state
    ! has nft || nft delete table inet "$NFT_TABLE" 2>/dev/null
    unlink_menu; rm -rf "$LIB" "$ETC"; rm -rf "$RUN"; rm -f "$LINK" "$VER_CACHE" "$VPS_CACHE" "$VPS_CACHE".*
    ok "已卸载。VPS 上对应的客户端可用 mb --tsubasa client-del <名称> 移除"
    [ "$_oc" = no ] || oc_restart
}

#── VPS 上的 Tsubasa：查看版本、远程升级 ─────────────────────────────────────
# 请求经本节点的隧道发到 VPS 的隧道地址。令牌由接入码里的密钥推导，不发送密钥本身。
# VPS 上要先执行 mb --tsubasa remote on。
vps_call() {  # GET|POST 路径 -> V_HTTP V_VER V_STATE V_NOTE
    V_HTTP=000; V_VER=; V_STATE=; V_NOTE=
    _vk=$(sed -n 's/^password = "\([0-9a-f]\{64\}\)"$/\1/p' "$CONF")
    _vg=$(sed -n 's/^tun-addr = "\([0-9]*\.[0-9]*\.[0-9]*\)\.[0-9]*\/[0-9]*"$/\1.1/p' "$CONF")
    [ -n "$_vk" ] && [ -n "$_vg" ] || return 1
    _vt=$(printf 'musicbox-tsctl:%s' "$_vk" | sha256sum); _vt=${_vt%% *}
    # 去掉控制字符，避免对端的内容影响终端
    _vb=$(printf 'X-Musicbox-Token: %s\n' "$_vt" |
        curl -q -s -m 8 --noproxy '' --socks5-hostname "127.0.0.1:$(socks_port)" -X "$1" -H @- -w '\nhttp=%{http_code}\n' "http://$_vg:$VPS_PORT$2" 2>/dev/null |
        tr -d '\000-\011\013-\037\177' | head -c 2000)
    V_HTTP=$(printf '%s\n' "$_vb" | sed -n 's/^http=\([0-9]*\)$/\1/p' | tail -n 1); V_HTTP=${V_HTTP:-000}
    V_VER=$(printf '%s\n' "$_vb" | sed -n 's/^tsubasa=\([0-9.]*\)$/\1/p' | head -n 1); is_rel "$V_VER" || V_VER=
    V_STATE=$(printf '%s\n' "$_vb" | sed -n 's/^state=\([a-z]*\)$/\1/p' | head -n 1)
    V_NOTE=$(printf '%s\n' "$_vb" | sed -n 's/^note=\(.*\)$/\1/p' | head -n 1)
    [ -n "$V_VER" ]
}

vps_query() {  # 查询并记入缓存：服务器 版本（查不到为 -）
    vps_call GET /status
    printf '%s %s\n' "$(conf_server)" "${V_VER:--}" >"$VPS_CACHE.$N.new" && mv -f "$VPS_CACHE.$N.new" "$VPS_CACHE.$N"
    [ -n "$V_VER" ]
}

vps_ver() {  # 缓存里的版本，没有则失败。换过接入码的旧缓存不算
    [ -f "$VPS_CACHE.$N" ] && read -r _cs2 _cv <"$VPS_CACHE.$N" && [ "$_cs2" = "$(conf_server)" ] && is_rel "$_cv" && printf '%s\n' "$_cv"
}

vps_text() {
    if is_off; then printf '\033[90m-\033[0m'; return 0; fi
    read_latest
    if ! _vv=$(vps_ver); then printf '\033[90m未知\033[0m'
    elif [ "$L_YB" = - ]; then printf '%s' "$_vv"
    elif rel_ge "$_vv" "$L_YB"; then printf '\033[32m%s\033[0m' "$_vv"
    else printf '\033[33m%s 可升级\033[0m' "$_vv"; fi
}

vps_all() {  # 同时查询所有启用的节点
    for _q in $(active_nodes); do ( use_node "$_q"; vps_query ) >/dev/null 2>&1 </dev/null & done
    wait
}

refresh_vps() {  # 后台刷新，10 分钟一次。只有第一次最多等 3 秒
    has curl || return 0
    _qt=0; [ ! -f "$VPS_CACHE" ] || read -r _qt <"$VPS_CACHE"
    case "$_qt" in ''|*[!0-9]*) _qt=0 ;; esac
    _qa=$(($(date +%s) - _qt))
    [ "$_qa" -lt 0 ] || [ "$_qa" -ge 600 ] || return 0
    date +%s >"$VPS_CACHE"
    ( vps_all ) >/dev/null 2>&1 </dev/null &
    [ "$_qt" = 0 ] || return 0
    for _i in 1 2 3; do
        sleep 1
        for _q in $(active_nodes); do [ -f "$VPS_CACHE.$_q" ] || continue 2; done
        return 0
    done
}

vps_missing() { vps_ver >/dev/null || quoted_name; }

vps_hint() {
    _vm=$(each_active vps_missing)
    [ -z "$_vm" ] || info "$_vm查不到版本。请在对应的 VPS 上把 musicbox 更新到 0.3.16 或更新，再执行一次 mb --tsubasa remote on"
}

vps_trigger() {
    vps_call POST /upgrade
    case "$V_HTTP" in
        202) info "「$NODE」开始升级（当前 ${V_VER:-未知}）"; return 0 ;;
        403) err "「$NODE」VPS 没有允许这台路由器。在 VPS 上执行 mb --tsubasa clients 查看客户端名，再执行 mb --tsubasa remote on <客户端名>" ;;
        000) err "「$NODE」没有响应，可能是隧道不通，或 VPS 上没有执行 mb --tsubasa remote on" ;;
        *) err "「$NODE」无法开始升级${V_NOTE:+：$V_NOTE}" ;;
    esac
    return 1
}

vps_wait() {  # 截止时间。升级时隧道会断开几秒，查不到就继续等
    while :; do
        if vps_call GET /status; then
            case "$V_STATE" in
                ok) vps_query; ok "「$NODE」${V_NOTE:+$V_NOTE → }$V_VER"; return 0 ;;
                latest) vps_query; ok "「$NODE」已是最新（$V_VER）"; return 0 ;;
                failed) vps_query; err "「$NODE」升级失败，仍为 $V_VER${V_NOTE:+：$V_NOTE}"; return 1 ;;
            esac
        fi
        [ "$(date +%s)" -lt "$1" ] || break
        sleep 3
    done
    err "「$NODE」等待超时，请稍后再查看版本，或登录 VPS 执行 mb --tsubasa status"
    return 1
}

do_vps() {  # [upgrade [序号...|all]]，不带参数则显示版本并询问
    need_installed && need_curl || return 1
    _act="${1:-ask}"; [ $# = 0 ] || shift
    case "$_act" in
        ask|show)
            [ -f "$ETC/stopped" ] && { err "客户端已停止，先启动"; return 1; }
            info "正在查询各 VPS"
            refresh_latest; vps_all; date +%s >"$VPS_CACHE"
            show_nodes; vps_hint
            [ "$_act" = ask ] || return 0
            printf '  输入要升级的序号（可多个，用空格隔开），all 为全部，回车返回: ' >&2
            read -r _vi || _vi=""
            [ -n "$_vi" ] || return 0
            # shellcheck disable=SC2086
            set -f; set -- $_vi; set +f ;;
        upgrade) [ $# -gt 0 ] || set -- all ;;
        *) err "用法: $NAME vps [show | upgrade [序号...|all]]"; return 1 ;;
    esac
    _ids=""
    if [ "$1" = all ]; then _ids=$(active_nodes)
    else
        for _k in "$@"; do
            _x2=$(node_at "$_k") || { err "没有序号为 $_k 的节点"; return 1; }
            ( use_node "$_x2"; ! is_off ) || { err "序号 $_k 的节点已停用，先启用"; return 1; }
            _ids="$_ids $_x2"
        done
    fi
    # 先全部触发，再逐个等结果，总时间约等于最慢的一台
    _go=""; _vbad=0
    for _q in $_ids; do if ( use_node "$_q"; vps_trigger ); then _go="$_go $_q"; else _vbad=1; fi; done
    [ -n "$_go" ] || return 1
    info "升级时对应节点会断开几秒，最多等 5 分钟"
    _dl=$(( $(date +%s) + 300 ))
    for _q in $_go; do ( use_node "$_q"; vps_wait "$_dl" ) || _vbad=1; done
    return $_vbad
}

do_test() {
    need_installed || return 1
    _tb=0; each_active test_node || _tb=1
    vps_hint
    return $_tb
}

test_node() {
    if probe; then
        _ip=$(curl -s -m 8 --socks5-hostname "127.0.0.1:$(socks_port)" https://api.ipify.org 2>/dev/null)
        vps_query
        ok "「$NODE」隧道正常${_ip:+，出口 IP $_ip}${V_VER:+，Tsubasa $V_VER}"; return 0
    fi
    err "「$NODE」经 127.0.0.1:$(socks_port) 无法访问外网"
    listening "$(socks_port)" || info "SOCKS5 端口没有监听，执行 $NAME restart 后再试"
    info "如果 VPS 刚升级过 Tsubasa，可能换了新协议，执行 $NAME update 试试"
    if _dom=$(conf_domain) && domain_is_fake "$_dom"; then
        warn "$_dom 被解析成了 fake-ip，请执行 $NAME openclash，或把它加入 OpenClash 的 fake-ip-filter"
    fi
    return 1
}

do_status() {
    need_installed || return 1
    info "脚本 $SCRIPT_VER，yamabiko $(bin_version)（协议版本 $(bin_wire)），保存了 $(node_count) 个节点，启用 $(active_count) 个"
    show_nodes
    if [ -f "$ETC/stopped" ]; then warn "已手动停止"; else do_test; fi
    if grep -q "$CRON_TAG\$" "$CRON" 2>/dev/null; then ok "看门狗已开启"; else warn "看门狗未开启"; fi
    if oc_attached; then ok "已接入 OpenClash"; else info "未接入 OpenClash"; fi
    return 0
}

do_logs() { logread 2>/dev/null | grep -E "yamabiko|$NAME" | tail -n 40; }

do_service() {
    need_root; need_installed || return 1
    case "$1" in
        stop) : >"$ETC/stopped"; "$INIT" stop; "$INIT" disable 2>/dev/null; ok "已停止，重启路由器后也不会自动运行。恢复请用 start" ;;
        start|restart)
            rm -f "$ETC/stopped"; each_node clear_state; "$INIT" enable; "$INIT" "$1"
            any_listen || { err "启动失败，请查看日志"; return 1; }
            sleep 2; _down=$(each_active down_nodes)
            if [ -z "$_down" ]; then ok "已启动"; else warn "已启动，但节点$_down没有就绪，可能是 VPS 连不上。稍后用 $NAME status 查看"; fi ;;
    esac
}

usage() {
    cat >&2 <<EOF
用法: tsu 打开菜单，或 $NAME <命令>
  install [接入码]     安装。已安装时添加另一台 VPS，或更换现有节点的接入码
                       （接入码在 VPS 上用 mb --tsubasa router 获取，每台 VPS 各取一个）
  del [序号]           删除一个节点
  on | off [序号...]   启用或停用节点。停用的只保存，不运行，不占内存
  rename [序号] [名称] 修改节点名称，可带国旗（:us: 会换成 🇺🇸）
  order [新顺序]       调整节点顺序，如 order 3 1 2
  limit [序号...|all] [down=100 up=20 conn=100 paths=2 transport=udp|tcp|auto fec=on|off | off]
                       按节点限速（Mbit/s）和限制每秒新建连接数，0 为不限。没写的项目不变
  paths [数量] [序号...]
                       统一设置多路径数（1–8），默认用于全部节点
  fec [show]           查看各节点的 FEC 开关和补回的包数
  fec test [序号...]   收发一批 UDP 包，检查 FEC 是否生效
  fec on | off [序号...]
                       开启或关闭 FEC，默认用于全部节点
  balance [list | add site|conn 序号... [name=名称] | del 序号]
                       把几个节点合成 OpenClash 里的负载均衡组：site 按网站，conn 按连接
  site [list | add 序号|b序号 网站... | del 序号...]
                       让网站固定走某个节点或均衡组（b1 为第 1 个组），可填域名或 netflix 等类型
  update [版本]        更新 yamabiko，默认最新版，失败自动换回；VPS 仍是旧协议时会拦住
  self-update          更新本脚本
  vps [show]           查看各 VPS 上的 Tsubasa 版本，并可选择升级
  vps upgrade [序号...|all]
                       让 VPS 升级到最新版。VPS 上要先执行一次 mb --tsubasa remote on
  openclash [策略组]   接入 OpenClash；不写策略组则加入所有手动选择组，放在组内最后
  openclash-off        从 OpenClash 移除
  status | test | logs | start | stop | restart | uninstall
下载慢时: TR_MIRROR=<GitHub 加速前缀> 或 TR_FILE=<本地压缩包>，都会核对 SHA-256
EOF
}

# 最新版本缓存 6 小时，查询失败时 10 分钟后再试。结果在 L_SCRIPT 和 L_YB，未知为 -
read_latest() {
    L_TIME=0; L_SCRIPT=-; L_YB=-
    [ ! -f "$VER_CACHE" ] || read -r L_TIME L_SCRIPT L_YB <"$VER_CACHE"
    case "$L_TIME" in ''|*[!0-9]*) L_TIME=0 ;; esac
    printf '%s\n' "$L_SCRIPT" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || L_SCRIPT=-
    is_rel "$L_YB" || L_YB=-
}

save_latest() { printf '%s %s %s\n' "$(date +%s)" "$1" "$2" >"$VER_CACHE.new" && mv -f "$VER_CACHE.new" "$VER_CACHE"; }

check_latest() {
    _cs=$(fetch_direct "$SCRIPT_URL" | sed -n 's/^SCRIPT_VER="\([0-9.]*\)"$/\1/p' | head -n 1)
    _cy=$(latest_rel)
    save_latest "${_cs:--}" "${_cy:--}"
}

refresh_latest() {  # 后台查询，不拖慢菜单。只有第一次最多等 3 秒
    has curl || return 0
    read_latest
    _ttl=21600; [ "$L_SCRIPT" != - ] && [ "$L_YB" != - ] || _ttl=600
    _age=$(($(date +%s) - L_TIME))
    [ "$_age" -lt 0 ] || [ "$_age" -ge "$_ttl" ] || return 0
    _first=$L_TIME
    save_latest "$L_SCRIPT" "$L_YB"     # 先占位，避免重复查询
    check_latest >/dev/null 2>&1 </dev/null &
    [ "$_first" = 0 ] || return 0
    for _i in 1 2 3; do
        sleep 1; read_latest
        [ "$L_SCRIPT" = - ] && [ "$L_YB" = - ] || return 0
    done
}

ver_note() {  # 最新版 是否有新版(命令...)
    _nv="$1"; shift
    if [ "$_nv" = - ]; then printf '暂时查不到最新版'
    elif "$@"; then printf '\033[33m有新版 %s，选 8 升级\033[0m' "$_nv"
    else printf '\033[32m已是最新\033[0m'; fi
}

yb_outdated() { ! rel_ge "$1" "$L_YB"; }

show_versions() {
    read_latest
    _bv=$(bin_version)
    printf '  脚本版本  %-9s %b\n' "$SCRIPT_VER" "$(ver_note "$L_SCRIPT" ver_newer "$L_SCRIPT" "$SCRIPT_VER")" >&2
    printf '  yamabiko  %-9s %b\n' "$_bv" "$(ver_note "$L_YB" yb_outdated "$_bv")" >&2
}

menu_header() {
    [ ! -t 2 ] || printf '\033[H\033[2J' >&2
    printf '\n  Tsubasa 路由器客户端\n' >&2
    if ! installed; then printf '  脚本版本  %s\n  尚未安装，选 1 开始\n\n' "$SCRIPT_VER" >&2; return 0; fi
    refresh_latest
    [ -f "$ETC/stopped" ] || refresh_vps
    show_versions
    if oc_attached; then _oc="已接入"; else _oc="未接入"; fi
    printf '  OpenClash %s\n\n' "$_oc" >&2
    show_nodes
    printf '\n' >&2
}

menu_service() {
    printf '  1 重启  2 停止  3 启动  回车取消: ' >&2; read -r _m2 || return 0
    case "$_m2" in 1) do_service restart ;; 2) do_service stop ;; 3) do_service start ;; esac
}

menu_openclash() {
    printf '  1 接入或重新应用  2 只加入某个策略组  3 移除  回车取消: ' >&2; read -r _m2 || return 0
    case "$_m2" in
        1) if oc_attached; then do_openclash "$(oc_group)"; else do_openclash ""; fi ;;
        2) printf '  策略组名称（留空加入所有手动选择组）: ' >&2; read -r _grp || _grp=""; do_openclash "$_grp" ;;
        3) do_openclash_off ;;
    esac
}

menu() {
    while :; do
        use_node 1
        menu_header
        cat >&2 <<'EOF'
   1 添加节点 / 更换接入码          9 重启 / 停止 / 启动
   2 修改名称                      10 查看日志
   3 调整顺序                      11 卸载
   4 删除节点                      12 启用 / 停用节点
   5 限速、限流与传输方式          13 查看 / 升级各 VPS 上的 Tsubasa
   6 测试所有节点                  14 多路径 paths 与 FEC
   7 OpenClash 接入                15 负载均衡 / 带宽叠加
   8 升级程序（脚本和 yamabiko）   16 网站分流
                                    0 退出
EOF
        printf '  请选择: ' >&2
        read -r _m || return 0
        # 每项在子 shell 里执行，中途退出不影响菜单
        case "$_m" in
            1) ( do_install "" ) ;;
            2) ( do_rename ) ;;
            3) ( do_order ) ;;
            4) ( do_del "" ) ;;
            5) ( do_limit ) ;;
            6) ( do_test ) ;;
            7) ( menu_openclash ) ;;
            8) ( do_self_update ); ( "$SELF" update )
               # 脚本可能已更新，换成新脚本继续
               [ "$(script_ver)" = "$SCRIPT_VER" ] || { menu_pause; exec "$SELF" menu; } ;;
            9) ( menu_service ) ;;
            10) ( do_logs ) ;;
            11) ( do_uninstall ) ;;
            12) ( do_switch toggle ) ;;
            13) ( do_vps ) ;;
            14) ( menu_paths ) ;;
            15) ( do_balance ) ;;
            16) ( do_site ) ;;
            0) return 0 ;;
            '') continue ;;
            *) err "无效选择" ;;
        esac
        menu_pause
    done
}

menu_pause() { printf '\n  按回车返回菜单 ' >&2; read -r _z || exit 0; }

[ -z "${TR_TEST_SOURCE:-}" ] || return 0
case "${1:-menu}" in
    menu) need_root; sync_self; menu ;;
    install) do_install "${2:-}" ;;
    update) do_update "${2:-}" ;;
    self-update) do_self_update ;;
    openclash) need_root; sync_self; do_openclash "${2:-}" ;;
    rename) need_root; sync_self; shift; do_rename "$@" ;;
    order) need_root; sync_self; shift; do_order "$@" ;;
    on|off) need_root; sync_self; _c=$1; shift; do_switch "$_c" "$@" ;;
    limit) need_root; sync_self; shift; do_limit "$@" ;;
    limits) apply_limits ;;
    paths) need_root; sync_self; shift; do_paths "$@" ;;
    fec) need_root; sync_self; shift; do_fec "$@" ;;
    balance) need_root; sync_self; shift; do_balance "$@" ;;
    site) need_root; sync_self; shift; do_site "$@" ;;
    vps) need_root; sync_self; shift; do_vps "$@" ;;
    sync) need_root; sync_self ;;
    del) need_root; sync_self; do_del "${2:-}" ;;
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
# END tsubasa-openwrt.sh
