#!/usr/bin/env bash
# Production point checkpoint only. Exact source preflight, rollback-only QA before graceful HUP.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
COMMIT=${1:-}
PATCH_SHA=a5a37c22937b631ca77031bc42073c27dccbd68949db1bfc0a8e4ae2face1159
QA_SHA=649c2d634072e7ba0970e64669282f3f5548c412b8b3f54a24bc1b5508060d67
V=survey/views.py
P=survey/templates/partials/survey_section_partial.html
B=survey/templates/base_survey_template.html
J=survey/assets/js/respondent_resume.js
OLD_V=bbb55723e1f9d0b8415fab15387dc33be36366e3410241cdacfaf9b3ee7b5725
OLD_P=6ad9d6832f4a92417f397f3e1b9c295f69f7dfbb764e18db4688a4b94d37df6e
OLD_B=e5c584c2d5b291b5d1a9f99607a2d1185440f3cbccca9792616091d1915ed090
OLD_J=1ce88191a2821ee05b8ddb26275ea117008b1df42a6823dfd28f31bbce8afe6e
NEW_V=ee59b902c89e0f326c2d6b29a950ca2136062560da417556ae88f21bcdad4825
NEW_P=2ab65bf3f6ae4febd50ae9bf0c7d209e56178a8ca9260819b846b6a856f579ed
NEW_B=293eb90da5bbf7a815857c89c9df04486b0949e66389a2f34bd65f713ca5f07b
NEW_J=47c996d769843f011a4745c38e09f1467ad0e712382a0f8da529d35824910370
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 && "$COMMIT" =~ ^[a-f0-9]{40}$ && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root and immutable full commit required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
cd "$SRC"
for f in "$V" "$P" "$B" "$J"; do [[ -f "$f" && ! -L "$f" ]] || fail 'Unexpected source layout.'; done
if [[ "$(sha "$V")" == "$NEW_V" && "$(sha "$P")" == "$NEW_P" && "$(sha "$B")" == "$NEW_B" && "$(sha "$J")" == "$NEW_J" ]];then echo 'Point checkpoint already installed; no changes.';exit 0;fi
[[ "$(sha "$V")" == "$OLD_V" && "$(sha "$P")" == "$OLD_P" && "$(sha "$B")" == "$OLD_B" && "$(sha "$J")" == "$OLD_J" ]] || fail 'Exact deployed views/partial SHA mismatch; no overwrite.'
T=$(mktemp -d /tmp/mapsurvey-point-checkpoint.XXXXXX); chmod 755 "$T"
BACKUP="$BASE/backups/point-checkpoint-$(date -u +%Y%m%dT%H%M%SZ)"
APPLIED=0; RELOADED=0
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
# Native Gunicorn unit uses DrainingThreadWorker, no --preload, loopback :8000.
# HUP creates new workers while the old worker drains existing requests.
graceful_supported(){
 local unit
 unit=$(systemctl show -p ExecStart --value "$WEB")
 [[ "$unit" == *'mapsurvey.gunicorn_workers.DrainingThreadWorker'* && "$unit" == *'127.0.0.1:8000'* && "$unit" != *'--preload'* && ! -e "$SRC/gunicorn.conf.py" ]]
}
graceful_reload(){
 local master before after current pid new old i
 graceful_supported || { echo 'Unexpected Gunicorn unit; refusing worker signal.' >&2; return 1; }
 master=$(systemctl show -p MainPID --value "$WEB")
 [[ "$master" =~ ^[1-9][0-9]*$ ]] || return 1
 before=$(pgrep -P "$master" || true); [[ -n "$before" ]] || return 1
 systemctl kill --kill-who=main --signal=HUP "$WEB" || return 1
 for i in {1..75}; do
  current=$(systemctl show -p MainPID --value "$WEB")
  [[ "$current" == "$master" ]] && systemctl is-active --quiet "$WEB" || return 1
  after=$(pgrep -P "$master" || true); new=0; old=0
  for pid in $after; do
   if grep -qx "$pid" <<<"$before"; then old=1; else new=1; fi
  done
  if (( new && !old )); then echo 'Graceful HUP verified: replacement worker active; previous workers drained.'; return 0; fi
  sleep 1
 done
 echo 'Replacement worker did not become exclusive within 75s.' >&2; return 1
}
graceful_supported || fail 'Expected native draining Gunicorn unit without preload.'
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && APPLIED == 1 )); then
  echo 'Point checkpoint upgrade verification failed; restore source and static manifest. Synthetic QA transaction rolled back separately.' >&2
  cp -a "$BACKUP/$V" "$SRC/$V"
  cp -a "$BACKUP/$P" "$SRC/$P"
  cp -a "$BACKUP/$B" "$SRC/$B"
  cp -a "$BACKUP/$J" "$SRC/$J"
  app_exec manage.py collectstatic --no-input > "$T/rollback-static.log" 2>&1 || echo "Rollback static manifest failed; inspect." >&2
  if (( RELOADED == 1 )); then graceful_reload || echo "Rollback HUP verification failed; inspect worker state." >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
