#!/usr/bin/env bash
# Existing production gateway: remove exactly one punctuation byte from the
# original public static cover title, preserving every other HTML/config byte.
# No backend restart, database changes, migrations, public route or cookie changes.
set -Eeuo pipefail
umask 077
S=/etc/mapsurvey-preview
A=$S/production-gateway
CONF=$S/nginx.conf
UNIT=mapsurvey-preview-nginx
WEB=/var/www/mapsurvey-public-cover
SOURCE_SHA=6532dfef00199eda1f0062f246b1e9be8cfdf7a8143d14c54643adbf5caa5dd4
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root required.'
[[ $# -eq 0 ]] || fail 'No arguments expected.'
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
# Generate static file and exact candidate configuration; check original block and
# immutable source prior to changing the active Nginx config.
generate(){
 /usr/bin/python3 - "$1" "$2" "$3" "$4" "$IP" "$SOURCE_SHA" <<'PY'
from pathlib import Path
import re,sys,hashlib,ipaddress
old_path,html_path,candidate_path,uuid,ip,source_sha=sys.argv[1:]
web='/var/www/mapsurvey-public-cover'
assert ipaddress.ip_address(ip).version==4
old=Path(old_path).read_bytes()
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
m=re.fullmatch(rb'   alias '+re.escape(web.encode())+rb'/;\n   try_files /landing-([a-f0-9]{64})\.html =404;\n',line)
assert m, 'Unexpected cover alias; no overwrite.'
previous=Path(web)/('landing-'+m.group(1).decode()+'.html')
assert previous.is_file() and not previous.is_symlink(), 'Previous static cover missing.'
html=previous.read_bytes()
assert hashlib.sha256(html).hexdigest()==m.group(1).decode(), 'Previous static cover hash mismatch.'
# Prove current document is exactly the original known cover after its one
# previously audited CTA rewrite and meta-robots insertion.
old_h1='<h1 id="title">Значимые<br>места<span aria-hidden="true">.</span></h1>'.encode()
new_h1=old_h1.replace(b'>.<',b'><')
already=html.count(new_h1)==1 and html.count(old_h1)==0
if already:
    original=html.replace(new_h1,old_h1)
else:
    assert html.count(old_h1)==1 and html.count(new_h1)==0, 'Unexpected title.'
    original=html
canonical=f'href="/surveys/{uuid}/"'.encode()
ref=b'<meta name="referrer" content="no-referrer">'
robots=ref+b'\n  <meta name="robots" content="noindex,nofollow,noarchive">'
assert original.count(canonical)==1 and original.count(robots)==1
source=original.replace(canonical,f'href="https://{ip}/survey/"'.encode()).replace(robots,ref)
assert hashlib.sha256(source).hexdigest()==source_sha, 'Original cover differs; no modification.'
new=original.replace(old_h1,new_h1)
assert len(original)-len(new)==1
idx=original.index(old_h1)+old_h1.index(b'>.<')+1
assert original[:idx]+original[idx+1:]==new and original[idx:idx+1]==b'.'
Path(html_path).write_bytes(new)
digest=hashlib.sha256(new).hexdigest()
dest=f'{web}/landing-{digest}.html'
replacement=f'   alias {web}/;\n   try_files /landing-{digest}.html =404;\n'.encode()
candidate=old[:start]+replacement+old[end:]
assert candidate[:start]==old[:start] and candidate[start+len(replacement):]==old[end:]
Path(candidate_path).write_bytes(candidate)
print(dest)
PY
}
FILE=$(generate "$B/nginx.before" "$B/landing.html" "$B/nginx.candidate" "$UUID")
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
echo 'Verified removal of exactly one title punctuation byte, security headers, no cookie, canonical redirect, private routes denied. Backend untouched.'
echo "Presentation available: https://$IP/survey/"
