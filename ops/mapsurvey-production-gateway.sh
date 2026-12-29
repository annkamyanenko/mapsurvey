#!/usr/bin/env bash
# Open only a separately prepared production survey, retaining the existing
# private preview gateway and deny-only alias. Requires backend scope guard.
set -Eeuo pipefail
umask 077
S=/etc/mapsurvey-preview
CONF=$S/nginx.conf
A=$S/production-gateway
UNIT=mapsurvey-preview-nginx
MODE=${1:-help}; shift || true
UUID=''
while (($#)); do case "$1" in --uuid) (($# >= 2)) || exit 2; UUID=$2; shift 2;; *) echo "Unknown argument" >&2; exit 2;; esac; done
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
if [[ "$MODE" == help ]]; then echo 'Usage: activate --uuid UUID | status | close';exit; fi
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root required.'
[[ -r "$S/ip" && -r "$S/survey" && -r "$CONF" && -r "$S/token" && -r "$S/cookie" ]] || fail 'Existing private preview missing.'
exec 9>"$S/lock"; flock -n 9 || fail 'Preview operation in progress.'
IP=$(cat "$S/ip")
PREVIEW=$(cat "$S/survey")
install -d -m 700 "$A"
if [[ "$MODE" == activate ]]; then
 [[ "$UUID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ && "$UUID" != "$PREVIEW" ]] || fail 'Expected separate canonical production UUID.'
 [[ ! -e "$A/active.sha" ]] || fail 'Production gateway already active; close first.'
 [[ ! -e "$A/nginx.before" || "$(sha "$CONF")" == "$(sha "$A/nginx.before")" ]] || fail 'Interrupted previous deployment; original config does not match; review.'
else
 [[ -r "$A/uuid" && -r "$A/active.sha" && -r "$A/nginx.before" ]] || fail 'Production gateway is not active.'
 UUID=$(cat "$A/uuid")
 [[ "$(sha "$CONF")" == "$(cat "$A/active.sha")" ]] || fail 'Config changed after activation; manual review required; no overwrite.'
fi
# Only exact production URLs are publicly proxied. The guard checks the same
# path and a proxy-only header. No public media, arbitrary API, download,
# report, upload, admin, editor, results, root, or test-survey access.
generate(){
 /usr/bin/python3 - "$A/nginx.before" "$A/nginx.candidate" "$S" "$IP" "$UUID" <<'PY'
from pathlib import Path
import re,sys
source,target,state,ip,uuid=sys.argv[1:]
text=Path(source).read_text()
token=(Path(state)/'token').read_text().strip()
cookie=(Path(state)/'cookie').read_text().strip()
assert re.fullmatch('[a-f0-9]{64}',token) and re.fullmatch('[a-f0-9]{64}',cookie)
assert text.count(' server {\n  listen 443 ssl default_server;')==1
start=text.index(' server {\n  listen 443 ssl default_server;')
# A deny-only alias may follow; do not modify it.
end=text.find('\n server {',start+1)
if end<0: end=len(text)-2
block=text[start:end]
gate='  location / {\n   if ($http_cookie !~ "(^|;[ ]*)__Host-ms_preview='+cookie+'(;|$)") { return 404; }'
# The installed audited config includes this exact descriptive comment.
# Accept only these two exact spellings of the original cookie gate.
documented_gate=gate.replace('  location / {\n','  location / {\n   # Every app endpoint (including assets and administration) is cookie-gated.\n',1)
matches=[candidate for candidate in (gate,documented_gate) if block.count(candidate)==1]
assert len(matches)==1, 'Unexpected private gate; refusing to alter.'
gate=matches[0]
assert block.count('location = /preview/'+token)==1
assert 'proxy_set_header X-Mapsurvey-Production' not in block
# Keep existing preview cookie gate but force marker to preview, ignoring inbound header.
block=block.replace('   proxy_pass http://127.0.0.1:8000;','   proxy_pass http://127.0.0.1:8000;\n   proxy_set_header X-Mapsurvey-Production 0;',1)
# Shared headers/timings match current proxy. Public blocks preserve trusted exact Host.
def public_proxy():
    return f'''   proxy_pass http://127.0.0.1:8000;
   proxy_set_header Host {ip};
   proxy_set_header X-Forwarded-Proto https;
   proxy_set_header X-Forwarded-Host {ip};
   proxy_set_header X-Forwarded-Port 443;
   proxy_set_header X-Forwarded-For "";
   proxy_set_header X-Real-IP "";
   proxy_set_header Forwarded "";
   proxy_set_header Connection "";
   proxy_set_header X-Mapsurvey-Production 1;
   proxy_hide_header Referrer-Policy;
   proxy_hide_header Cache-Control;
   proxy_hide_header X-Robots-Tag;
   proxy_hide_header X-Content-Type-Options;
   proxy_http_version 1.1;
   proxy_read_timeout 60s;
'''
def exact(path,methods):
    allowed='|'.join(methods)
    return f'''  location = {path} {{
   if ($request_method !~ "^({allowed})$") {{ return 404; }}
{public_proxy()}  }}
'''
def prefix(path):
    return f'''  location ^~ {path} {{
   if ($request_method !~ "^(GET|HEAD)$") {{ return 404; }}
{public_proxy()}  }}
'''
public='  # mapsurvey-production-gateway begin\n'
# Stable invitation URL: genuine static welcome, no tracking, no external assets.
# Consent and research detail remain in the survey itself.
cover_html=("<!doctype html><html lang='ru'><head><meta charset='utf-8'>"
    "<meta name='viewport' content='width=device-width, initial-scale=1'>"
    "<meta name='robots' content='noindex,nofollow'><title>Места, которые важны</title>"
    "<style>*{box-sizing:border-box}html{font-family:system-ui,-apple-system,BlinkMacSystemFont,Arial,sans-serif;color:#181818;background:#faf9f6}"
    "body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:32px}"
    "main{width:min(100%,600px);padding:48px 0}p.kicker{font-size:12px;letter-spacing:.13em;text-transform:uppercase;font-weight:650;margin:0 0 42px;color:#686868}"
    "h1{font-size:clamp(2.5rem,9vw,4.8rem);line-height:1.04;letter-spacing:-.05em;margin:0 0 22px;font-weight:650}"
    "p.lead{font-size:clamp(1.05rem,3vw,1.3rem);line-height:1.55;max-width:480px;color:#4b4b4b;margin:0 0 35px}"
    ".button{display:inline-flex;align-items:center;justify-content:center;min-height:56px;padding:14px 26px;background:#181818;color:white;text-decoration:none;border-radius:4px;font-size:17px;font-weight:600}"
    ".button:focus-visible{outline:3px solid #6f6f6f;outline-offset:4px}footer{margin-top:55px;padding-top:18px;border-top:1px solid #d5d3cf;color:#777;font-size:13px}</style>"
    "</head><body><main><p class='kicker'>Социокультурный опрос</p><h1>Места, которые важны</h1>"
    "<p class='lead'>Пойменные территории Урала · Оренбург.<br>Исследуем, какие места у реки значимы для жителей. Участие добровольное.</p>"
    f"<a class='button' href='/surveys/{uuid}/'>Начать опрос&nbsp; →</a>"
    "<footer>Оренбург · река Урал</footer></main></body></html>")
assert '"' not in cover_html and '$' not in cover_html
public+=f"""  location = /survey/ {{
   if ($request_method !~ "^(GET|HEAD)$") {{ return 404; }}
   default_type text/html;
   charset utf-8;
   add_header Cache-Control "no-store" always;
   add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
   add_header Referrer-Policy "no-referrer" always;
   add_header X-Content-Type-Options nosniff always;
   add_header Content-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'" always;
   return 200 "{cover_html}";
  }}
  location = /survey {{ if ($request_method !~ "^(GET|HEAD)$") {{ return 404; }} return 308 /survey/; }}
"""

for suffix,methods in [('',('GET',)),('general/',('GET','POST')),('places/',('GET','POST')),('thanks/',('GET',))]:
    public+=exact('/surveys/'+uuid+'/'+suffix,methods)
public+=prefix('/staticfiles/')+prefix('/static/')
# Analytics is not required for answers and may accept arbitrary session IDs.
# Anonymous analytics gets 204; preserve existing authorized preview behavior.
public+='''  location = /surveys/track/event/ {
   if ($request_method != POST) { return 404; }
   return 204;
  }
'''
public+='  # mapsurvey-production-gateway end\n'
block=block.replace(gate,public+gate,1)
Path(target).write_text(text[:start]+block+text[end:])
PY
 chmod 600 "$A/nginx.candidate"
}
reload_candidate(){
 /usr/sbin/nginx -t -c "$A/nginx.candidate" || return 1
 cp -a "$CONF" "$A/nginx.previous"
 mv -f "$A/nginx.candidate" "$CONF"
 if ! systemctl reload "$UNIT"; then
  mv -f "$A/nginx.previous" "$CONF"
  systemctl reload "$UNIT" || true
  return 1
 fi
 rm -f "$A/nginx.previous"
 sleep 1
}
restore(){ cp -a "$A/nginx.before" "$A/nginx.candidate"; reload_candidate; }
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12)
backend_code(){
 "${LOCAL[@]}" -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000$1"
}
public_code(){
 "${LOCAL[@]}" --connect-to "$IP:443:127.0.0.1:443" -o /dev/null -w '%{http_code}' "https://$IP$1"
}
preflight(){
 # No following entry redirect (no test response/session is intentionally made).
 local code path
 code=$(backend_code "/surveys/$UUID/")
 [[ "$code" == 302 || "$code" == 303 ]] || fail 'Backend production entry did not redirect; backend scope not ready.'
 for path in / /admin/ /accounts/login/ /editor/ "/surveys/$PREVIEW/" "/surveys/$UUID/download" "/surveys/$UUID/report/" "/surveys/$UUID/upload/" "/surveys/$UUID/unknown-section/" /surveys/track/event/; do
  [[ "$(backend_code "$path")" == 404 ]] || fail "Backend scope not ready for blocked path: $path"
 done
 echo 'Backend production scope verified before exposure.'
}
verify(){
 local code path
 code=$(public_code "/surveys/$UUID/")
 [[ "$code" == 302 || "$code" == 303 ]] || fail 'Production entry did not redirect.'
 for path in / /admin/ /accounts/login/ /editor/ "/surveys/$PREVIEW/" "/surveys/$UUID/download" "/surveys/$UUID/report/" "/surveys/$UUID/upload/" "/surveys/$UUID/unknown-section/" /results/;do
  [[ "$(public_code "$path")" == 404 ]] || fail "Public gateway failed blocked path: $path"
 done
 [[ "$("${LOCAL[@]}" --connect-to "$IP:443:127.0.0.1:443" -X POST -o /dev/null -w '%{http_code}' "https://$IP/surveys/track/event/")" == 204 ]] || fail 'Analytics no-op check failed.'
 [[ "$(public_code /survey/)" == 200 ]] || fail 'Welcome page unavailable.'
 echo 'Verified welcome, public entry redirect, private routes denied, analytics no-op.'
}
case "$MODE" in
 activate)
  preflight
  if [[ ! -f "$A/nginx.before" ]]; then cp -a "$CONF" "$A/nginx.before";fi
  trap 'rc=$?; trap - EXIT; if ((rc)); then set +e; (restore); rm -f "$A/active.sha" "$A/uuid"; echo "Production activation failed; original private gateway restoration attempted." >&2; fi; exit "$rc"' EXIT
  generate
  reload_candidate
  verify
  printf '%s\n' "$UUID" >"$A/uuid";sha "$CONF" >"$A/active.sha"
  trap - EXIT
  echo "Production entry open: https://$IP/survey/"
  ;;
 status) verify;;
 close)
  restore
  [[ "$(public_code "/surveys/$UUID/")" == 404 ]] || fail 'Production did not close; inspect gateway.'
  rm -f "$A"/{active.sha,uuid,nginx.before}
  echo 'Production closed; old private gateway restored.'
  ;;
 *) fail 'Unknown mode.';;
esac
