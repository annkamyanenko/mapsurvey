#!/usr/bin/env bash
# Existing production gateway: replace ONLY static /survey/ cover.
# No backend restart, database changes, migrations, public route or cookie changes.
set -Eeuo pipefail
umask 077
S=/etc/mapsurvey-preview
A=$S/production-gateway
CONF=$S/nginx.conf
UNIT=mapsurvey-preview-nginx
WEB=/var/www/mapsurvey-public-cover
COMMIT=${1:-}
SOURCE_SHA=6532dfef00199eda1f0062f246b1e9be8cfdf7a8143d14c54643adbf5caa5dd4
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root required.'
[[ "$COMMIT" =~ ^[a-f0-9]{40}$ ]] || fail 'Pass immutable deployment commit.'
[[ -r "$S/ip" && -r "$S/survey" && -r "$A/uuid" && -r "$A/active.sha" && -r "$A/nginx.before" && -r "$CONF" ]] || fail 'Active production not found.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
IP=$(cat "$S/ip"); UUID=$(cat "$A/uuid"); PREVIEW=$(cat "$S/survey")
[[ "$UUID" =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ && "$UUID" != "$PREVIEW" ]] || fail 'Expected separate canonical production UUID.'
[[ "$(sha "$CONF")" == "$(cat "$A/active.sha")" ]] || fail 'Gateway hash mismatch; refusing config change.'
[[ ! -L "$WEB" && ! -L "$CONF" && ! -L "$A/active.sha" ]] || fail 'Unexpected symlink.'
# Keep content-addressed file available before switching config, so rollback never
# overwrites a file used by a previous Nginx worker or existing deployment.
B=$(mktemp -d "$A/presentation-backup.XXXXXXXX")
cp -a "$CONF" "$B/nginx.before"
cp -a "$A/active.sha" "$B/active.before.sha"
curl -fsSLo "$B/landing.source.html" --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 60 "https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops/landing-index.html"
[[ "$(sha "$B/landing.source.html")" == "$SOURCE_SHA" ]] || fail 'HTML checksum mismatch.'
# Generate static file and exact candidate configuration; check original block and
# immutable source prior to changing the active Nginx config.
generate(){
 /usr/bin/python3 - "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
from pathlib import Path
import re,sys,hashlib
old_path,source_path,html_path,candidate_path,uuid,web=sys.argv[1:]
old=Path(old_path).read_bytes()
source=Path(source_path).read_bytes()
assert source.count(b'href="https://170.168.16.181/survey/"')==1
assert b'<title>\xd0\x97\xd0\xbd\xd0\xb0\xd1\x87\xd0\xb8\xd0\xbc\xd1\x8b\xd0\xb5 \xd0\xbc\xd0\xb5\xd1\x81\xd1\x82\xd0\xb0' in source
assert b'<script' not in source.lower() and b'<form' not in source.lower()
assert b'<meta name="referrer" content="no-referrer">' in source
html=source.replace(b'href="https://170.168.16.181/survey/"',f'href="/surveys/{uuid}/"'.encode())
html=html.replace(b'<meta name="referrer" content="no-referrer">',b'<meta name="referrer" content="no-referrer">\n  <meta name="robots" content="noindex,nofollow,noarchive">')
assert b'https://' not in html and b'http://' not in html
p=Path(html_path);p.write_bytes(html)
digest=hashlib.sha256(html).hexdigest()
dest=f'{web}/landing-{digest}.html'
prefix=b'''  # mapsurvey-production-gateway begin
  location = /survey/ {
   if ($request_method !~ "^(GET|HEAD)$") { return 404; }
   default_type text/html;
   charset utf-8;
   add_header Cache-Control "no-store" always;
   add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
   add_header Referrer-Policy "no-referrer" always;
   add_header X-Content-Type-Options nosniff always;
   add_header Content-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'" always;
'''
suffix=b'''  }
  location = /survey { if ($request_method !~ "^(GET|HEAD)$") { return 404; } return 308 /survey/; }
'''
assert old.count(prefix)==1, 'Expected one audited public cover block.'
start=old.index(prefix)+len(prefix)
end=old.index(suffix,start)
line=old[start:end]
replacement=f'   alias {web}/;\n   try_files /landing-{digest}.html =404;\n'.encode()
if line==replacement:
    candidate=old
else:
    # Old static HTML inline payload must be EXACTLY one directive and contain
    # expected original title and same canonical production UUID.
    assert re.fullmatch(rb'   return 200 "[^"\r\n]+";\n',line), 'Unexpected cover directive; no overwrite.'
    assert "<title>Места, которые важны</title>".encode() in line
    assert f"href='/surveys/{uuid}/'".encode() in line
    candidate=old[:start]+replacement+old[end:]
    assert candidate[:start]==old[:start] and candidate[start+len(replacement):]==old[end:]
assert candidate.count(replacement)==1
Path(candidate_path).write_bytes(candidate)
print(dest)
PY
}
FILE=$(generate "$B/nginx.before" "$B/landing.source.html" "$B/landing.html" "$B/nginx.candidate" "$UUID" "$WEB")
[[ "$FILE" == "$WEB"/landing-*.html && ! -L "$FILE" ]] || fail 'Unexpected static file path.'
install -d -o root -g root -m 755 "$WEB"
if [[ -f "$FILE" ]]; then
 [[ "$(sha "$FILE")" == "$(sha "$B/landing.html")" ]] || fail 'Existing static file hash mismatch.'
 cp -a "$FILE" "$B/landing.previous.html"
