#!/usr/bin/env bash
set -uo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() { echo "not ok - $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected [$1] == [$2]: $3"; }

export SONGBOX_SOURCE_ONLY=1
export SONGBOX_CFG_DIR="$TEST_ROOT/etc/vless-reality"
export SONGBOX_SB_BIN="$TEST_ROOT/usr/local/bin/sing-box"
export SONGBOX_SB_SERVICE_FILE="$TEST_ROOT/etc/init.d/vless-singbox"
mkdir -p "$(dirname "$SONGBOX_SB_BIN")" "$(dirname "$SONGBOX_SB_SERVICE_FILE")" "$SONGBOX_CFG_DIR"

# shellcheck source=../musicbox.sh
source "$ROOT_DIR/musicbox.sh"
export DISTRO=alpine

_log() { :; }
make_fake_bin() {
    local path="$1" version="$2"
    printf '#!/usr/bin/env bash\nprintf "sing-box version %s\\n"\n' "$version" >"$path"
    chmod +x "$path"
}
seed_old_install() {
    make_fake_bin "$SONGBOX_SB_BIN" 1.13.12
    printf 'old-config\n' >"$SB_CONFIG"
    printf 'old-service\n' >"$SONGBOX_SB_SERVICE_FILE"
    SERVICE_RUNNING=true
}

TARGET_VERSION=1.14.0
HEALTH_MODE=success
STOP_ALLOWED=true
_resolve_singbox_version() { echo "${1:-$TARGET_VERSION}"; }
_download_singbox_binary() { make_fake_bin "$2" "$1"; }
get_singbox_protocols() { echo socks; }
generate_singbox_config() { printf '{"inbounds":[]}\n' >"$1"; }
create_singbox_service() { printf 'new-service\n' >"$SONGBOX_SB_SERVICE_FILE"; }
svc() {
    case "$1" in
        status) [[ "$SERVICE_RUNNING" == "true" ]] ;;
        stop) [[ "$STOP_ALLOWED" == "true" ]] || return 1; SERVICE_RUNNING=false ;;
        start) SERVICE_RUNNING=true ;;
        *) return 0 ;;
    esac
}
_singbox_runtime_healthy() {
    [[ "$HEALTH_MODE" == "success" ]] && return 0
    [[ "$(_sb_version)" == "1.13.12" ]]
}

seed_old_install
upgrade_singbox_transactional "$TARGET_VERSION" || fail "transactional upgrade unexpectedly failed"
assert_eq "$(_sb_version)" "$TARGET_VERSION" "new binary version"
assert_eq "$(cat "$SB_CONFIG")" '{"inbounds":[]}' "candidate configuration installed"
assert_eq "$(cat "$SONGBOX_SB_SERVICE_FILE")" "new-service" "service unit rebuilt"
[[ "$SERVICE_RUNNING" == "true" ]] || fail "running service was not restarted"
pass "successful upgrade atomically installs and verifies the candidate"

seed_old_install
HEALTH_MODE=rollback
if upgrade_singbox_transactional "$TARGET_VERSION"; then
    fail "upgrade unexpectedly succeeded after runtime verification failure"
fi
assert_eq "$(_sb_version)" "1.13.12" "old binary restored"
assert_eq "$(cat "$SB_CONFIG")" "old-config" "old configuration restored"
assert_eq "$(cat "$SONGBOX_SB_SERVICE_FILE")" "old-service" "old service unit restored"
[[ "$SERVICE_RUNNING" == "true" ]] || fail "old service was not restarted after rollback"
pass "runtime failure restores the previous binary, config, and service"

seed_old_install
HEALTH_MODE=success
STOP_ALLOWED=false
if upgrade_singbox_transactional "$TARGET_VERSION"; then
    fail "upgrade unexpectedly succeeded when the running service could not stop"
fi
assert_eq "$(_sb_version)" "1.13.12" "binary unchanged after stop failure"
assert_eq "$(cat "$SB_CONFIG")" "old-config" "config unchanged after stop failure"
assert_eq "$(cat "$SONGBOX_SB_SERVICE_FILE")" "old-service" "service unit unchanged after stop failure"
[[ "$SERVICE_RUNNING" == "true" ]] || fail "service state changed after stop failure"
pass "a service stop failure aborts before changing installed files"

