#!/usr/bin/env bash
# Authorized native VPS backend deployment only. Download this wrapper by
# immutable commit and verify its SHA before execution. Gateway is separate.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native
SRC=$BASE/source
ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview
STATE=$S/production-state
SERVICES=(mapsurvey-native-web mapsurvey-native-celery)
COMMIT=${1:-}; VERSION=${2:-2}; NAME=${3:-nir-production}
PATCH_SHA=edd6596684ba820396a73b9db6ac2b933799eea27b6e0f3f542dc64223096cdc
SCRIPT_SHA=bb7a77b4636dc1bcf0dfff8b79f7a72382e7e9839abbde73f6163e2468d7ae35
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 ]] || fail 'Authorized VPS root required.'
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ && "$VERSION" =~ ^[0-9]+$ && "$NAME" =~ ^[a-z0-9-]{1,45}$ ]] || fail 'Usage: nir-production-deploy.sh IMMUTABLE_COMMIT [PREVIEW_VERSION] [PRODUCTION_NAME]'
[[ -f "$ENVFILE" && -r "$S/app.env.active.sha" && -d "$SRC/.git" && -x "$BASE/venv/bin/python" ]] || fail 'Audited native/preview deployment missing.'
[[ "$(sha "$ENVFILE")" == "$(cat "$S/app.env.active.sha")" ]] || fail 'App environment checksum differs; review before changing.'
install -d -m 700 "$STATE"
exec 9>"$S/lock"; flock -n 9 || fail 'Another gateway/preview operation is busy.'
[[ ! -e "$STATE/production-uuid" ]] || fail 'Production was already prepared; do not make a duplicate. Inspect private production-state.'
T=$(mktemp -d /tmp/mapsurvey-production.XXXXXX); chmod 755 "$T"
STOPPED=0
cleanup(){ local code=$?; if [[ $STOPPED == 1 ]]; then systemctl start "${SERVICES[@]}" || true; fi; rm -rf "$T"; if (( code != 0 )); then echo 'Deployment stopped safely. Original preview data remain; inspect private production-state/backup before retry.' >&2; fi; }
trap cleanup EXIT
raw="https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops"
for f in production-pilot-scope.patch production_survey.py; do
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 60 "$raw/$f" -o "$T/$f"
done
[[ "$(sha "$T/production-pilot-scope.patch")" == "$PATCH_SHA" ]] || fail 'Patch SHA mismatch.'
[[ "$(sha "$T/production_survey.py")" == "$SCRIPT_SHA" ]] || fail 'Python SHA mismatch.'
chmod 644 "$T/production_survey.py"
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
# Protect actual responses and private app settings before maintenance.
backup="$BASE/backups/pre-production-$(date -u +%Y%m%dT%H%M%SZ).dump"
install -d -m 700 "$BASE/backups"
systemctl stop "${SERVICES[@]}"; STOPPED=1
runuser -u postgres -- pg_dump -p 55434 -d mapsurveypilot -Fc -Z6 > "$backup"
[[ -s "$backup" ]] && pg_restore -l "$backup" >/dev/null || fail 'Backup did not verify.'
chmod 600 "$backup"; printf '%s\n' "$backup" > "$STATE/backup-path"
cp -a "$ENVFILE" "$STATE/app.env.before"
cp -a "$S/app.env.active.sha" "$STATE/app.env.sha.before"
cd "$SRC"
if git apply --check "$T/production-pilot-scope.patch"; then git apply "$T/production-pilot-scope.patch"; elif git apply --reverse --check "$T/production-pilot-scope.patch"; then echo 'Backend patch already present.'; else fail 'Backend patch does not match deployed source; no reset performed.'; fi
# git apply can replace source files using root's restrictive umask above.
# These six public Python source files contain no deployment secrets. Restore
# readability for the existing unprivileged Django/Celery service user only
# here; never broaden modes on app.env, DB dumps, media or private state.
PUBLIC_SOURCE_FILES=(mapsurvey/settings.py survey/access_control.py survey/middleware.py survey/pilot_scope.py survey/required_state.py survey/views.py)
chmod a+r -- "${PUBLIC_SOURCE_FILES[@]}"
for f in "${PUBLIC_SOURCE_FILES[@]}"; do
  runuser -u mapsurvey-pilot -- test -r "$SRC/$f" || fail "App user cannot read public source: $f"
done
app_exec manage.py check
app_exec "$T/production_survey.py" --expect-version "$VERSION" --name "$NAME"
# Prepare independent unpublished draft, log only count/UUID; no public answer.
out=$(app_exec "$T/production_survey.py" --expect-version "$VERSION" --name "$NAME" --prepare)
printf '%s\n' "$out"
UUID=$(printf '%s\n' "$out" | sed -nE 's/^PREPARED independent production DRAFT UUID: ([0-9a-f-]{36}) .*/\1/p')
[[ "$UUID" =~ ^[0-9a-f-]{36}$ ]] || fail 'New UUID not recognized; do not rerun clone.'
printf '%s\n' "$UUID" > "$STATE/production-uuid"
/usr/bin/python3 - "$ENVFILE" "$UUID" <<'PY'
import os,re,sys,tempfile,uuid
from pathlib import Path
p=Path(sys.argv[1]); u=str(uuid.UUID(sys.argv[2])); s=p.read_text(); st=p.stat()
assert not re.search(r'^\s*(?:export\s+)?MAPSURVEY_PRODUCTION_SURVEY_UUID\s*=',s,re.M), 'Production scope already configured'
fd,tmp=tempfile.mkstemp(dir=p.parent,prefix='production-env.')
try:
 with os.fdopen(fd,'w') as f:f.write(s.rstrip('\n')+'\nMAPSURVEY_PRODUCTION_SURVEY_UUID='+u+'\n');f.flush();os.fsync(f.fileno())
 os.chmod(tmp,st.st_mode&0o777);os.chown(tmp,st.st_uid,st.st_gid);os.replace(tmp,p)
finally:
 if os.path.exists(tmp):os.unlink(tmp)
PY
sha "$ENVFILE" > "$S/app.env.active.sha"
install -d -m 755 "$BASE/state/maintenance"
install -m 644 "$T/production_survey.py" "$BASE/state/maintenance/production_survey.py"
app_exec manage.py check
app_exec "$BASE/state/maintenance/production_survey.py" --expect-version "$VERSION" --name "$NAME" --publish
systemctl start "${SERVICES[@]}"; STOPPED=0
# Server private loopback route proof only; do not follow to create test session.
IP=$(cat "$S/ip")
for i in {1..30}; do curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1 && break; sleep 1; done
code=$(curl --noproxy '*' --silent --show-error --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -D "$T/headers" -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production backend entry did not redirect.'
grep -qi '^X-Robots-Tag: noindex' "$T/headers" || fail 'Missing noindex on production entry.'
code=$(curl --noproxy '*' --silent --show-error --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/download")
[[ "$code" == 404 ]] || fail 'Download path not denied by backend guard.'
echo 'Backend production entry verified (no response session created by following). Activate separate audited gateway next.'
printf 'PRODUCTION_UUID=%s\n' "$UUID"
