#!/usr/bin/env bash
# Production-only crosshair guidance. No database or questionnaire changes.
set -Eeuo pipefail
umask 077
B=/opt/mapsurvey-native; SRC=$B/source; S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
TEMPLATE=survey/templates/base_survey_template.html
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
OLD=aba07bfffa90195c13619bce5dcc48e45fe9aff0f68c0b28681d1ce9d638558a
NEW=e5c584c2d5b291b5d1a9f99607a2d1185440f3cbccca9792616091d1915ed090
sha(){ sha256sum "$1" | cut -d' ' -f1; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && $# -eq 0 && -r "$B/private/app.env" ]] || fail 'Authorized VPS root required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Concurrent gateway operation.'
cd "$SRC"
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
[[ -f "$TEMPLATE" && ! -L "$TEMPLATE" ]] || fail 'Unexpected source layout.'
if [[ "$(sha "$TEMPLATE")" == "$NEW" ]]; then echo 'Map marker hint already present; no overwrite.'; exit 0; fi
[[ "$(sha "$TEMPLATE")" == "$OLD" ]] || fail 'Public template differs from exact CDN-local baseline; no overwrite.'
T=$(mktemp -d /tmp/nir-marker-hint.XXXXXX); chmod 755 "$T"
BACKUP="$B/backups/marker-hint-$(date -u +%Y%m%dT%H%M%SZ)"
app(){ (set -a; . "$B/private/app.env"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$B/state" PATH="$B/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; runuser -u mapsurvey-pilot --preserve-environment -- "$B/venv/bin/python" "$@"); }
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
CHANGED=0; RELOADED=0
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && CHANGED == 1 )); then
 echo 'Verification failed: restore previous respondent template only.' >&2
 cp -a "$BACKUP/$TEMPLATE" "$SRC/$TEMPLATE"
 if (( RELOADED == 1 )); then graceful_reload || echo 'Rollback worker drain unconfirmed; inspect.' >&2; fi
 fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
graceful_supported || fail 'Expected native draining Gunicorn unit without preload.'
cat > "$T/patch.py" <<'PATCH_HINT'
#!/usr/bin/env python3
"""Insert a production-only, passive map placement hint, preserving exact localized CDN baseline."""
from pathlib import Path
import hashlib,sys
BASELINE='aba07bfffa90195c13619bce5dcc48e45fe9aff0f68c0b28681d1ce9d638558a'
UUID='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
GUARD="{% if respondent_resume_enabled and not entry and not preview and survey.uuid|stringformat:'s' == '"+UUID+"' %}"
END='{% endif %}'
COPY='Передвиньте карту так, чтобы флажок оказался на значимом для вас месте.'
CSS='''<style id="nir-crosshair-hint-style">
  #crosshair-overlay .nir-crosshair-hint {
    position:absolute; top:9vh; top:max(20px,9vh); left:50%; transform:translateX(-50%);
    box-sizing:border-box; width:calc(100% - 32px); max-width:338px;
    margin:0; padding:12px 16px; border:1px solid #d5d5d5; border-radius:12px;
    background:rgba(255,255,255,.97); color:#222; text-align:center;
    font-family:inherit; font-size:15px; font-weight:500; line-height:1.45;
    box-shadow:0 3px 14px rgba(0,0,0,.12); pointer-events:none;
  }
  #crosshair-overlay .nir-crosshair-hint[hidden] {display:none!important;}
</style>'''
HTML='<div class="nir-crosshair-hint" id="nir-crosshair-hint" role="status" aria-live="polite" hidden>'+COPY+'</div>'
HANDLER='''    // Only a user-driven Leaflet drag dismisses the hint. Map initialization,
    // setView/panTo and fitting bounds must not dismiss it.
    function nirCrosshairHint(show) {
        var hint = document.getElementById('nir-crosshair-hint');
        if (hint) hint.hidden = !show;
    }
    map.on('dragstart', function() { nirCrosshairHint(false); });
'''
def digest(b):return hashlib.sha256(b).hexdigest()
def patch(raw):
    if digest(raw)!=BASELINE:raise ValueError('Unexpected template preimage; refusing to overwrite.')
    text=raw.decode('utf-8')
    def inject(needle,replacement):
        nonlocal text
        if text.count(needle)!=1:raise ValueError('Expected exactly one insertion anchor: '+needle)
        text=text.replace(needle,replacement,1)
    inject('</head>',GUARD+CSS+END+'\n</head>')
    inject('    <div class="crosshair-actions">', '    '+GUARD+HTML+END+'\n    <div class="crosshair-actions">')
    inject('    function showCrosshair(color, iconClass, editLayer) {',HANDLER+'\n    function showCrosshair(color, iconClass, editLayer) {')
    inject("        overlay.style.display = 'flex';\n    }\n\n    function hideCrosshair()", "        overlay.style.display = 'flex';\n        nirCrosshairHint(true);\n    }\n\n    function hideCrosshair()")
    inject("        overlay.style.display = 'none';\n        crosshairColor", "        overlay.style.display = 'none';\n        nirCrosshairHint(false);\n        crosshairColor")
    return text.encode('utf-8')
