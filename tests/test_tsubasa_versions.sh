#!/usr/bin/env bash
# Tsubasa 版本跟随：查询最新版、校验值、协议换代提示、升级回退，以及路由器端的同一套规则（离线，用假的 release）
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d); trap 'rm -rf "$TEST_ROOT"' EXIT
fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality" \
       MUSICBOX_TEST_TS_HOME="$TEST_ROOT/ts" MUSICBOX_TEST_TSL_HOME="$TEST_ROOT/tsl"
mkdir -p "$SONGBOX_CFG_DIR" "$MUSICBOX_TEST_TS_HOME"
unset MUSICBOX_TS_VERSION
# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
case "$(uname -m)" in x86_64) A=amd64 ;; aarch64) A=arm64 ;; *) echo "skip: arch"; exit 0 ;; esac

# --- 假的 release 仓库。curl 替身按 URL 取文件，并支持 releases/latest 跳转
REL="$TEST_ROOT/rel"; mkdir -p "$REL" "$TEST_ROOT/stub"
fake_bin() {  # 文件 程序名 版本 协议
    printf '#!/bin/sh\necho "%s %s (wire protocol %s; go1.27.5 linux/%s; fec none)"\n' "$2" "$3" "$4" "$A" >"$1"; chmod 755 "$1"
}
fake_release() {  # 版本 协议
    local r n
    for r in tsubasa yamabiko; do
        n="$r-$1-linux-$A"; mkdir -p "$REL/w/$n" "$REL/$r"
        if [[ $r == tsubasa ]]; then fake_bin "$REL/w/$n/tsubasa-tun" tsubasa-tun "$1" "$2"
        else fake_bin "$REL/w/$n/yamabiko" yamabiko "$1" "$2"; fi
        tar czf "$REL/$r/$n.tar.gz" -C "$REL/w" "$n"
        (cd "$REL/$r" && sha256sum -b "$n.tar.gz" >"SHA256SUMS-$1")
    done
}
fake_release 313.05 2; fake_release 330.01 3; fake_release 311.02 2
cat >"$TEST_ROOT/stub/curl" <<CURL
#!/usr/bin/env bash
out=/dev/stdout; w=; url=; mirror=
while (( \$# )); do case "\$1" in
  -o) out="\$2"; shift 2 ;; -w) w="\$2"; shift 2 ;;
  -m|--max-time|--connect-timeout|--retry|--proto|--proto-redir|--socks5-hostname) shift 2 ;;
  http*) url="\$1"; shift ;; *) shift ;; esac; done
echo "\$url" >>"$TEST_ROOT/urls"
case "\$url" in https://mirror.example/*) mirror=1; url="\${url#https://mirror.example/}" ;; esac
repo=\${url#https://*/AFK-in-RL/}; repo=\${repo%%/*}
case "\$url" in
  */releases/latest) [[ -f "$TEST_ROOT/latest" ]] || exit 22; printf 'https://github.com/AFK-in-RL/%s/releases/tag/v%s\n' "\$repo" "\$(cat "$TEST_ROOT/latest")" ;;
  */CHANGELOG.md) [[ -f "$TEST_ROOT/changelog" ]] && cat "$TEST_ROOT/changelog" || exit 22 ;;
  */releases/download/*) f="$REL/\$repo/\${url##*/}"; [[ -f "\$f" ]] || exit 22
     if [[ -n "\$mirror" && -f "$TEST_ROOT/evil" ]]; then echo tampered >"\$out"; else cat "\$f" >"\$out"; fi ;;
  *) exit 22 ;;
esac
CURL
chmod 755 "$TEST_ROOT/stub/curl"; export PATH="$TEST_ROOT/stub:$PATH"

# --- 选择版本
echo 313.05 >"$TEST_ROOT/latest"; _ts_pick_version 2>/dev/null && [[ "$TS_PICK" == 313.05 ]] || fail "latest release not followed"
rm "$TEST_ROOT/latest"; printf '# Changelog\n\n## 330.01 — 2027-01-01\n\n## 313.05 — 2026-12-30\n' >"$TEST_ROOT/changelog"
_ts_pick_version 2>/dev/null && [[ "$TS_PICK" == 330.01 ]] || fail "changelog fallback"
rm "$TEST_ROOT/changelog"; _ts_pick_version 2>/dev/null && [[ "$TS_PICK" == "$TS_VER" ]] || fail "offline fallback to the built-in release"
echo 'x$(id)' >"$TEST_ROOT/latest"; _ts_pick_version 2>/dev/null && [[ "$TS_PICK" == "$TS_VER" ]] || fail "malformed tag used"
echo 311.02 >"$TEST_ROOT/latest"; _ts_pick_version 2>/dev/null && [[ "$TS_PICK" == "$TS_VER" ]] || fail "older 'latest' must not win over the built-in release"
MUSICBOX_TS_VERSION=v311.02 _ts_pick_version && [[ "$TS_PICK" == 311.02 ]] || fail "pinned version"
for bad in 300.07 1.0.0-rc.3 latest "312.25;id" 312; do _ts_pick_version "$bad" 2>/dev/null && fail "accepted version $bad"; done
pass "version choice: explicit, latest, changelog, then built-in"

