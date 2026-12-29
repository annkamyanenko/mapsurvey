#!/usr/bin/env bash
# Add a parallel, optional sslip.io hostname to the existing native Mapsurvey
# private preview. No domain account, proxy, questionnaire data, or IP migration.
# Run on authorized Debian VPS root only, after validating immutable SHA256.
set -Eeuo pipefail
umask 077
S=/etc/mapsurvey-preview
BASE=/opt/mapsurvey-native
ENVFILE=$BASE/private/app.env
NGINX=$S/nginx.conf
ACME=$S/acme
CERTBOT=$S/certbot/bin/certbot
UNIT=mapsurvey-preview-nginx
OLDTIMER=mapsurvey-preview-renew
A=$S/alias-state
TIMER=mapsurvey-preview-alias-renew
SERVICES=(mapsurvey-native-web mapsurvey-native-celery)
MODE=${1:-help}
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
if [[ "$MODE" == help ]]; then echo 'Usage: prepare | activate | status | link | remove'; exit; fi
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root required.'
[[ -f "$S/prepared" && -f "$S/token" && -f "$S/cookie" && -f "$S/survey" && -x "$CERTBOT" ]] || fail 'An active private IP preview is required.'
[[ -r "$ENVFILE" && -r "$S/app.env.active.sha" && -r "$NGINX" ]] || fail 'Existing audited preview state missing.'
exec 9>"$S/lock"; flock -n 9 || fail 'Existing preview operation is busy.'
IP=$(cat "$S/ip")
ALIAS=${IP//./-}.sslip.io
CERTDIR=$ACME/live/mapsurvey-preview-alias
/usr/bin/python3 - "$IP" <<'PY'
import ipaddress,sys
ip=ipaddress.IPv4Address(sys.argv[1])
assert ip.is_global and not ip.is_multicast and str(ip)==sys.argv[1]
PY
install -d -m 700 "$A"
check_env(){ [[ "$(sha "$ENVFILE")" == "$(cat "$S/app.env.active.sha")" ]] || fail 'App environment changed outside audited workflow; review and reconcile SHA before alias setup.'; }
check_conf(){
 if [[ -f "$A/config.sha" ]]; then
  [[ "$(sha "$NGINX")" == "$(cat "$A/config.sha")" ]] || fail 'Nginx configuration changed after alias setup; manual review required; no overwrite.'
 else
  [[ ! -f "$A/nginx.before" ]] || [[ "$(sha "$NGINX")" == "$(sha "$A/nginx.before")" ]] || fail 'Interrupted alias setup; manual review required.'
 fi
}
verify_dns(){
 /usr/bin/python3 - "$ALIAS" "$IP" <<'PY'
import socket,sys
host,ip=sys.argv[1:]
actual={a[4][0] for a in socket.getaddrinfo(host,443,socket.AF_INET)}
assert actual=={ip}, 'Alias does not resolve exclusively to this VPS'
print('Alias resolves to VPS IP.')
PY
}
generate(){
 # Starting from the exact previous IP config, add only a host-gated ACME
 # listener and, optionally, a second TLS virtual host. Never expose IP token.
 local mode=$1
 /usr/bin/python3 - "$A/nginx.before" "$A/nginx.candidate" "$S" "$A" "$IP" "$ALIAS" "$mode" <<'PY'
from pathlib import Path
import re,sys
base,out,state,alias_state,ip,host,mode=sys.argv[1:]
s=Path(base).read_text()
token=(Path(state)/'token').read_text().strip()
cookie=(Path(state)/'cookie').read_text().strip()
survey=(Path(state)/'survey').read_text().strip()
assert re.fullmatch('[a-f0-9]{64}',token) and re.fullmatch('[a-f0-9]{64}',cookie)
assert re.fullmatch('[a-f0-9-]{36}',survey)
http='  listen 80 default_server;\n  server_name '+ip+';\n  if ($host != "'+ip+'") { return 404; }'
assert s.count(http)==1, 'Unexpected HTTP listener; refusing to alter.'
assert s.count(' listen 443 ssl default_server;')==1 and s.count(' location = /preview/'+token)==1
http_alias='  listen 80 default_server;\n  server_name '+ip+' '+host+';\n  if ($host !~ "^(?:'+re.escape(ip)+'|'+re.escape(host)+')$") { return 404; }'
s=s.replace(http,http_alias,1)
if mode!='http':
    marker=' server {\n  listen 443 ssl default_server;'
    i=s.index(marker)
    assert s.endswith(' }\n}\n'), 'Unexpected end of original config'
    original=s[i:-2]
    alias=original.replace('listen 443 ssl default_server;', 'listen 443 ssl;',1)
    alias=alias.replace('server_name '+ip+';', 'server_name '+host+';',1)
    alias=alias.replace('if ($host != "'+ip+'")','if ($host != "'+host+'")',1)
    alias=alias.replace('/live/mapsurvey-preview/', '/live/mapsurvey-preview-alias/')
    alias=alias.replace('shared:mapsurveypreview:1m','shared:mapsurveypreviewalias:1m')
    assert alias.count('/live/mapsurvey-preview-alias/')==2 and '/live/mapsurvey-preview/' not in alias
    if mode=='deny':
        idx=alias.index('  location = /preview/'+token)
        alias=alias[:idx]+'  location / { return 404; }\n }\n'
    else:
        newcookie=(Path(alias_state)/'cookie').read_text().strip()
        assert re.fullmatch('[a-f0-9]{64}',newcookie) and cookie!=newcookie
        alias=alias.replace(cookie,newcookie)
        alias=alias.replace('https://'+ip+'/surveys/','https://'+host+'/surveys/')
        alias=alias.replace('proxy_set_header Host '+ip+';', 'proxy_set_header Host '+host+';')
        alias=alias.replace('proxy_set_header X-Forwarded-Host '+ip+';', 'proxy_set_header X-Forwarded-Host '+host+';')
        assert 'https://'+ip+'/surveys/' not in alias and cookie not in alias
    s=s[:-2]+alias+'}\n'
Path(out).write_text(s)
PY
 chmod 600 "$A/nginx.candidate"
}
reload_candidate(){
 /usr/sbin/nginx -t -c "$A/nginx.candidate" || return 1
 cp -a "$NGINX" "$A/nginx.previous"
 mv -f "$A/nginx.candidate" "$NGINX"
 if ! systemctl reload "$UNIT"; then
  mv -f "$A/nginx.previous" "$NGINX"
  systemctl reload "$UNIT" || true
  return 1
 fi
 sha "$NGINX" >"$A/config.sha"
 rm -f "$A/nginx.previous"
 sleep 1
}
restore_conf(){
 cp -a "$A/nginx.before" "$A/nginx.candidate"
 reload_candidate
}
setup_timer(){
 for f in "$TIMER.service" "$TIMER.timer"; do
  [[ ! -e /etc/systemd/system/"$f" || -f "$A/timer-owned" ]] || fail 'Unrelated renewal timer exists.'
 done
 touch "$A/timer-owned"
 cat >/etc/systemd/system/"$TIMER.service" <<EOF
[Unit]
Description=Renew Mapsurvey optional alias certificate
After=network-online.target $UNIT.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$CERTBOT --config-dir $ACME --work-dir $S/acme-work --logs-dir $S/acme-logs renew --quiet --cert-name mapsurvey-preview-alias --deploy-hook "/bin/systemctl reload $UNIT.service"
EOF
 cat >/etc/systemd/system/"$TIMER.timer" <<EOF
[Unit]
Description=Twice daily Mapsurvey alias renewal check
[Timer]
OnCalendar=*-*-* 06,18:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
 chmod 644 /etc/systemd/system/"$TIMER.service" /etc/systemd/system/"$TIMER.timer"
 systemctl daemon-reload
 systemctl enable --now "$TIMER.timer"
}
verify_cert(){
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkhost "$ALIAS"
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkend 3600
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -dates
}
CURL=(curl --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 25)
check_denied(){
 local host path
 for host in "$IP" "$ALIAS"; do
  for path in / /admin/ /accounts/login/; do
   [[ "$("${CURL[@]}" --connect-to "$host:443:127.0.0.1:443" -o /dev/null -w '%{http_code}' "https://$host$path")" == 404 ]] || fail 'Unauthenticated gateway test failed.'
  done
 done
 echo 'Both gateways deny unauthenticated traffic.'
}
check_backend(){
 local n
 for n in {1..30}; do curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1 && return; sleep 1; done
 return 1
}
edit_env(){
 check_env
 cp -a "$ENVFILE" "$A/app.env.before"
 cp -a "$S/app.env.active.sha" "$A/app.env.sha.before"
 /usr/bin/python3 - "$ENVFILE" "$IP" "$ALIAS" <<'PY'
import sys,pathlib,os,re,tempfile
p,ip,alias=sys.argv[1:]; p=pathlib.Path(p); st=p.stat()
lines=p.read_text().splitlines(); indexes=[i for i,x in enumerate(lines) if re.match(r'^\s*DJANGO_ALLOWED_HOSTS=',x)]
assert len(indexes)==1
i=indexes[0]
value=lines[i].split('=',1)[1].strip().strip('"\'')
hosts=value.split()
assert ip in hosts and alias not in hosts and all(re.fullmatch(r'[A-Za-z0-9.:-]+',h) for h in hosts)
lines[i]="DJANGO_ALLOWED_HOSTS='"+' '.join(hosts+[alias])+"'"
fd,tmp=tempfile.mkstemp(dir=p.parent,prefix='alias-env.')
try:
 with os.fdopen(fd,'w') as f: f.write('\n'.join(lines)+'\n');f.flush();os.fsync(f.fileno())
 os.chmod(tmp,st.st_mode&0o777);os.chown(tmp,st.st_uid,st.st_gid);os.replace(tmp,p)
finally:
 if os.path.exists(tmp):os.unlink(tmp)
PY
 sha "$ENVFILE" >"$S/app.env.active.sha"
 sha "$ENVFILE" >"$A/app.env.sha.after"
 systemctl restart "${SERVICES[@]}"
 check_backend
 (
  set -a; . "$ENVFILE"; set +a
  export HOME=$BASE/state PYTHONDONTWRITEBYTECODE=1
  cd "$BASE/source"
  runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" manage.py check
  runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" manage.py shell -c "from django.conf import settings; from django.test import RequestFactory; assert '$ALIAS' in settings.ALLOWED_HOSTS and 'https://$ALIAS' in settings.CSRF_TRUSTED_ORIGINS; assert RequestFactory().get('/',HTTP_HOST='$ALIAS',HTTP_X_FORWARDED_PROTO='https').is_secure(); assert settings.CSRF_COOKIE_SECURE and settings.SESSION_COOKIE_SECURE; print('Alias allowed, secure and CSRF trusted')"
 )
}
restore_env(){
 [[ -f "$A/app.env.before" ]] || return 0
 if [[ -f "$A/app.env.sha.after" ]]; then
  [[ "$(sha "$ENVFILE")" == "$(cat "$A/app.env.sha.after")" ]] || fail 'App env modified since alias activation; preserve backup for manual merge.'
 fi
 cp -a "$A/app.env.before" "$ENVFILE.alias.restore"
 mv -f "$ENVFILE.alias.restore" "$ENVFILE"
 cp -a "$A/app.env.sha.before" "$S/app.env.active.sha"
 systemctl restart "${SERVICES[@]}"
 check_backend
 rm -f "$A"/app.env.{before,sha.before,sha.after}
}
test_entry(){
 local host=$1
 local temp="$A/check"; install -d -m 700 "$temp"
 printf 'url = "https://%s/preview/%s"\n' "$host" "$(cat "$S/token")" >"$temp/entry.conf"
 local entry result code effective
 entry=$("${CURL[@]}" --connect-to "$host:443:127.0.0.1:443" --config "$temp/entry.conf" -c "$temp/cookies" -D "$temp/headers" -o /dev/null -w '%{http_code}')
 [[ "$entry" == 303 ]] && grep -iq '^Set-Cookie: __Host-ms_preview=.*; Path=/; Secure; HttpOnly; SameSite=Lax' "$temp/headers" || fail 'Entry secure cookie test failed.'
 result=$("${CURL[@]}" --connect-to "$host:443:127.0.0.1:443" -b "$temp/cookies" -c "$temp/cookies" --location --max-redirs 8 --proto-redir =https -o /dev/null -w '%{http_code} %{url_effective}' "https://$host/surveys/$(cat "$S/survey")/")
 read -r code effective <<<"$result"
 [[ "$code" == 200 && "$effective" == "https://$host/surveys/$(cat "$S/survey")/"* ]] || fail 'Survey failed or redirected to different host.'
 rm -rf "$temp"
 echo "Entry and survey GET verified on $host"
}
case "$MODE" in
 prepare)
  [[ ! -f "$A/active" ]] || fail 'Alias is active already.'
  check_env; check_conf; verify_dns
  if [[ ! -f "$A/nginx.before" ]]; then cp -a "$NGINX" "$A/nginx.before"; fi
  trap 'rc=$?; trap - EXIT; if ((rc)); then set +e; (restore_conf); echo "Alias setup failed; original IP configuration restoration attempted." >&2; fi; exit "$rc"' EXIT
  generate http; reload_candidate
  if [[ ! -r "$CERTDIR/fullchain.pem" ]]; then
   "$CERTBOT" --config-dir "$ACME" --work-dir "$S/acme-work" --logs-dir "$S/acme-logs" certonly --non-interactive --agree-tos --webroot --webroot-path /var/www/mapsurvey-preview-acme --cert-name mapsurvey-preview-alias --server https://acme-v02.api.letsencrypt.org/directory -d "$ALIAS"
  fi
  verify_cert
  generate deny; reload_candidate
  setup_timer
  check_denied
  touch "$A/prepared"; trap - EXIT
  echo "Alias HTTPS ready, app still denied at https://$ALIAS/ (expected 404)."
  ;;
 activate)
  [[ -f "$A/prepared" && ! -f "$A/active" ]] || fail 'Alias must be prepared and not active.'
  check_conf; verify_cert
  trap 'rc=$?; trap - EXIT; if ((rc)); then set +e; (generate deny && reload_candidate); (restore_env); rm -rf "$A/check"; echo "Alias activation failed; denying alias and restoring app env attempted." >&2; fi; exit "$rc"' EXIT
  openssl rand -hex 32 >"$A/cookie"
  edit_env
  generate active; reload_candidate
  check_denied
  test_entry "$ALIAS"
  test_entry "$IP"
  touch "$A/active"; trap - EXIT
  echo 'Both private entry links verified; use link in private console only.'
  ;;
 link)
  [[ -f "$A/active" ]] || fail 'Alias not active.'
  echo "https://$ALIAS/preview/$(cat "$S/token")"
  ;;
 status)
  [[ ! -f "$A/prepared" ]] || verify_cert
  [[ ! -f "$A/prepared" ]] || check_denied
  systemctl is-active "$UNIT" "$OLDTIMER.timer" "$TIMER.timer" || true
  [[ ! -f "$A/active" ]] || echo 'Alias active; use link in private console only.'
  ;;
 remove)
  [[ -f "$A/nginx.before" ]] || fail 'Alias state absent.'
  check_conf
  restore_conf
  restore_env
  if [[ -f "$A/timer-owned" ]]; then systemctl disable --now "$TIMER.timer"; fi
  rm -f "$A"/{active,prepared,cookie,config.sha,nginx.before}
  echo 'Original IP preview restored. Alias certificate retained but no longer served/renewed.'
  ;;
 *) fail 'Unknown mode.';;
esac