fi
install -o root -g root -m 644 "$B/landing.html" "$FILE"
chmod 600 "$B/nginx.candidate"
/usr/sbin/nginx -t -c "$B/nginx.candidate"
changed=0
rollback(){
 local rc=$?
 trap - EXIT
 if ((rc && changed)); then
  set +e
  echo 'Presentation deployment failed; restoring exact previous configuration and active checksum.' >&2
  cp -a "$B/nginx.before" "$A/nginx.presentation.rollback"
  mv -f "$A/nginx.presentation.rollback" "$CONF"
  cp -a "$B/active.before.sha" "$A/active.presentation.rollback"
  mv -f "$A/active.presentation.rollback" "$A/active.sha"
  /usr/sbin/nginx -t -c "$CONF" && systemctl reload "$UNIT" || echo 'Reload rollback failed; inspect before further changes.' >&2
 fi
 exit "$rc"
}
trap rollback EXIT
if ! cmp -s "$B/nginx.candidate" "$CONF"; then
 changed=1
 cp -a "$B/nginx.candidate" "$A/nginx.presentation.new"
 mv -f "$A/nginx.presentation.new" "$CONF"
 systemctl reload "$UNIT"
 sleep 1
fi
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
code(){ "${LOCAL[@]}" -o /dev/null -w '%{http_code}' "https://$IP$1"; }
read_cover=$("${LOCAL[@]}" -D "$B/cover.headers" -o "$B/cover.observed.html" -w '%{http_code}' "https://$IP/survey/")
[[ "$read_cover" == 200 ]] || fail 'Welcome page unavailable.'
cmp -s "$B/cover.observed.html" "$B/landing.html" || fail 'Welcome body mismatch.'
grep -qi '^content-type: text/html; charset=utf-8' "$B/cover.headers" || fail 'Missing UTF-8 content type.'
grep -qi '^cache-control: no-store' "$B/cover.headers" || fail 'Missing no-store header.'
grep -qi '^x-robots-tag: noindex, nofollow, noarchive' "$B/cover.headers" || fail 'Missing robots header.'
grep -qi '^referrer-policy: no-referrer' "$B/cover.headers" || fail 'Missing referrer policy.'
grep -qi '^x-content-type-options: nosniff' "$B/cover.headers" || fail 'Missing nosniff header.'
grep -Fqi "content-security-policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'" "$B/cover.headers" || fail 'CSP mismatch.'
if grep -qi '^set-cookie:' "$B/cover.headers";then fail 'Static cover must not create cookies.';fi
[[ "$(code /survey)" == 308 ]] || fail 'Existing slash redirect failed.'
[[ "$("${LOCAL[@]}" -I -o /dev/null -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Cover HEAD failed.'
[[ "$("${LOCAL[@]}" -X POST -o /dev/null -w '%{http_code}' "https://$IP/survey/")" == 404 ]] || fail 'Cover POST must be denied.'
# Existing canonical route: do not follow the redirect or submit any answers.
canonical=$(code "/surveys/$UUID/")
[[ "$canonical" == 302 || "$canonical" == 303 ]] || fail 'Existing production entry did not redirect.'
for path in / /admin/ /accounts/login/ /editor/ "/surveys/$PREVIEW/" "/surveys/$UUID/download" "/surveys/$UUID/report/" "/surveys/$UUID/upload/" "/surveys/$UUID/unknown-section/" /results/;do
 [[ "$(code "$path")" == 404 ]] || fail 'A blocked path was unexpectedly accessible.'
done
[[ "$("${LOCAL[@]}" -X POST -o /dev/null -w '%{http_code}' "https://$IP/surveys/track/event/")" == 204 ]] || fail 'Analytics no-op changed.'
sha "$CONF" > "$A/active.presentation.new.sha"
mv -f "$A/active.presentation.new.sha" "$A/active.sha"
trap - EXIT
echo 'Verified static cover, security headers, no cookie, canonical redirect, private routes denied. Backend untouched.'
echo "Presentation available: https://$IP/survey/"
