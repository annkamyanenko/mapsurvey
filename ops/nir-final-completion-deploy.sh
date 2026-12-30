#!/usr/bin/env bash
# Production completion only. Exact source preflight, rollback-only QA before graceful HUP.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
COMMIT=${1:-}
PATCH_SHA=1b7907598bd55dc07088fd3c0b930beafffc6deddc8b7daeed4c55d08f6e0647
QA_SHA=4c7d7499d02e5c5ee3765b81a3ead2d17c0b36472ce4d052f3cde083c9797f95
V=survey/views.py
P=survey/templates/partials/survey_section_partial.html
OLD_V=75c0dd278006bb84a4fb0a73754fa2d2e6ee9c006fadfcbc9e5c8ca9d28882e3
OLD_P=62e4988c7e5d404fe173d2ee286a73a87efb7357a8ce59ebc54be83da6c8a462
NEW_V=bbb55723e1f9d0b8415fab15387dc33be36366e3410241cdacfaf9b3ee7b5725
NEW_P=6ad9d6832f4a92417f397f3e1b9c295f69f7dfbb764e18db4688a4b94d37df6e
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 && "$COMMIT" =~ ^[a-f0-9]{40}$ && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root and immutable full commit required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
cd "$SRC"
for f in "$V" "$P"; do [[ -f "$f" && ! -L "$f" ]] || fail 'Unexpected source layout.'; done
if [[ "$(sha "$V")" == "$NEW_V" && "$(sha "$P")" == "$NEW_P" ]];then echo 'Completion patch already installed; no changes.';exit 0;fi
[[ "$(sha "$V")" == "$OLD_V" && "$(sha "$P")" == "$OLD_P" ]] || fail 'Exact deployed views/partial SHA mismatch; no overwrite.'
T=$(mktemp -d /tmp/mapsurvey-final-completion.XXXXXX); chmod 755 "$T"
BACKUP="$BASE/backups/final-completion-$(date -u +%Y%m%dT%H%M%SZ)"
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
  echo 'Completion upgrade verification failed; restore only source files. Synthetic QA transaction rolled back separately.' >&2
  cp -a "$BACKUP/$V" "$SRC/$V"
  cp -a "$BACKUP/$P" "$SRC/$P"
  if (( RELOADED == 1 )); then graceful_reload || echo "Rollback HUP verification failed; inspect worker state." >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
for item in respondent-final-completion.patch verify_completion_atomic.py; do
 curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --max-time 60 "https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops/$item" -o "$T/$item"
done
[[ "$(sha "$T/respondent-final-completion.patch")" == "$PATCH_SHA" && "$(sha "$T/verify_completion_atomic.py")" == "$QA_SHA" ]] || fail 'Patch/QA checksum mismatch.'
chmod 644 "$T/verify_completion_atomic.py"
git apply --check "$T/respondent-final-completion.patch"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
GATEWAY_SHA=$(sha "$S/nginx.conf")
install -d -m 700 "$BACKUP"
cp --parents -a "$V" "$P" "$BACKUP/"
APPLIED=1
git apply "$T/respondent-final-completion.patch"
chmod a+r "$V" "$P"
[[ "$(sha "$V")" == "$NEW_V" && "$(sha "$P")" == "$NEW_P" ]] || fail 'Patched source SHA mismatch.'
app_exec manage.py check
app_exec -c 'import django; django.setup(); from django.template.loader import get_template; get_template("partials/survey_section_partial.html"); print("Scoped respondent partial compiled.")'
# Real Django Client, production namespace, synthetic session and rollback-only
# writes. If any assertion fails, restore source before graceful HUPing live workers.
app_exec "$T/verify_completion_atomic.py" --host "$IP"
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
APPLIED=0
echo 'Completed final submission semantics upgraded; rollback-only synthetic QA passed, live source ready. No migrations or respondent data edits.'