if __name__=='__main__':
    source=Path(sys.argv[1]);out=Path(sys.argv[2]);candidate=patch(source.read_bytes());out.write_bytes(candidate);print(digest(candidate))
PATCH_HINT
python3 "$T/patch.py" "$TEMPLATE" "$T/candidate.html"
[[ "$(sha "$T/candidate.html")" == "$NEW" ]] || fail 'Patched template SHA mismatch.'
# Snapshot unrelated files dynamically, including any independently verified form improvements.
sha256sum survey/views.py survey/forms.py survey/templates/base.html survey/templates/survey_section.html survey/templates/survey_thanks.html survey/templates/partials/survey_section_partial.html survey/assets/css/respondent_pilot_design.css survey/assets/css/nir-main-local-cdn.css survey/assets/js/respondent_resume.js survey/assets/js/respondent_mobile_ux.js survey/assets/data/respondent_research_boundary.geojson "$S/nginx.conf" > "$T/unchanged.sha256"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
install -d -m 700 "$BACKUP"
cp --parents -a "$TEMPLATE" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/candidate.html" "$TEMPLATE"
runuser -u mapsurvey-pilot -- test -r "$SRC/$TEMPLATE" || fail 'Unreadable candidate template.'
app -c 'import django; django.setup(); from django.template.loader import get_template; get_template("base_survey_template.html"); print("Public respondent template compiled.")'
# No live answer submission: use transaction rollback for an authorized Django
# test-client anonymous GET through the same gate used by production Nginx.
cat > "$T/verify.py" <<'VERIFY_RENDER'
import django,sys
from django.db import transaction
from django.test import Client
from django.conf import settings
django.setup()
from survey.models import SurveyHeader,SurveySession,Answer
from survey.pilot_scope import production_enabled
h,u=sys.argv[1:]; p=SurveyHeader.objects.get(uuid=u,is_canonical=True,status='published'); assert production_enabled(p)
with transaction.atomic():
    c=Client(enforce_csrf_checks=True)
    result=c.get('/surveys/'+u+'/',follow=True,secure=True,HTTP_HOST=h,HTTP_X_FORWARDED_PROTO='https',HTTP_X_MAPSURVEY_PRODUCTION='1')
    assert result.status_code==200
    html=result.content.decode('utf-8')
    assert html.count('id="nir-crosshair-hint"')==1 and 'Передвиньте карту так, чтобы флажок оказался на значимом для вас месте.' in html
    assert 'id="nir-crosshair-hint-style"' in html and "map.on('dragstart', function() { nirCrosshairHint(false); });" in html
    assert 'data-pilot-ui="1"' in html and 'vendor/nir-cdn/' in html
    transaction.set_rollback(True)
print('PASS: respondent route renders scoped hint, CDN remains local; all test writes rolled back.')
VERIFY_RENDER
chmod 644 "$T/verify.py"
app "$T/verify.py" "$IP" "$UUID"
RELOADED=1
graceful_reload || fail 'Could not verify graceful worker replacement.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
sha256sum --quiet -c "$T/unchanged.sha256" || fail 'Unrelated source changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Gateway baseline changed.'
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production entry check failed.'
CHANGED=0
echo 'PASS: crosshair guidance deployed; questionnaire, answers, map placement, cover and prior fixes unchanged.'
