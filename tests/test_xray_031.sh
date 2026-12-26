#!/usr/bin/env bash
# v0.3.1: isolated configuration and transaction tests. Never start a service.
set -uo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf -- "$tmp"' EXIT
fail(){ printf 'not ok - %s\n' "$*" >&2; exit 1; }
for cmd in jq python3 openssl; do command -v "$cmd" >/dev/null || fail "$cmd missing"; done
bash -n "$root/musicbox.sh" || fail syntax
export SONGBOX_SOURCE_ONLY=1 SONGBOX_CFG_DIR="$tmp/db" MUSICBOX_TEST_SYSTEMD_DIR="$tmp/systemd"
export SONGBOX_SB_BIN="${SB_TEST_BIN:-$tmp/no-sb}" MUSICBOX_XR_BIN="${XRAY_TEST_BIN:-$tmp/no-xr}"
source "$root/musicbox.sh"
_log(){ :; }
_sb_log_cap(){ :; }
_sb_uses_legacy_domain_strategy(){ return 1; }
_listen_addr(){ echo 127.0.0.1; }
svc(){ fail "unexpected service action $*"; }
init_db || fail init
[[ "$VERSION" == 0.3.10 ]] || fail version
id=00000000-0000-4000-8000-000000000007
XR_ENC=mlkem768x25519plus.native.0rtt.TEST
XR_DEC=mlkem768x25519plus.native.600s.PRIVATE
if [[ -n "${XRAY_TEST_BIN:-}" ]]; then
    _xr_keys || fail gen
    mkdir -p "$SSL_DIR"
    openssl req -x509 -newkey rsa:2048 -keyout "$SSL_DIR/server.key" -out "$SSL_DIR/server.crt" \
      -nodes -days 1 -subj /CN=www.example.org >/dev/null 2>&1 || fail certificate
fi
jq -n --arg id "$id" --arg enc "$XR_ENC" --arg dec "$XR_DEC" '
 {port:32012,nginx:true,public_port:443,sni:"www.example.org",address:"www.example.org",mode:"packet-up",
 path:"/music-test",decryption:$dec,encryption:$enc,users:[{name:"a",secret:$id,enabled:true,routing:"block"},
 {name:"b",secret:"00000000-0000-4000-8000-000000000008",enabled:false}]} as $x |
 {singbox:{},snell:{},xray_core:{"vless-xhttp-enc":[$x],"vless-tcp-enc":[($x+{port:32013,nginx:false,public_port:32013,path:"",mode:"",outbound:"direct"})]},
 xray_routing:{port:42111,password:("a"*48)},routing_rules:[{type:"domain",match:"example.org",outbound:"block"}]}' >"$DB_FILE" || fail fixture
_xr_render >"$tmp/x.json" || fail render
jq -e 'all(.inbounds[]; .streamSettings.tlsSettings.rejectUnknownSni == true)' "$tmp/x.json" >/dev/null || fail reject-unknown-sni
generate_singbox_config "$tmp/s.json" || fail generate
jq -es '
 .[0] as $x|.[1] as $s|$s.inbounds[0] as $b|
 $b.listen=="127.0.0.1" and $b.listen_port==42111 and ($b.users|length)==2 and
 ($x.outbounds[0].protocol=="blackhole") and all($x.outbounds[]; .protocol!="freedom") and
 ([$x.outbounds[]|select(.protocol=="socks")|.settings.user]|sort)==([$b.users[].username]|sort) and
 all($x.outbounds[]|select(.protocol=="socks"); .settings.port==42111 and .settings.pass==("a"*48)) and
 any($s.route.rules[]; .action=="reject" and .domain_suffix==["example.org"]) and
 any($s.route.rules[]; .action=="reject" and .auth_user==["mbx:32012:97"]) and
 any($s.route.rules[]; .outbound=="direct" and .auth_user==["mbx:32013:97"]) and
 ($x.routing.rules|length)==3' "$tmp/x.json" "$tmp/s.json" >/dev/null || fail sharing