# --- 下载与校验
d="$TEST_ROOT/dl"; mkdir "$d"
_ts_download "$d" tsubasa-tun 313.05 2>/dev/null || fail "download with the published checksum"
[[ "$(_ts_bin_version "$d/tsubasa-tun") $(_ts_bin_wire "$d/tsubasa-tun")" == "313.05 2" ]] || fail "version / wire parse"
cp "$REL/tsubasa/SHA256SUMS-313.05" "$TEST_ROOT/sums.bak"
sed -i 's/^......../deadbeef/' "$REL/tsubasa/SHA256SUMS-313.05"; _ts_download "$d" tsubasa-tun 313.05 2>/dev/null && fail "checksum mismatch accepted"
: >"$REL/tsubasa/SHA256SUMS-313.05"; _ts_download "$d" tsubasa-tun 313.05 2>/dev/null && fail "missing checksum accepted"
cp "$TEST_ROOT/sums.bak" "$REL/tsubasa/SHA256SUMS-313.05"
pass "downloads need a matching official checksum"

# --- 升级：同协议直接升，换协议先确认，失败回退
_ts_owned() { return 0; }; _ts_pid() { return 0; }; START_OK=0; _ts_start() { return $START_OK; }
T="$TS_HOME/tsubasa-tun"; ver() { _ts_bin_version "$T"; }
fake_bin "$T" tsubasa-tun 311.02 2
_ts_upgrade_main 313.05 </dev/null 2>/dev/null; [[ "$(ver)" == 313.05 ]] || fail "same-protocol upgrade"
_ts_upgrade_main 330.01 </dev/null 2>"$TEST_ROOT/o"; [[ "$(ver)" == 313.05 ]] || fail "protocol change went ahead unasked"
grep -q '2 → 3' "$TEST_ROOT/o" && grep -q '只在协议 2 上核对过' "$TEST_ROOT/o" || fail "protocol change not explained"
_ts_upgrade_main 330.01 <<<y >/dev/null 2>&1; [[ "$(ver)" == 330.01 ]] || fail "confirmed protocol change"
_ts_upgrade_main 313.05 </dev/null >/dev/null 2>&1; [[ "$(ver)" == 330.01 ]] || fail "downgrade without asking"
fake_bin "$T" tsubasa-tun 311.02 2; START_OK=1
_ts_upgrade_main 313.05 </dev/null >/dev/null 2>&1 && fail "failed upgrade reported as success"
[[ "$(ver)" == 311.02 && ! -e "$T.prev" ]] || fail "rollback"
fake_bin "$T" tsubasa-tun 300.07 1; START_OK=0
_ts_upgrade_main 313.05 </dev/null >/dev/null 2>&1; [[ "$(ver)" == 300.07 ]] || fail "leaving the old protocol must ask"
_ts_upgrade_main 313.05 <<<y >/dev/null 2>&1; [[ "$(ver)" == 313.05 ]] || fail "old protocol to new"
pass "upgrade follows releases, asks when the protocol changes, and rolls back"

# --- 路由器脚本
cat >"$TEST_ROOT/r.sh" <<'IN'
TR_TEST_SOURCE=1; TR_TEST_ROOT="$1"; . "$2"
die() { echo "not ok - router: $*" >&2; exit 1; }
T="$3"; A="$4"; mkdir -p "$LIB" "$ETC" "$R/tmp" "$R/etc/init.d"; : >"$CONF"
printf '#!/bin/sh\n%s\n' "$MARK" >"$INIT"; chmod 755 "$INIT"
need_root() { :; }; wait_listen() { return 0; }; listening() { return 1; }; room_for() { return 0; }; probe_wait() { return "$UP_AFTER"; }
old() { printf '#!/bin/sh\necho "yamabiko %s (wire protocol %s; go1 linux/%s; fec none)"\n' "$1" "$2" "$A" >"$BIN"; chmod 755 "$BIN"; }
up() { ( do_update "$@" ) >"$T/ro" 2>&1; }
probe() { return "$UP_NOW"; }
[ "$(old 312.25 2; bin_version; bin_wire)" = "$(printf '312.25\n2')" ] || die "version parse"
rel_ge 312.100 312.25 && ! rel_ge 310.29 312.25 && ! rel_ge "1.0.0-rc.3" 310.29 || die "version order"
UP_NOW=0; UP_AFTER=0; echo 313.05 >"$T/latest"; up || die "same-protocol update"; [ "$(bin_version)" = 313.05 ] || die "not updated to latest"
echo 330.01 >"$T/latest"; up && die "new protocol taken while the server is still old"; [ "$(bin_version)" = 313.05 ] || die "binary changed"
grep -q "VPS 仍是旧协议" "$T/ro" || die "reason not given"
UP_NOW=1; up || die "server already moved: update must go ahead"; [ "$(bin_version)" = 330.01 ] || die "not on the new protocol"
old 311.02 2; UP_NOW=0; UP_AFTER=1; up 313.05 && die "broken update reported as success"; [ "$(bin_version)" = 311.02 ] || die "no rollback"
rm "$T/latest"; old 313.05 2; UP_AFTER=0; up || die "offline"; [ "$(bin_version)" = 313.05 ] || die "offline fallback downgraded"
up 300.07 && die "old-generation version accepted"
# 镜像只用于安装包，校验值始终直接取自 GitHub
old 311.02 2; : >"$T/urls"; touch "$T/evil"; TR_MIRROR=https://mirror.example/; up 313.05 && die "tampered mirror accepted"
[ "$(bin_version)" = 311.02 ] || die "tampered archive installed"
grep -q "^https://mirror.example/.*SHA256SUMS" "$T/urls" && die "checksum fetched through the mirror"
rm "$T/evil"; up 313.05 || die "honest mirror"; [ "$(bin_version)" = 313.05 ] || die "mirror install"
IN
sh "$TEST_ROOT/r.sh" "$TEST_ROOT/router" "$ROOT_DIR/router/tsubasa-openwrt.sh" "$TEST_ROOT" "$A" || exit 1
pass "router: pairs with the server, refuses a one-sided protocol change, verifies mirrors"
echo "all version tracking tests passed"