for item in point-checkpoint.patch verify_point_checkpoint.py; do
 curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 60 "https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops/$item" -o "$T/$item"
done
[[ "$(sha "$T/point-checkpoint.patch")" == "$PATCH_SHA" && "$(sha "$T/verify_point_checkpoint.py")" == "$QA_SHA" ]] || fail 'Patch/QA checksum mismatch.'
chmod 644 "$T/verify_point_checkpoint.py"
git apply --check "$T/point-checkpoint.patch"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
GATEWAY_SHA=$(sha "$S/nginx.conf")
# Observe actual current independent assets; never assume a pre-layout baseline.
sha256sum survey/forms.py survey/assets/css/respondent_pilot_design.css survey/assets/js/respondent_mobile_ux.js survey/assets/data/respondent_research_boundary.geojson > "$T/unchanged.sha256"
install -d -m 700 "$BACKUP"
cp --parents -a "$V" "$P" "$B" "$J" "$BACKUP/"
APPLIED=1
git apply "$T/point-checkpoint.patch"
chmod a+r "$V" "$P" "$B" "$J"
[[ "$(sha "$V")" == "$NEW_V" && "$(sha "$P")" == "$NEW_P" && "$(sha "$B")" == "$NEW_B" && "$(sha "$J")" == "$NEW_J" ]] || fail 'Patched source SHA mismatch.'
app_exec manage.py check
app_exec -c 'import django; django.setup(); from django.template.loader import get_template; get_template("partials/survey_section_partial.html"); get_template("base_survey_template.html"); print("Scoped respondent templates compiled.")'
# Real Django Client, production namespace, synthetic session and rollback-only
# writes. If any assertion fails, restore source before graceful HUPing live workers.
app_exec "$T/verify_point_checkpoint.py" --host "$IP"
# Keep old fingerprinted assets for already-open browsers; rebuild manifest.
app_exec manage.py collectstatic --no-input > "$T/collectstatic.log" 2>&1 || { tail -50 "$T/collectstatic.log"; fail "Static rebuild failed."; }
tail -3 "$T/collectstatic.log"
RELOADED=1
graceful_reload || fail "Could not verify graceful worker replacement."
for i in {1..30}; do
 code=$(curl --noproxy '*' -sS --max-time 3 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/" 2>/dev/null || true)
 [[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] && break
 sleep 1
done
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production entry failed after graceful HUP.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$GATEWAY_SHA" && "$(cat "$S/production-gateway/active.sha")" == "$GATEWAY_SHA" ]] || fail 'Gateway changed unexpectedly.'
sha256sum --quiet -c "$T/unchanged.sha256" || fail "An unrelated asset changed; inspect concurrent deployment."
APPLIED=0
echo 'Point checkpoints verified; rollback-only synthetic QA passed, live source ready. No migrations or respondent data edits.'
