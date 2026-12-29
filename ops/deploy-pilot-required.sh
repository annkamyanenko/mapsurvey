#!/usr/bin/env bash
# Install the required-answer respondent patch and publish a new pilot version.
# Usage: deploy-pilot-required.sh PATCH PATCH_SHA VERSION_SCRIPT SCRIPT_SHA EXPECT_VERSION
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native
SRC=$BASE/source
ENVFILE=$BASE/private/app.env
PREVIEW=/etc/mapsurvey-preview
PATCH=${1:?patch path}
PHASH=${2:?patch sha256}
VERSION_SCRIPT=${3:?version script}
VHASH=${4:?version script sha256}
VERSION=${5:?expected current version}
SERVICES=(mapsurvey-native-web mapsurvey-native-celery)
[[ $EUID -eq 0 && "$PHASH" =~ ^[0-9a-f]{64}$ && "$VHASH" =~ ^[0-9a-f]{64}$ && "$VERSION" =~ ^[0-9]+$ ]]
[[ "$(sha256sum "$PATCH" | cut -d' ' -f1)" == "$PHASH" ]]
[[ "$(sha256sum "$VERSION_SCRIPT" | cut -d' ' -f1)" == "$VHASH" ]]
[[ -r "$ENVFILE" && -r "$PREVIEW/app.env.active.sha" && -r "$PREVIEW/survey" ]]
[[ "$(sha256sum "$ENVFILE" | cut -d' ' -f1)" == "$(cat "$PREVIEW/app.env.active.sha")" ]]
SURVEY=$(cat "$PREVIEW/survey")
grep -qx "MAPSURVEY_RESUME_SURVEY_UUID=$SURVEY" "$ENVFILE"
cd "$SRC"
git apply --check "$PATCH"
OLD=(survey/assets/css/respondent_pilot_design.css survey/assets/js/respondent_mobile_ux.js survey/templates/base_survey_template.html survey/templates/partials/survey_section_partial.html survey/views.py)
NEW=(survey/pilot_required.py)
for p in "${OLD[@]}"; do [[ -f "$p" && ! -L "$p" ]]; done
for p in "${NEW[@]}"; do [[ ! -e "$p" ]]; done
BACKUP="$BASE/backups/pilot-required-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -m 700 "$BACKUP"
cp -a --parents "${OLD[@]}" "$BACKUP"
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$@"); }
# Install the audited generic tool in a location readable by the app process, not /root.
TOOL="$SRC/.publish_required_pilot_version.py"
[[ ! -e "$TOOL" ]]
install -m 0644 "$VERSION_SCRIPT" "$TOOL"
PUBLISHED=0
rollback() {
 rc=$?
 trap - EXIT
 rm -f "$TOOL"
 if ((rc)); then
  set +e
  if (( ! PUBLISHED )); then
   echo 'Failed prior to version publication; restoring previous code only.'
   cd "$SRC"
   for p in "${OLD[@]}"; do cp -a "$BACKUP/$p" "$SRC/$p"; done
   for p in "${NEW[@]}"; do rm -f "$SRC/$p"; done
   app_exec "$BASE/venv/bin/python" manage.py collectstatic --no-input >/dev/null 2>&1
  else
   echo 'Publication attempted; keeping compatible code and the private database backup until version status is inspected. Do not restore the whole database automatically.'
  fi
  systemctl restart "${SERVICES[@]}"
 fi
 exit "$rc"
}
trap rollback EXIT
systemctl stop "${SERVICES[@]}"
runuser -u postgres -- pg_dump -p 55434 -d mapsurveypilot -Fc -Z6 > "$BACKUP/database.dump"
test -s "$BACKUP/database.dump"
pg_restore -l "$BACKUP/database.dump" >/dev/null
git apply "$PATCH"
for p in "${OLD[@]}"; do chmod --reference="$BACKUP/$p" "$SRC/$p"; chown --reference="$BACKUP/$p" "$SRC/$p"; done
for p in "${NEW[@]}"; do chmod 644 "$p"; done
app_exec "$BASE/venv/bin/python" manage.py check
app_exec "$BASE/venv/bin/python" manage.py collectstatic --no-input
app_exec "$BASE/venv/bin/python" "$TOOL" --expect-version "$VERSION"
PUBLISHED=1 # Once publication is attempted, keep compatible code until its atomic outcome is inspected.
app_exec "$BASE/venv/bin/python" "$TOOL" --expect-version "$VERSION" --apply
systemctl start "${SERVICES[@]}"
for n in {1..30}; do
 if curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null; then break; fi
 sleep 1
done
for svc in "${SERVICES[@]}"; do systemctl is-active --quiet "$svc"; done
curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null
ip=$(cat "$PREVIEW/ip")
tmp=$(mktemp -d)
printf 'url = "https://%s/preview/%s"\n' "$ip" "$(cat "$PREVIEW/token")" > "$tmp/entry.conf"
C=(curl --silent --show-error --noproxy '*' --max-time 30 --connect-to "$ip:443:127.0.0.1:443")
result=$("${C[@]}" --config "$tmp/entry.conf" -c "$tmp/cookies" -b "$tmp/cookies" --location --max-redirs 8 --proto-redir =https -o "$tmp/page" -w '%{http_code}')
[[ "$result" == 200 ]]
grep -q 'respondent_mobile_ux' "$tmp/page"
grep -q 'data-pilot-ui="1"' "$tmp/page"
for path in / /admin/ "/surveys/$SURVEY/"; do
 [[ "$("${C[@]}" -o /dev/null -w '%{http_code}' "https://$ip$path")" == 404 ]]
done
rm -rf "$tmp"
rm -f "$TOOL"
trap - EXIT
echo 'PASS new mandatory version published; services and private pilot gateway verified'
echo "Private backup created: $BACKUP"