[[ -z "${XRAY_TEST_BIN:-}" ]] || _xr_test "$tmp/x.json" || fail xray
jq 'del(.xray_routing)' "$DB_FILE" >"$tmp/off"
_xr_render "$tmp/off" | jq -e '.outbounds[0].protocol=="freedom" and (has("routing")|not)' >/dev/null || fail off
jq '.xray_routing.port=32012' "$DB_FILE" >"$tmp/bad"
if _xr_render "$tmp/bad" >/dev/null 2>&1; then fail collision; fi
echo 'ok - authenticated bridge, host rules, port precedence, disabled user, port collision and off'
export MB_NG_ROWS
MB_NG_ROWS=$(_xr_ng_rows "$DB_FILE") || fail rows
python3 -I - "$root/musicbox.sh" "$tmp" <<'MB_CHECK' || exit 1
import sys, pathlib, types, json, os
P=pathlib.Path
script=P(sys.argv[1]).read_text()
src=script.split("<<'MB_NGINX_PY'\n",1)[1].split("\nMB_NGINX_PY\n",1)[0]
tmp=P(sys.argv[2])
sys.argv=['-','repair',str(tmp),str(tmp/'certs'),'debian','1','0']
m=types.ModuleType('nginx_fixture')
exec(compile(src,'embedded-nginx','exec'),m.__dict__)
m.root=tmp/'nginx'
folder=m.root/'conf.d'
folder.mkdir(parents=True)
a=folder/'example.conf'
b=folder/'other.conf'
base='server { listen 443 ssl; server_name www.example.org; # } ignored\n location / {return 404;} }\n'
a.write_text(base)
b.write_text('server {listen 443 ssl;server_name another.example.org;}')
def dump():
    return 'include conf.d/*.conf;\n'+''.join('# configuration file '+str(f)+':\n'+f.read_text()+'\n' for f in folder.glob('*.conf'))
def run(*args):
    if args==('nginx','-T'): return dump()
    assert args in [('nginx','-t'),('nginx','-s','reload')],args
    return ''
m.run=run
m.subprocess=types.SimpleNamespace(PIPE=-1,run=lambda *a,**k:types.SimpleNamespace(stderr=b'nginx/1.26.2'))
m.verify=lambda *a:None
m.apply()
t=a.read_text()
assert 'http2 on;' in t and 'proxy_pass https://127.0.0.1:32012;' in t and 'return 404;' in t
assert 'musicbox' not in b.read_text()
m.apply()
assert t==a.read_text()
manual=t.replace('proxy_read_timeout 3600s;', 'proxy_read_timeout 12s;')
assert manual!=t
a.write_text(manual)
try: m.apply()
except RuntimeError as e: assert '手工改动' in str(e)
else: raise AssertionError('edited managed block overwritten')
assert a.read_text()==manual
a.write_text(t)
m.rows[0]['port']=32019
def broken(stage,*args):
    if stage=='nginx': raise RuntimeError('simulated failure')
m.verify=broken
try: m.apply()
except RuntimeError as e: assert 'simulated' in str(e)
else: raise AssertionError('missed probe failure')
assert a.read_text()==t
m.verify=lambda *a:None
m.rows=[]
m.apply()
assert a.read_text()==base
m.rows=[dict(port=32019,public_port=8443,nginx_port=8443,path='/new',sni='new.example.org',address='new.example.org')]
m.apply()
site=folder/'musicbox-xhttp.conf'
assert 'listen 8443 ssl;' in site.read_text()
m.rows=[]
m.apply()
assert not site.exists()
print('ok - exact HTTPS host, unrelated site, idempotence, rollback, standalone, cleanup')
MB_CHECK

