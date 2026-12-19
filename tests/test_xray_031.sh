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
[[ "$VERSION" == 0.3.1 ]] || fail version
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
