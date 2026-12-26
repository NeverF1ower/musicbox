#!/usr/bin/env bash
# Offline integration fixtures. No service, root access or network required.
set -uo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf -- "$tmp"' EXIT
fail(){ echo "not ok - $*" >&2; exit 1; }
command -v jq >/dev/null || fail "install jq"
bash -n "$root/musicbox.sh" || fail syntax
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$tmp/db" MUSICBOX_TEST_SYSTEMD_DIR="$tmp/systemd"
export MUSICBOX_XR_BIN="${XRAY_TEST_BIN:-$tmp/no-binary}"
source "$root/musicbox.sh"
get_ipv4(){ echo 192.0.2.1; }
get_ipv6(){ echo ""; }
get_ip_country(){ echo XX; }
node_name(){ echo test; }
_cert_real_for(){ return 0; }
_listen_addr(){ echo 127.0.0.1; }
# Tests must never touch the real service manager.
svc(){ fail "unexpected service action $*"; }
init_db || fail init
[[ "$VERSION" == 0.3.10 && "$(proto_core vless-reality)" == singbox &&
   "$(proto_core snell-v6)" == snell && "$(proto_core vless-xhttp-enc)" == xray_core ]] || fail identity
_ask_yes(){ return 0; }
select_protocol <<<"19,20,21" >/dev/null 2>&1 || fail menu
[[ "${SELECTED_PROTOCOLS[*]}" == "$XR_PROTOCOLS" ]] || fail options
echo 'ok - 19/20/21 and old protocol dispatch'
XR_ENC=mlkem768x25519plus.native.0rtt.TestClient
XR_DEC=mlkem768x25519plus.native.600s.TestPrivate
if [[ -n "${XRAY_TEST_BIN:-}" ]]; then
    _xr_keys || fail vlessenc
    mkdir -p "$SSL_DIR"
    openssl req -x509 -newkey rsa:2048 -keyout "$SSL_DIR/server.key" -out "$SSL_DIR/server.crt" \
        -nodes -days 1 -subj /CN=cdn.example.com >/dev/null 2>&1 || fail test-cert
fi
user_id=00000000-0000-4000-8000-000000000001
bad=00000000-0000-4000-8000-000000000002
expired=00000000-0000-4000-8000-000000000003
p=vless-xhttp-enc
base=$(jq -nc --arg id "$user_id" --arg bad "$bad" --arg ex "$expired" --arg e "$XR_ENC" --arg d "$XR_DEC" '
  {port:10019,public_port:8443,address:"cdn.example.com",sni:"cdn.example.com",mode:"auto",path:"/demo",nginx:false,
   encryption:$e,decryption:$d,users:[{name:"a",enabled:true,secret:$id},
       {name:"b",enabled:false,secret:$bad},{name:"c",enabled:true,secret:$ex,expire_date:"2000-01-01"}]}') || fail fixture
_db_apply --argjson a "$base" '
  .xray_core={"vless-xhttp-enc":[$a,($a+{port:10022,public_port:9443})],
  "vless-xhttp-cdn":[($a+{port:10020,public_port:443,nginx:true,mode:"packet-up"})],
  "vless-tcp-enc":[($a+{port:10021,public_port:10443,path:"",mode:""})]}' || fail db
db_migrate_legacy || fail migration
[[ "$(is_internal_port_occupied 10020)" == vless-xhttp-cdn ]] || fail reservation
_xr_render "$DB_FILE" >"$tmp/check.json" || fail render
jq -e --arg id "$user_id" --arg d "$XR_DEC" '
  (.inbounds|length)==4 and all(.inbounds[];
  (.settings.clients|length)==1 and .settings.clients[0].id==$id and
   .settings.clients[0].flow=="xtls-rprx-vision" and .settings.decryption==$d and
   .streamSettings.security=="tls") and
   any(.inbounds[]; .port==10021 and .streamSettings.network=="tcp" and (.streamSettings|has("xhttpSettings")|not))
   and any(.inbounds[]; .port==10020 and .listen=="127.0.0.1")' "$tmp/check.json" >/dev/null || fail shape
if [[ -n "${XRAY_TEST_BIN:-}" ]]; then _xr_test "$tmp/check.json" || fail Xray; fi
echo 'ok - Xray rendering, user state and TCP/loopback routing'
gen_clash_sub >"$tmp/clash.yaml" || fail clash
gen_surge_vless_sub >"$tmp/surge.conf" || fail surge
gen_surge_sub >"$tmp/old.conf" || fail compat
_all_share_links_plain >"$tmp/links" || fail links
for f in clash.yaml surge.conf links; do
    grep -Fq "$XR_ENC" "$tmp/$f" || fail "$f ENC"
    grep -Fq -e "$XR_DEC" -e "$bad" -e "$expired" "$tmp/$f" && fail "secret or inactive user in $f"
done
grep -q ' = vless,' "$tmp/old.conf" && fail 'legacy surge'
[[ "$(grep -c 'network: xhttp' "$tmp/clash.yaml")" == 3 ]] || fail 'XHTTP count'
[[ "$(grep -c 'network: tcp' "$tmp/clash.yaml")" == 1 ]] || fail 'TCP count'
grep -q 'port: 8443' "$tmp/clash.yaml" && grep -q 'xhttp-mode=packet-up' "$tmp/surge.conf" || fail ext
[[ "$(grep '^  - name: test-' "$tmp/clash.yaml" | sort -u | wc -l)" -eq 4 ]] || fail duplicates
link=$(grep 'type=xhttp' "$tmp/links" | head -1)
parse_share_link "$link" | jq -e --arg e "$XR_ENC" '.encryption==$e and .requires_xray and .path=="/demo"' >/dev/null || fail link
if [[ -n "${MIHOMO_TEST_BIN:-}" ]]; then
    sed '/GEOIP,CN,DIRECT/d' "$tmp/clash.yaml" >"$tmp/local.yaml"
    "$MIHOMO_TEST_BIN" -t -d "$tmp" -f "$tmp/local.yaml" || fail mihomo
fi
echo 'ok - OpenClash, Surge, legacy Surge and VLESS URI'
db_set_user_enabled xray_core "$p" a false || fail disable
[[ -z "$(_instance_user_pairs "$p" "$(db_inst xray_core "$p" 10019)")" ]] || fail revoked
_xr_render | jq -e 'all(.inbounds[]|select(.port==10019); .settings.clients==[])' >/dev/null || fail disabled
# Simulate failed and successful activation without modifying host services.
_xr_apply(){ return 1; }
cp "$DB_FILE" "$tmp/before"
inst=$(jq -c 'del(.users)|.port=10666' <<<"$base")
if _xr_register "$p" "$inst" "" "$user_id"; then fail 'activation failure ignored'; fi
cmp -s "$tmp/before" "$DB_FILE" || fail rollback
_xr_apply(){ return 0; }
_xr_register "$p" "$inst" "" "$user_id" || fail commit
[[ "$(db_count_instances xray_core "$p")" == 3 ]] || fail missing
[[ "$(db_get_user_field xray_core "$p" a enabled)" == false ]] || fail reenabled
if _xr_register "$p" "$inst" "" "$user_id"; then fail 'duplicate port'; fi
echo 'ok - disabled user, duplicate port, DB rollback and commit'