# 旧脚本遗留服务占用端口
STOP_ALLOWED=true
LEGACY_RUNNING=true
CONFLICT_COMM=xray; CONFLICT_UNIT=vless-reality
_sb_port_conflicts() { [[ "$LEGACY_RUNNING" == true ]] && echo "443 tcp $CONFLICT_COMM 99 $CONFLICT_UNIT"; return 0; }
svc() {
    if [[ "$2" == vless-reality ]]; then
        case "$1" in stop) LEGACY_RUNNING=false ;; start) LEGACY_RUNNING=true ;; enable|disable) LEGACY_BOOT=$1 ;; esac
        return 0
    fi
    case "$1" in status) [[ "$SERVICE_RUNNING" == true ]] ;; stop) SERVICE_RUNNING=false; STOPS=$((STOPS + 1)) ;; start) SERVICE_RUNNING=true ;; esac
}
ANSWER=no; _ask_yes() { [[ "$ANSWER" == yes ]]; }
_sb_show_start_failure() { DIAG=shown; }

seed_old_install; HEALTH_MODE=success; STOPS=0
upgrade_singbox_transactional "$TARGET_VERSION" 2>/dev/null && fail "declined upgrade must not succeed"
[[ "$LEGACY_RUNNING" == true && "$STOPS" == 0 && "$(_sb_version)" == 1.13.12 ]] || fail "declining must change nothing"
pass "declining to stop the legacy service changes nothing"

ANSWER=yes
upgrade_singbox_transactional "$TARGET_VERSION" 2>/dev/null || fail "upgrade with legacy service failed"
[[ "$LEGACY_RUNNING" == false && "$LEGACY_BOOT" == disable && "$(_sb_version)" == "$TARGET_VERSION" ]] || fail "legacy service not retired"
pass "a confirmed upgrade retires the legacy Xray service"

seed_old_install; HEALTH_MODE=rollback; LEGACY_RUNNING=true; DIAG=""
upgrade_singbox_transactional "$TARGET_VERSION" 2>/dev/null && fail "rollback expected"
[[ "$LEGACY_RUNNING" == true && "$LEGACY_BOOT" == enable && "$DIAG" == shown && "$(_sb_version)" == 1.13.12 ]] || fail "legacy service not restored"
pass "a failed upgrade shows the reason and restores the legacy service"

seed_old_install; HEALTH_MODE=success; CONFLICT_COMM=nginx; CONFLICT_UNIT=nginx; STOPS=0
upgrade_singbox_transactional "$TARGET_VERSION" 2>/dev/null && fail "foreign port holder must abort"
[[ "$STOPS" == 0 && "$(_sb_version)" == 1.13.12 ]] || fail "foreign port holder must leave Sing-box untouched"
CONFLICT_COMM=xray; CONFLICT_UNIT=$XR_SVC
upgrade_singbox_transactional "$TARGET_VERSION" 2>/dev/null && fail "own Xray service must not be stopped"
pass "other port holders abort the upgrade untouched"

# 端口冲突识别
unset -f _sb_port_conflicts
source <(sed -n '/^_sb_port_conflicts() {/,/^}/p' "$ROOT_DIR/musicbox.sh")
_pid_service() { echo unit$1; }
printf '{"inbounds":[{"type":"vless","listen":"0.0.0.0","listen_port":443},{"type":"tuic","listen":"::","listen_port":444}]}' >"$TEST_ROOT/c.json"
SS_T=""; SS_U=""
ss() { case "$*" in *-t*":443") printf '%s\n' "$SS_T" ;; *-u*":444") printf '%s\n' "$SS_U" ;; esac; }
chk() { assert_eq "$(_sb_port_conflicts "$TEST_ROOT/c.json")" "$1" "$2"; }
chk "" "free ports"
SS_T='LISTEN 0 4096 *:443 *:* users:(("xray",pid=7,fd=3))'; chk "443 tcp xray 7 unit7" "wildcard holder"
SS_T='LISTEN 0 4096 [::]:443 [::]:* users:(("nginx",pid=8,fd=3))'; chk "" "IPv6-only holder does not block IPv4"
SS_T='LISTEN 0 4096 *:443 *:* users:(("sing-box",pid=9,fd=3))'; chk "" "sing-box itself"
SS_T=""; SS_U='UNCONN 0 0 *:444 *:* users:(("hysteria",pid=5,fd=3))'; chk "444 udp hysteria 5 unit5" "UDP holder"
pass "port holders are identified per protocol and address"

echo "all transactional sing-box upgrade tests passed"
