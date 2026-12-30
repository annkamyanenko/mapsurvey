#!/usr/bin/env bash
# Scope: respondent CSS only. No questionnaire version, DB, cover, geometry or nginx changes.
set -Eeuo pipefail
umask 077
B=/opt/mapsurvey-native; SRC=$B/source; S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
CSS=survey/assets/css/respondent_pilot_design.css
GEO=survey/assets/data/respondent_research_boundary.geojson
TMPL=survey/templates/base_survey_template.html
BASELINE=39cec3f510c4d74207d19cbe94b334b004c11a9bc22564ce4ad5b5bc32ad083d
sha(){ sha256sum "$1" | cut -d' ' -f1; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && $# -eq 0 && -r "$B/private/app.env" ]] || fail 'Authorized VPS root required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Concurrent gateway operation.'
cd "$SRC"
[[ "$(cat "$S/production-gateway/uuid")" == 1832cec5-29dd-4af8-8b6c-9b4e5c132765 ]]
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]]
[[ -f "$CSS" && ! -L "$CSS" && -f "$GEO" && -f "$TMPL" ]]
if grep -q 'NIR legacy choices v1' "$CSS"; then echo 'Compatibility fix already present.'; exit 0; fi
[[ "$(sha "$CSS")" == "$BASELINE" ]] || fail 'Unexpected existing CSS, no overwrite.'
T=$(mktemp -d /tmp/nir-legacy-choice.XXXXXX); chmod 755 "$T"
BACKUP="$B/backups/legacy-choices-$(date -u +%Y%m%dT%H%M%SZ)"
app(){ (set -a; . "$B/private/app.env"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$B/state" PATH="$B/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; runuser -u mapsurvey-pilot --preserve-environment -- "$B/venv/bin/python" "$@"); }
reload_gracefully(){ systemctl kill --kill-who=main --signal=HUP "$WEB"; }
CHANGED=0
cleanup(){ code=$?; trap - EXIT; set +e; if (( code != 0 && CHANGED == 1 )); then echo 'Compatibility verification failed: restore CSS only.' >&2; cp -a "$BACKUP/$CSS" "$SRC/$CSS"; app manage.py collectstatic --no-input; reload_gracefully; fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
cat > "$T/fallback.css" <<'CSS_FALLBACK'
/* NIR legacy choices v1. The upstream custom radio/checkbox indicators use
 * :has(), but the real inputs are hidden even in engines without :has().
 * Restore the native controls only in browsers without that selector. */
@supports not selector(:has(input)) {
  body[data-pilot-ui] .question-card label > input[type="radio"],
  body[data-pilot-ui] .question-card label > input[type="checkbox"] {
    position: static !important;
    opacity: 1 !important;
    visibility: visible !important;
    display: inline-block !important;
    width: 18px !important;
    height: 18px !important;
    min-width: 18px !important;
    flex: 0 0 18px !important;
    margin: 0 9px 0 0 !important;
    vertical-align: middle;
    accent-color: #151515;
  }
  body[data-pilot-ui] .question-card label > input[type="radio"] {
    -webkit-appearance: radio; appearance: auto;
  }
  body[data-pilot-ui] .question-card label > input[type="checkbox"] {
    -webkit-appearance: checkbox; appearance: auto;
  }
  body[data-pilot-ui] .question-card label.ms-value-option {
    display: flex; padding: 6px 4px; min-height: 44px;
  }
  body[data-pilot-ui] .question-card--scale .rating-scale-strip__cell {
    display: flex; flex-direction: column; align-items: center;
    justify-content: center; gap: 4px; min-height: 48px;
    padding: 4px 0; cursor: pointer;
  }
  body[data-pilot-ui] .question-card--scale .rating-scale-strip__cell > input[type="radio"] {
    margin: 0 !important;
  }
}
CSS_FALLBACK
[[ "$(sha "$T/fallback.css")" == 321ea7e816e81ba1ec1d44d9521c5bf0758397c85efb3bf818b6ba3467a6d035 ]] || fail 'Packaged CSS checksum mismatch.'
GEOHASH=$(sha "$GEO"); TMPLHASH=$(sha "$TMPL"); NGINXHASH=$(sha "$S/nginx.conf")
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]]
# HUP replaces the worker gracefully; refuse if this is not the expected gunicorn service.
systemctl is-active --quiet "$WEB"
systemctl show "$WEB" -p ExecStart --value | grep -q 'gunicorn'
install -d -m 700 "$BACKUP"
cp --parents -a "$CSS" "$BACKUP/"
{ cat "$CSS"; printf '\n'; cat "$T/fallback.css"; } > "$T/candidate.css"
CHANGED=1
install -m 644 -o root -g root "$T/candidate.css" "$CSS"
app manage.py check
app manage.py collectstatic --no-input
ASSET=$(app -c 'import django; django.setup(); from django.templatetags.static import static; print(static("css/respondent_pilot_design.css"))' | tail -n 1)
[[ "$ASSET" =~ ^/(staticfiles|static)/css/respondent_pilot_design([.][a-f0-9]+)?[.]css$ ]] || fail 'Unexpected static asset URL.'
reload_gracefully
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o "$T/observed.css" -w '%{http_code}' "https://$IP$ASSET" 2>/dev/null || true)" == 200 ]] && cmp -s "$T/candidate.css" "$T/observed.css"; then break; fi
 sleep 1
done
# CSS minification/postprocessing is not permitted by this patch; compare exact bytes.
cmp -s "$T/candidate.css" "$T/observed.css" || fail 'New CSS not served.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after"
[[ "$(sha "$GEO")" == "$GEOHASH" && "$(sha "$TMPL")" == "$TMPLHASH" && "$(sha "$S/nginx.conf")" == "$NGINXHASH" && "$(cat "$S/production-gateway/active.sha")" == "$NGINXHASH" ]]
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/1832cec5-29dd-4af8-8b6c-9b4e5c132765/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production entry check failed.'
CHANGED=0
echo 'PASS: fallback CSS served. Graceful reload, cover and boundary unchanged, no answer data touched.'
