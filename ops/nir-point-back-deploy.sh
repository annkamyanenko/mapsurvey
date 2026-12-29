#!/usr/bin/env bash
# UI-only deployment of explicit Back / move / delete. No DB/env/cookie changes.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
COMMIT=${1:-}; PATCH_SHA=1c9e9b93da327d2dbe9ef9570f2a1c309afcb027ac86baa90f39c207c4dba023
FILES=(survey/assets/js/respondent_mobile_ux.js survey/assets/css/respondent_pilot_design.css survey/templates/base_survey_template.html)
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && "$COMMIT" =~ ^[0-9a-f]{40}$ && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root and immutable full commit required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
T=$(mktemp -d /tmp/mapsurvey-point-back.XXXXXX); chmod 755 "$T"
PATCH=$T/respondent-point-back.patch
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 60 "https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops/respondent-point-back.patch" -o "$PATCH"
[[ "$(sha256sum "$PATCH" | cut -d' ' -f1)" == "$PATCH_SHA" ]] || fail 'Patch SHA mismatch.'
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
cd "$SRC"
APPLIED=0; RESTARTED=0
BACKUP="$BASE/backups/ui-point-back-$(date -u +%Y%m%dT%H%M%SZ)"
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && APPLIED == 1 )); then
  echo 'UI verification failed; restoring only this patch (no database action).' >&2
  if git apply --reverse --check "$PATCH" && git apply --reverse "$PATCH"; then
    chmod a+r -- "${FILES[@]}"; app_exec manage.py collectstatic --no-input; systemctl restart "$WEB"
  else echo "Automatic reverse refused; original three files are in $BACKUP" >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
if git apply --check "$PATCH"; then
  install -d -m 700 "$BACKUP"; cp --parents -a -- "${FILES[@]}" "$BACKUP/"
  git apply "$PATCH"; APPLIED=1
elif git apply --reverse --check "$PATCH"; then echo 'UI patch already present.'
else fail 'Patch does not exactly match deployed UI; no reset performed.'; fi
# Only these public UI sources are shared with the service user; no secrets.
chmod a+r -- "${FILES[@]}"
for f in "${FILES[@]}"; do runuser -u mapsurvey-pilot -- test -r "$SRC/$f" || fail "Unreadable source: $f"; done
app_exec manage.py check
# Do not clear old hashed assets: respondents with an already open page can
# continue using the previous version while the new static manifest is served.
app_exec manage.py collectstatic --no-input
systemctl restart "$WEB"; RESTARTED=1
for i in {1..30}; do curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1 && break; sleep 1; done
systemctl is-active --quiet "$WEB"
IP=$(cat "$S/ip")
UUID=$( (set -a; . "$ENVFILE"; set +a; printf '%s' "$MAPSURVEY_PRODUCTION_SURVEY_UUID") )
[[ "$UUID" =~ ^[0-9a-f-]{36}$ ]] || fail 'Production UUID missing.'
# Verify the existing endpoint without following to create a respondent row.
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production backend entry failed.'
APPLIED=0
printf 'Point navigation UI updated, production entry verified, no respondent data altered.\n'