# Work in a disposable database. The service and Nginx stubs below never touch the host.
(
    printf '%s\n' '{"singbox":{},"snell":{},"xray_core":{},"routing_rules":[]}' >"$DB_FILE" || fail reset
    fixture='{"port":31111,"username":"old","password":"OLD","users":[
       {"name":"off","secret":"DISABLED","enabled":false},
       {"name":"expired","secret":"EXPIRED","expire_date":"2000-01-01"},
       {"name":"on","secret":"GOOD","enabled":true}]}'
    _sb_users socks "$fixture" | jq -e '.==[{"username":"on","password":"GOOD"}]' >/dev/null || fail active-users
    [[ "$(_instance_user_pairs socks "$fixture")" == "on|GOOD" ]] || fail subscription
    _sb_users socks '{"username":"old","password":"legacy"}' | jq -e '.[0].password=="legacy"' >/dev/null || fail legacy
    _db_apply --argjson item "$fixture" '.singbox.socks=[$item]' || fail users-db
    db_set_user_enabled singbox socks on false || fail disable
    cfg=$(jq -c '.singbox.socks[0]' "$DB_FILE") || fail fixture
    [[ -z "$(_instance_user_pairs socks "$cfg")" && -z "$(_primary_secret socks "$cfg")" ]] || fail fallback
    generate_singbox_config "$tmp/off-sb.json" || fail render-disabled
    jq -e '.inbounds==[]' "$tmp/off-sb.json" >/dev/null || fail disabled-listener
    db_set_user_enabled singbox socks on true || fail enable
    generate_singbox_config "$tmp/on-sb.json" || fail render-enabled
    jq -e '.inbounds[0].users==[{"username":"on","password":"GOOD"}]' "$tmp/on-sb.json" >/dev/null || fail enabled-listener
    for who in expired off on; do db_del_user singbox socks "$who" || fail remove-account; done
    cfg=$(jq -c '.singbox.socks[0]' "$DB_FILE") || fail reread
    [[ "$(_sb_users socks "$cfg")" == '[]' && -z "$(_instance_user_pairs socks "$cfg")" ]] || fail last-user
    _sb_inbound socks '{"port":31000,"auth_mode":"noauth"}' test 127.0.0.1 |
        jq -e 'length==1 and (.[0]|has("users")|not)' >/dev/null || fail explicit-noauth
    echo 'ok - disabled, expired, legacy, no-auth, last user, server and subscription parity'
    db_add_routing_rule all direct "" as_is || fail fallback-add
    db_add_routing_rule custom block example.org as_is || fail custom-add
    db_add_routing_rule restrict-bt block "" as_is || fail restrict-add
    jq -e '[.routing_rules[].type]==["custom","restrict-bt","all"]' "$DB_FILE" >/dev/null || fail order-written
    _db_apply '.routing_rules |= reverse' || fail old-db
    db_routing_rules | jq -e 'map(.type)==["restrict-bt","custom","all"]' >/dev/null || fail old-order
    generate_singbox_config "$tmp/order.json" || fail order-config
    jq -e '[.route.rules[] | select(.domain_suffix==["example.org"] or .network==["tcp","udp"])] |
        length==2 and .[0].action=="reject" and .[1].outbound=="direct"' "$tmp/order.json" >/dev/null || fail runtime-order
    echo 'ok - new and old routing rules keep fallback last'

    curl(){ return 1; }
    mkdir -p "$RULESET_DIR"
    printf 'SRS-current' >"$RULESET_DIR/geosite-cn.srs"
    if _ensure_ruleset geosite-cn refresh; then fail download-should-fail; fi
    [[ "$(cat "$RULESET_DIR/geosite-cn.srs")" == SRS-current ]] || fail lost-cache
    _mb_proxy_units | grep -Fx 'vless-snell-v5-shadowtls-backend' >/dev/null || fail missing-backend
    if _mb_proxy_units | grep -F 'vless-*' >/dev/null; then fail wildcard; fi
    echo 'ok - failed downloads retain cache, named units only'

    get_singbox_protocols(){ echo socks; }
    gen_hop_nat_script(){ :; }
    generate_singbox_config(){ :; }
    create_singbox_service(){ :; }
    svc(){ [[ "$1" == status && "$2" == "$SB_SVC" ]]; }
    if reload_config singbox >/dev/null 2>&1; then fail false-restart-success; fi

    (
        db_expired_users(){ printf '%s\n' 'singbox|socks|expired|2000-01-01'; }
        db_set_user_enabled(){ [[ "$*" == 'singbox socks expired false' ]]; }
        _refresh_subscription_files(){ printf 'refreshed\n' >"$tmp/refreshed"; }
        if check_and_disable_expired >/dev/null 2>&1; then fail expiry-reload-failure-hidden; fi
        [[ -s "$tmp/refreshed" ]] || fail stale-subscription-after-reload-failure
    ) || exit 1
    echo 'ok - expired users trigger subscription refresh even when the service fails to reload'

    site="$tmp/vless-sub.conf"
    printf 'alias %s/subscription/example/base64;\n' "$CFG" >"$site"
    cp "$site" "$tmp/original.conf"
    svc(){ printf '%s\n' "$*" >>"$tmp/services"; [[ "$*" == "status nginx" ]]; }
    nginx(){ [[ "$*" == '-t' ]] || return 1; }
    if _mb_apply_site "$site" >/dev/null 2>&1; then fail reload-should-fail; fi
    cmp -s "$site" "$tmp/original.conf" || fail site-rollback
    nginx(){ [[ "$*" == '-t' || "$*" == '-s reload' ]]; }
    _mb_apply_site "$site" || fail site-remove
    [[ ! -e "$site" ]] || fail site-still-there
    printf 'server {return 200;}\n' >"$site"
    if _mb_apply_site "$site" >/dev/null 2>&1; then fail unmanaged-site; fi
    [[ -s "$site" ]] || fail site-ownership
    if grep -Ev '^status nginx$' "$tmp/services" >/dev/null; then fail nginx-stop; fi
    echo 'ok - restart failure, Nginx reload rollback, ownership and no global stop'
) || exit 1
