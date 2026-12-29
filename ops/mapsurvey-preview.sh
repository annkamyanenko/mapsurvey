#!/usr/bin/env bash
# Mapsurvey owner-only HTTPS preview; no questionnaire content, live response data, or secrets.
# Debian 12 native pilot layout, installed source and application services are preserved.
set -Eeuo pipefail
umask 077
export DEBIAN_FRONTEND=noninteractive
BASE=/opt/mapsurvey-native
SRC=$BASE/source
ENVFILE=$BASE/private/app.env
STATE=/etc/mapsurvey-preview
WEBROOT=/var/www/mapsurvey-preview-acme
CONF=$STATE/nginx.conf
CERTBIN=$STATE/certbot/bin/certbot
ACME=$STATE/acme
UNIT=mapsurvey-preview-nginx
TIMER=mapsurvey-preview-renew
SERVICES=(mapsurvey-native-web mapsurvey-native-celery)
MODE=${1:-help}; shift || true
IP=''; SURVEY=''
while (($#)); do
 case "$1" in
  --ip) (($# >= 2)) || exit 2; IP=$2; shift 2;;
  --survey) (($# >= 2)) || exit 2; SURVEY=$2; shift 2;;
  *) echo "Unknown argument: $1" >&2; exit 2;;
 esac
done
fail(){ echo "ERROR: $*" >&2; exit 1; }
step(){ echo "[PREVIEW] $*"; }
if [[ "$MODE" == help || "$MODE" == --help ]]; then
 echo "prepare --ip PUBLIC_IPV4 | activate --survey UUID | rotate | deactivate | status | link"
 exit 0
fi
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root only.'
. /etc/os-release
[[ "$ID" == debian && "$VERSION_ID" == 12 ]] || fail 'Debian 12 only.'
[[ -f "$ENVFILE" && -f "$SRC/mapsurvey/settings.py" && -x "$BASE/venv/bin/python" ]] || fail 'Native Mapsurvey installation missing.'
[[ -x "$BASE/python/bin/python3.12" ]] || fail 'Native Python 3.12 runtime missing.'
install -d -m 700 "$STATE"
exec 9>"$STATE/lock"; flock -n 9 || fail 'Preview setup already running.'
if [[ "$MODE" == prepare ]]; then
 /usr/bin/python3 - "$IP" <<'PY'
import ipaddress,sys
ip=ipaddress.IPv4Address(sys.argv[1])
assert ip.is_global and not ip.is_multicast and str(ip)==sys.argv[1], 'One public IPv4 required'
PY
 if [[ -f "$STATE/ip" ]]; then [[ "$(cat "$STATE/ip")" == "$IP" ]] || fail 'Different initialized IP; no automatic change.'
 else printf '%s\n' "$IP" >"$STATE/ip"; fi
else
 [[ -r "$STATE/ip" ]] || fail 'Run prepare first.'
 IP=$(cat "$STATE/ip")
fi
CERTDIR=$ACME/live/mapsurvey-preview
LOCAL_URL=https://$IP
CURL=(curl --silent --show-error --noproxy '*' --connect-timeout 5 --max-time 25 --connect-to "$IP:443:127.0.0.1:443")
certbot(){ "$CERTBIN" --config-dir "$ACME" --work-dir "$STATE/acme-work" --logs-dir "$STATE/acme-logs" "$@"; }
http_config(){
 cat <<EOF
user www-data;
worker_processes 1;
worker_shutdown_timeout 5s;
pid /run/mapsurvey-preview-nginx.pid;
error_log /dev/null crit;
events { worker_connections 256; }
http {
 include /etc/nginx/mime.types;
 default_type application/octet-stream;
 access_log off;
 server_tokens off;
 client_max_body_size 8m;
 server {
  listen 80 default_server;
  server_name $IP;
  if (\$host != "$IP") { return 404; }
  location ^~ /.well-known/acme-challenge/ {
   root $WEBROOT;
   default_type text/plain;
   try_files \$uri =404;
  }
  location / { return 404; }
 }
EOF
}
tls_start(){
 cat <<EOF
 server {
  listen 443 ssl default_server;
  server_name $IP;
  if (\$host != "$IP") { return 404; }
  ssl_certificate $CERTDIR/fullchain.pem;
  ssl_certificate_key $CERTDIR/privkey.pem;
  ssl_protocols TLSv1.2 TLSv1.3;
  ssl_session_cache shared:mapsurveypreview:1m;
  ssl_session_tickets off;
  add_header Cache-Control "no-store" always;
  add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
  add_header Referrer-Policy "strict-origin-when-cross-origin" always;
  add_header X-Content-Type-Options nosniff always;
EOF
}
write_conf(){
 # Generate in a private file, syntax-test the changed configuration before reload.
 local candidate="$STATE/nginx.candidate" old="$STATE/nginx.old"
 http_config > "$candidate"
 if [[ "$1" != http ]]; then
  tls_start >> "$candidate"
  if [[ "$1" == deny ]]; then
   printf '%s\n' '  location / { return 404; }' >> "$candidate"
  else
   local token cookie survey
   token=$(cat "$STATE/token.next"); cookie=$(cat "$STATE/cookie.next"); survey=$(cat "$STATE/survey.next")
   [[ "$token" =~ ^[0-9a-f]{64}$ && "$cookie" =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid token state.'
   cat >>"$candidate" <<EOF
  location = /preview/$token {
   if (\$request_method != GET) { return 404; }
   add_header Set-Cookie "__Host-ms_preview=$cookie; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=86400" always;
   add_header Cache-Control "no-store" always;
   add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
   add_header Referrer-Policy "no-referrer" always;
   add_header X-Content-Type-Options nosniff always;
   return 303 https://$IP/surveys/$survey/;
  }
  location ^~ /preview/ { return 404; }
  location / {
   # Every app endpoint (including assets and administration) is cookie-gated.
   if (\$http_cookie !~ "(^|;[ ]*)__Host-ms_preview=$cookie(;|\$)") { return 404; }
   proxy_pass http://127.0.0.1:8000;
   proxy_set_header Host $IP;
   proxy_set_header X-Forwarded-Proto https;
   proxy_set_header X-Forwarded-Host $IP;
   proxy_set_header X-Forwarded-Port 443;
   proxy_set_header X-Forwarded-For "";
   proxy_set_header X-Real-IP "";
   proxy_set_header Forwarded "";
   proxy_set_header Connection "";
   proxy_hide_header Referrer-Policy;
   proxy_hide_header Cache-Control;
   proxy_hide_header X-Robots-Tag;
   proxy_hide_header X-Content-Type-Options;
   proxy_http_version 1.1;
   proxy_read_timeout 60s;
  }
EOF
  fi
  printf '%s\n' ' }' >>"$candidate"
 fi
 printf '%s\n' '}' >>"$candidate"
 chmod 600 "$candidate"
 /usr/sbin/nginx -t -c "$candidate" || fail "Nginx candidate failed validation; previous config untouched."
 if [[ -f "$CONF" ]]; then cp -a "$CONF" "$old"; fi
 mv -f "$candidate" "$CONF"
 if systemctl is-active --quiet "$UNIT"; then
  if ! systemctl reload "$UNIT"; then
   [[ ! -f "$old" ]] || mv -f "$old" "$CONF"
   systemctl reload "$UNIT" || true
   fail 'Nginx reload failed; previous config restored.'
  fi
 else systemctl enable --now "$UNIT"; fi
 # Do not keep retired bearer tokens in nginx backup files.
 rm -f "$old"
 sleep 1 # allow nginx worker handoff
}
install_nginx(){
 if [[ ! -f "$STATE/nginx-owned" ]]; then
  [[ ! -x /usr/sbin/nginx && ! -e /etc/nginx ]] || fail 'Existing nginx detected; no changes made to it.'
  for port in 80 443; do [[ -z "$(ss -H -ltn "sport = :$port")" ]] || fail "Port $port already occupied."; done
  [[ ! -e /etc/systemd/system/nginx.service && ! -L /etc/systemd/system/nginx.service ]] || fail 'Existing nginx unit override.'
  # Prevent Debian's stock welcome site from ever starting on a fresh machine.
  systemctl mask nginx.service
  touch "$STATE/nginx-owned"
 fi
 [[ "$(readlink /etc/systemd/system/nginx.service)" == /dev/null ]] || fail 'Stock nginx service is no longer masked.'
 if [[ ! -x /usr/sbin/nginx ]]; then
  (
   apt_tmp=$(mktemp -d /var/tmp/mapsurvey-preview-apt.XXXXXX); chmod 755 "$apt_tmp"
   trap 'rm -rf "$apt_tmp"' EXIT
   mkdir -p "$apt_tmp/parts" "$apt_tmp/lists/partial" "$apt_tmp/cache/archives/partial"; chmod -R a+rX "$apt_tmp"
   cat >"$apt_tmp/debian.list" <<'APT'
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://security.debian.org/debian-security bookworm-security main
APT
   chmod 644 "$apt_tmp/debian.list"
   options=(-o "Dir::Etc::sourcelist=$apt_tmp/debian.list" -o "Dir::Etc::sourceparts=$apt_tmp/parts" -o "Dir::State::lists=$apt_tmp/lists" -o "Dir::Cache=$apt_tmp/cache" -o Acquire::Retries=2 -o Acquire::https::Timeout=30 -o Acquire::http::Timeout=30 -o DPkg::Lock::Timeout=120 -o APT::Update::Error-Mode=any)
   if ! apt-get "${options[@]}" update -q; then
    # Debian signatures, hashes, and expiry checking are unchanged.
    sed -i 's|https://deb.debian.org/|http://deb.debian.org/|g;s|https://security.debian.org/|http://security.debian.org/|g' "$apt_tmp/debian.list"
    apt-get "${options[@]}" update -q
   fi
   apt-get "${options[@]}" install -y --no-install-recommends nginx
  )
 fi
 install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
 [[ ! -e /etc/systemd/system/$UNIT.service || -f "$STATE/unit-owned" ]] || fail 'Unrelated custom nginx unit already exists.'
 touch "$STATE/unit-owned"
 cat >/etc/systemd/system/$UNIT.service <<EOF
[Unit]
Description=Mapsurvey private preview nginx
After=network.target
[Service]
Type=forking
PIDFile=/run/mapsurvey-preview-nginx.pid
ExecStartPre=/usr/sbin/nginx -t -c $CONF
ExecStart=/usr/sbin/nginx -c $CONF
ExecReload=/usr/sbin/nginx -c $CONF -s reload
ExecStop=/bin/kill -QUIT \$MAINPID
Restart=on-failure
PrivateTmp=true
[Install]
WantedBy=multi-user.target
EOF
 chmod 644 /etc/systemd/system/$UNIT.service
 systemctl daemon-reload
}
install_certbot(){
 if [[ ! -x "$CERTBIN" ]]; then "$BASE/python/bin/python3.12" -m venv "$STATE/certbot"; fi
 "$STATE/certbot/bin/python" -m pip --isolated install --disable-pip-version-check --no-cache-dir --only-binary=:all: --index-url https://pypi.org/simple 'certbot==5.12.1'
 "$STATE/certbot/bin/python" -m pip check
 "$CERTBIN" --version
}
renewal_timer(){
 for file in "$TIMER.service" "$TIMER.timer"; do
  [[ ! -e /etc/systemd/system/$file || -f "$STATE/timer-owned" ]] || fail 'Unrelated timer unit exists.'
 done
 touch "$STATE/timer-owned"
 cat >/etc/systemd/system/$TIMER.service <<EOF
[Unit]
Description=Renew Mapsurvey public IP certificate
After=network-online.target $UNIT.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$CERTBIN --config-dir $ACME --work-dir $STATE/acme-work --logs-dir $STATE/acme-logs renew --quiet --cert-name mapsurvey-preview --deploy-hook "/bin/systemctl reload $UNIT.service"
EOF
 cat >/etc/systemd/system/$TIMER.timer <<EOF
[Unit]
Description=Twice daily Mapsurvey IP certificate renewal check
[Timer]
OnCalendar=*-*-* 00,12:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
 chmod 644 /etc/systemd/system/$TIMER.{service,timer}
 systemctl daemon-reload
 systemctl enable --now "$TIMER.timer"
}
verify_cert(){
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkip "$IP"
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -checkend 3600
 openssl x509 -in "$CERTDIR/fullchain.pem" -noout -dates
}
deny_test(){
 local path
 for path in / /admin/ /accounts/login/ "/surveys/${SURVEY:-00000000-0000-0000-0000-000000000000}/"; do
  [[ "$("${CURL[@]}" -o /dev/null -w '%{http_code}' "$LOCAL_URL$path")" == 404 ]] || fail 'Unauthenticated HTTPS request did not return 404.'
 done
 [[ "$(curl --noproxy '*' --silent --show-error --max-time 10 -H "Host: $IP" -o /dev/null -w '%{http_code}' http://127.0.0.1/)" == 404 ]] || fail 'Plain HTTP is not denied.'
 [[ "$("${CURL[@]}" -H 'Cookie: __Host-ms_preview=incorrect' -o /dev/null -w '%{http_code}' "$LOCAL_URL/admin/")" == 404 ]] || fail 'Invalid cookie was not denied.'
 echo 'Verified unauthenticated HTTPS routes, invalid cookie and plain HTTP return 404.'
}
restore_env(){
 if [[ -f "$STATE/app.env.before" ]]; then
  if [[ -f "$STATE/app.env.active.sha" && "$(sha256sum "$ENVFILE" | cut -d' ' -f1)" != "$(cat "$STATE/app.env.active.sha")" ]]; then
   echo 'App environment was modified by another process. Preview is denied; original backup retained for manual review.' >&2
   return 1
  fi
  cp -a "$STATE/app.env.before" "$ENVFILE.restore"
  mv -f "$ENVFILE.restore" "$ENVFILE"
  systemctl restart "${SERVICES[@]}"
  rm -f "$STATE/app.env.before" "$STATE/app.env.active.sha"
 fi
}
wait_app(){
 local n
 for n in {1..30}; do curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1 && return 0; sleep 1; done
 return 1
}
configure_app(){
 if [[ -f "$STATE/app.env.before" ]]; then
  [[ "$(sha256sum "$ENVFILE" | cut -d' ' -f1)" == "$(cat "$STATE/app.env.active.sha")" ]] || fail 'App environment changed since activation; manual review required.'
 else cp -a "$ENVFILE" "$STATE/app.env.before"; fi
 # Keep all configuration values secret and preserve every unrelated assignment.
 # Separate override module contains no deployment secrets; original settings untouched.
 local module="$SRC/mapsurvey/preview_settings.py"
 if [[ -e "$module" ]]; then
  grep -qx '# mapsurvey-preview managed override' "$module" || fail 'Unrelated preview settings file exists.'
 else
  cat >"$module" <<'PY'
# mapsurvey-preview managed override
from .settings import *
SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
SESSION_COOKIE_SECURE = True
CSRF_COOKIE_SECURE = True
SESSION_COOKIE_SAMESITE = "Lax"
CSRF_COOKIE_SAMESITE = "Lax"
USE_X_FORWARDED_HOST = False
SECURE_REDIRECT_EXEMPT = []
SECURE_SSL_REDIRECT = False
SECURE_REFERRER_POLICY = "strict-origin-when-cross-origin"
PY
  chmod 644 "$module"
 fi
 /usr/bin/python3 - "$ENVFILE" "$IP" <<'PY'
import os,re,sys,tempfile
p,ip=sys.argv[1:]
values={"DJANGO_ALLOWED_HOSTS":f"'localhost 127.0.0.1 {ip}'","SITE_URL":f"https://{ip}","DJANGO_SETTINGS_MODULE":"mapsurvey.preview_settings"}
st=os.stat(p)
lines=open(p).read().splitlines()
for name,value in values.items():
    indices=[i for i,line in enumerate(lines) if re.match(r'^\s*'+name+r'=',line)]
    if len(indices)>1: raise RuntimeError(f"Duplicate assignment {name}")
    if indices: lines[indices[0]]=name+'='+value
    else: lines.append(name+'='+value)
fd,fn=tempfile.mkstemp(prefix='preview-env.',dir=os.path.dirname(p))
try:
    with os.fdopen(fd,'w') as f: f.write('\n'.join(lines)+'\n'); f.flush(); os.fsync(f.fileno())
    os.chmod(fn,st.st_mode&0o777); os.chown(fn,st.st_uid,st.st_gid); os.replace(fn,p)
finally:
    if os.path.exists(fn): os.unlink(fn)
PY
 sha256sum "$ENVFILE" | cut -d' ' -f1 >"$STATE/app.env.active.sha"
 systemctl restart "${SERVICES[@]}"
 wait_app
 # Verify the actual Django settings under the native service user.
 (
  set -a; . "$ENVFILE"; set +a
  export HOME=$BASE/state PYTHONDONTWRITEBYTECODE=1
  cd "$SRC"
  runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" manage.py check
  runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" manage.py shell -c 'from django.conf import settings; from urllib.parse import urlparse; from django.test import RequestFactory; host=urlparse(settings.SITE_URL).hostname; assert settings.SITE_URL.startswith("https://") and host in settings.ALLOWED_HOSTS and settings.SITE_URL in settings.CSRF_TRUSTED_ORIGINS and settings.CSRF_COOKIE_SECURE and settings.SESSION_COOKIE_SECURE; assert RequestFactory().get("/",HTTP_HOST=host,HTTP_X_FORWARDED_PROTO="https").is_secure(); print("Django HTTPS, allowed host, secure cookies and CSRF origin OK")'
 )
}
activate(){
 [[ -f "$STATE/prepared" ]] || fail 'HTTPS prepare must finish first.'
 [[ "$SURVEY" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || fail 'Expected lowercase survey UUID.'
 verify_cert
 # Fail closed during every activation and rotation; old cookies cease to work.
 write_conf deny
 # Any subsequent failure immediately denies the preview and restores the original
 # application environment where no concurrent modifications were detected.
 trap 'rc=$?; trap - EXIT; if ((rc)); then set +e; (write_conf deny); if [[ $? != 0 ]]; then systemctl stop "$UNIT"; fi; rm -f "$STATE"/{token,cookie,survey,token.next,cookie.next,survey.next}; rm -rf "$STATE/check"; restore_env; echo "Activation failed; gateway closed or stopped." >&2; fi; exit "$rc"' EXIT
 rm -f "$STATE/token" "$STATE/cookie" "$STATE/survey"
 configure_app
 openssl rand -hex 32 >"$STATE/token.next"
 openssl rand -hex 32 >"$STATE/cookie.next"
 printf '%s\n' "$SURVEY" >"$STATE/survey.next"
 write_conf active
 mv "$STATE/token.next" "$STATE/token"; mv "$STATE/cookie.next" "$STATE/cookie"; mv "$STATE/survey.next" "$STATE/survey"
 # Test without exposing tokens in argv or output. The link opens a new test session;
 # no POST or stored response is created intentionally.
 local temp="$STATE/check"; install -d -m 700 "$temp"
 local entry; entry=$(cat "$STATE/token")
 printf 'url = "%s/preview/%s"\n' "$LOCAL_URL" "$entry" >"$temp/entry.conf"
 local entry_code final_code final_url result
 entry_code=$("${CURL[@]}" --config "$temp/entry.conf" -c "$temp/cookies" -D "$temp/headers" -o /dev/null -w '%{http_code}')
 [[ "$entry_code" == 303 ]] && grep -iq '^Set-Cookie: __Host-ms_preview=.*; Path=/; Secure; HttpOnly; SameSite=Lax' "$temp/headers" || fail 'Private entry cookie test failed.'
 result=$("${CURL[@]}" -b "$temp/cookies" -c "$temp/cookies" --location --max-redirs 8 --proto-redir =https -o "$temp/page" -w '%{http_code} %{url_effective}' "$LOCAL_URL/surveys/$SURVEY/")
 read -r final_code final_url <<<"$result"
 [[ "$final_code" == 200 && "$final_url" == "$LOCAL_URL/surveys/$SURVEY/"* ]] || fail 'Authenticated survey page did not return 200 at target survey URL.' 
 rm -rf "$temp"
 deny_test
 trap - EXIT
 step 'Private entry cookie and survey GET verified; perform actual external mobile POST/export test before real use.'
 echo "Private link (do not publish or share beyond authorized testers): $LOCAL_URL/preview/$(cat "$STATE/token")"
}
case "$MODE" in
 prepare)
  [[ ! -f "$STATE/token" ]] || fail 'Preview already active; deactivate before preparing again.'
  install_nginx
  write_conf http
  install_certbot
  if [[ ! -f "$CERTDIR/fullchain.pem" ]]; then
   certbot certonly --non-interactive --agree-tos --register-unsafely-without-email --server https://acme-v02.api.letsencrypt.org/directory --webroot --webroot-path "$WEBROOT" --cert-name mapsurvey-preview --required-profile shortlived --ip-address "$IP"
  fi
  verify_cert
  write_conf deny
  renewal_timer
  deny_test
  touch "$STATE/prepared"
  step 'HTTPS ready; app remains unreachable from the internet.'
  ;;
 activate) activate;;
 rotate)
  [[ -f "$STATE/survey" ]] || fail 'No active survey to rotate.'
  SURVEY=$(cat "$STATE/survey"); activate;;
 deactivate)
  [[ -f "$STATE/prepared" ]] || fail 'Preview not prepared.'
  write_conf deny
  rm -f "$STATE"/{token,cookie,survey,token.next,cookie.next,survey.next}
  restore_env
  wait_app
  deny_test
  step 'Private preview disabled; original app setup restored.'
  ;;
 link)
  [[ -f "$STATE/token" ]] || fail 'No active preview.'
  echo "$LOCAL_URL/preview/$(cat "$STATE/token")";;
 status)
  systemctl is-active "$UNIT" "$TIMER.timer" "${SERVICES[@]}" || true
  [[ ! -f "$CERTDIR/fullchain.pem" ]] || verify_cert
  [[ ! -f "$STATE/prepared" ]] || deny_test
  if [[ -f "$STATE/token" ]]; then echo 'Private link exists; use link in private console only.'; else echo 'App gateway inactive.'; fi
  ;;
 *) fail 'Unknown mode.';;
esac
