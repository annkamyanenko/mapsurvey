#!/usr/bin/env bash
# Apply and verify an exact, generic mobile/resume patch on the native pilot.
# Usage: bash deploy-respondent-pilot.sh /root/combined.patch <sha256> <pilot-uuid>
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native
SRC=$BASE/source
ENVFILE=$BASE/private/app.env
PREVIEW=/etc/mapsurvey-preview
PATCH=${1:?patch path}
HASH=${2:?patch sha256}
SURVEY=${3:?pilot survey UUID}
SERVICES=(mapsurvey-native-web mapsurvey-native-celery)
[[ $EUID -eq 0 && "$HASH" =~ ^[0-9a-f]{64}$ && "$SURVEY" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
[[ "$(sha256sum "$PATCH" | cut -d' ' -f1)" == "$HASH" ]]
[[ -r "$ENVFILE" && -r "$PREVIEW/app.env.active.sha" && -r "$PREVIEW/token" ]]
[[ "$(sha256sum "$ENVFILE" | cut -d' ' -f1)" == "$(cat "$PREVIEW/app.env.active.sha")" ]]
[[ "$(cat "$PREVIEW/survey")" == "$SURVEY" ]]
! grep -q '^MAPSURVEY_RESUME_SURVEY_UUID=' "$ENVFILE"
cd "$SRC"
git apply --check "$PATCH"
OLD=(survey/templates/base_survey_template.html survey/templates/partials/survey_section_partial.html survey/templates/survey_section.html survey/templates/survey_thanks.html survey/views.py)
NEW=(survey/assets/js/respondent_mobile_ux.js survey/assets/css/respondent_mobile_ux.css survey/assets/js/respondent_resume.js)
for p in "${OLD[@]}"; do [[ -f "$p" && ! -L "$p" ]]; done
for p in "${NEW[@]}"; do [[ ! -e "$p" ]]; done
BACKUP="$BASE/backups/mobile-resume-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -m 700 "$BACKUP"
cp -a --parents "${OLD[@]}" "$BACKUP"
cp -a "$ENVFILE" "$BACKUP/app.env"
cp -a "$PREVIEW/app.env.active.sha" "$BACKUP/active.sha"
runuser -u postgres -- pg_dump -p 55434 -d mapsurveypilot -Fc -Z6 > "$BACKUP/database.dump"
pg_restore -l "$BACKUP/database.dump" >/dev/null
app_exec(){ (set -a; . "$ENVFILE"; set +a; export HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$@"); }
rollback() {
 rc=$?
 trap - EXIT
 if ((rc)); then
  set +e
  echo 'Pilot patch failed; restoring prior application files and environment.'
  cd "$SRC"
  for p in "${OLD[@]}"; do cp -a "$BACKUP/$p" "$SRC/$p"; done
  for p in "${NEW[@]}"; do rm -f "$SRC/$p"; done
  cp -a "$BACKUP/app.env" "$ENVFILE"
  cp -a "$BACKUP/active.sha" "$PREVIEW/app.env.active.sha"
  app_exec "$BASE/venv/bin/python" manage.py collectstatic --no-input >/dev/null 2>&1
  systemctl restart "${SERVICES[@]}"
  echo 'Database was not restored or modified by rollback.'
 fi
 exit "$rc"
}
trap rollback EXIT
systemctl stop "${SERVICES[@]}"
git apply "$PATCH"
for p in "${OLD[@]}"; do chmod --reference="$BACKUP/$p" "$SRC/$p"; chown --reference="$BACKUP/$p" "$SRC/$p"; done
for p in "${NEW[@]}"; do chmod 644 "$p"; done
printf '\nMAPSURVEY_RESUME_SURVEY_UUID=%s\n' "$SURVEY" >> "$ENVFILE"
sha256sum "$ENVFILE" | cut -d' ' -f1 > "$PREVIEW/app.env.active.sha"
app_exec "$BASE/venv/bin/python" manage.py check
app_exec "$BASE/venv/bin/python" manage.py collectstatic --no-input
systemctl start "${SERVICES[@]}"
for n in {1..30}; do
 if curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null; then break; fi
 sleep 1
done
for svc in "${SERVICES[@]}"; do systemctl is-active --quiet "$svc"; done
ip=$(cat "$PREVIEW/ip")
tmp=$(mktemp -d)
# The secret never enters the log or argument list; this only opens a blank test session.
printf 'url = "https://%s/preview/%s"\n' "$ip" "$(cat "$PREVIEW/token")" > "$tmp/entry.conf"
C=(curl --silent --show-error --noproxy '*' --max-time 30 --connect-to "$ip:443:127.0.0.1:443")
result=$("${C[@]}" --config "$tmp/entry.conf" -c "$tmp/cookies" -b "$tmp/cookies" --location --max-redirs 8 --proto-redir =https -o "$tmp/page" -w '%{http_code}')
[[ "$result" == 200 ]]
grep -Eq 'data-draft-scope="[a-zA-Z0-9_-]+"' "$tmp/page"
grep -q 'respondent_mobile_ux' "$tmp/page"
grep -q 'respondent_resume' "$tmp/page"
for path in / /admin/ "/surveys/$SURVEY/"; do
 [[ "$("${C[@]}" -o /dev/null -w '%{http_code}' "https://$ip$path")" == 404 ]]
done
rm -rf "$tmp"
trap - EXIT
echo "PASS patch, Django, static assets, private pilot page and closed unauthenticated gateway"
echo "Private backup created: $BACKUP"
