#!/usr/bin/env bash
# Legend-only upgrade. Existing boundary geometry, template, survey and gateway unchanged.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
JS=survey/assets/js/respondent_research_boundary.js
CSS=survey/assets/css/respondent_research_boundary.css
GEO=survey/assets/data/respondent_research_boundary.geojson
TEMPLATE=survey/templates/base_survey_template.html
OLD_JS=8948f9b933a46306c051a27c910f2cbf99c940736b946a94143204d0f6de5f19
OLD_CSS=ee4cf04027063dcc98d844506b12200bde7fbb43a949cb04c488b4c1d1790675
NEW_JS=43a7d8f649fa25b09650556df74fc02558e511ddf6ff2131e79e0b2406efafc7
NEW_CSS=43cd7b8ba133950de91fced96579837d88d9e6565fa9a0576c0b404d101413e1
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 && $# -eq 0 && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root required; no arguments.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" ]] || fail 'Canonical production UUID mismatch.'
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Gateway baseline mismatch.'
cd "$SRC"
for f in "$JS" "$CSS" "$GEO" "$TEMPLATE"; do [[ -f "$f" && ! -L "$f" ]] || fail 'Expected boundary installation missing.'; done
if [[ "$(sha "$JS")" == "$NEW_JS" && "$(sha "$CSS")" == "$NEW_CSS" ]]; then echo 'Legend upgrade already present.'; exit 0; fi
[[ "$(sha "$JS")" == "$OLD_JS" && "$(sha "$CSS")" == "$OLD_CSS" ]] || fail 'Boundary assets differ from exact deployed baseline. No overwrite.'
T=$(mktemp -d /tmp/mapsurvey-boundary-legend.XXXXXX); chmod 755 "$T"
BACKUP="$BASE/backups/boundary-legend-$(date -u +%Y%m%dT%H%M%SZ)"
CHANGED=0
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && CHANGED == 1 )); then
  echo 'Legend verification failed: restore only previous JS/CSS.' >&2
  cp -a "$BACKUP/$JS" "$SRC/$JS"
  cp -a "$BACKUP/$CSS" "$SRC/$CSS"
  app_exec manage.py collectstatic --no-input
  systemctl restart "$WEB"
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
cat > "$T/legend.js" <<'LEGEND_JS'
/* Reference geometry only. Not a question, not editableLayers, no admission rule. */
(function () {
    'use strict';
    var canonical = '1832cec5-29dd-4af8-8b6c-9b4e5c132765';
    var pathPrefix = '/surveys/' + canonical + '/';
    var paneName = 'researchBoundaryPane';
    var color = '#276b71';
    var state = {map: null, layer: null, legend: null, request: null, url: null, wanted: false, token: 0};
    function inScope() {
        return document.body && document.body.hasAttribute('data-pilot-ui') &&
            window.location.pathname.indexOf(pathPrefix) === 0;
    }
    function remove() {
        if (state.map && state.layer) state.map.removeLayer(state.layer);
        if (state.legend && state.legend.isConnected) state.legend.remove();
        state.layer = null;
        state.legend = null;
    }
    function ensurePanelLegend() {
        // The Leaflet bottom-left control sat underneath the desktop sidebar.
        // Place the explanation in normal panel flow, immediately after the
        // actual map instruction, never above the map or inside the answer form.
        var heading = document.querySelector('#section-panel #content > .subheading');
        if (!heading || !inScope() || !state.wanted || !state.layer) return;
        if (state.legend && state.legend.isConnected && state.legend.previousElementSibling === heading) return;
        if (state.legend && state.legend.isConnected) state.legend.remove();
        var node = document.createElement('div');
        node.className = 'ms-research-boundary-legend';
        var symbol = document.createElement('span');
        symbol.className = 'ms-research-boundary-symbol';
        symbol.setAttribute('aria-hidden', 'true');
        node.appendChild(symbol);
        node.appendChild(document.createTextNode('Пунктир — граница территории исследования'));
        heading.insertAdjacentElement('afterend', node);
        state.legend = node;
    }
    function draw(map, data) {
        if (!state.wanted || !inScope() || state.map !== map || state.layer) return;
        var pane = map.getPane(paneName) || map.createPane(paneName);
        // Tiles are 200; built-in reference layers 350; normal answer paths 400, markers 600.
        // Never intercept pointer input; neither pane nor child paths can receive a click.
        pane.style.zIndex = '344';
        pane.style.pointerEvents = 'none';
        state.layer = L.geoJSON(data, {
            pane: paneName,
            interactive: false,
            bubblingMouseEvents: false,
            style: {color: color, weight: 3, opacity: .95, dashArray: '7 5', fill: false}
        }).addTo(map);
        ensurePanelLegend();
    }
    function show(map, hasMap, url) {
        var wanted = Boolean(map && hasMap && url && inScope());
        if (!wanted) {
            state.wanted = false;
            state.token++;
            remove();
            return;
        }
        if (state.map !== map || state.url !== url) {
            remove();
            state.map = map;
            state.url = url;
            state.request = null;
        }
        state.wanted = true;
        if (state.layer) { ensurePanelLegend(); return; }
        var token = ++state.token;
        if (!state.request) {
            var request = fetch(url, {credentials: 'same-origin'}).then(function (response) {
                if (!response.ok) throw new Error('Boundary unavailable');
                return response.json();
            }).then(function (json) {
                if (!json || json.type !== 'FeatureCollection' || !Array.isArray(json.features) || !json.features.length) {
                    throw new Error('Boundary is empty or invalid');
                }
                return json;
            }).catch(function (error) {
                if (state.request === request) state.request = null; // Retry later, do not block response.
                throw error;
            });
            state.request = request;
        }
        state.request.then(function (data) {
            if (token === state.token) draw(map, data);
        }).catch(function () {
            // An unavailable reference layer must never prevent an answer.
            if (token === state.token) remove();
        });
    }
    window.ResearchBoundary = {show: show};
}());
LEGEND_JS
cat > "$T/legend.css" <<'LEGEND_CSS'
/* Compact, noninteractive explanation in the respondent's normal map panel flow. */
body[data-pilot-ui] #section-panel #content > .ms-research-boundary-legend {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: -3px 0 12px;
    padding: 0;
    color: #233238;
    font: 500 12px/1.35 system-ui, sans-serif;
    pointer-events: none;
    white-space: normal;
}
body[data-pilot-ui] .ms-research-boundary-symbol {
    display: inline-block;
    flex: 0 0 26px;
    height: 0;
    border: 0;
    border-top: 3px dashed #276b71;
    background: transparent;
}
body[data-pilot-ui] .leaflet-researchBoundary-pane,
body[data-pilot-ui] .leaflet-researchBoundary-pane * { pointer-events: none !important; }
LEGEND_CSS

[[ "$(sha "$T/legend.js")" == "$NEW_JS" && "$(sha "$T/legend.css")" == "$NEW_CSS" ]] || fail 'Packaged asset integrity failed.'
GEOSHA=$(sha "$GEO"); TMPLSHA=$(sha "$TEMPLATE"); GATEWAY_SHA=$(sha "$S/nginx.conf")
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
install -d -m 700 "$BACKUP"
cp --parents -a "$JS" "$CSS" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/legend.js" "$JS"
install -m 644 -o root -g root "$T/legend.css" "$CSS"
app_exec manage.py check
app_exec manage.py collectstatic --no-input
ASSETJS=$(app_exec -c 'import django; django.setup(); from django.templatetags.static import static; print(static("js/respondent_research_boundary.js"))' | tail -n 1)
ASSETCSS=$(app_exec -c 'import django; django.setup(); from django.templatetags.static import static; print(static("css/respondent_research_boundary.css"))' | tail -n 1)
[[ "$ASSETJS" =~ ^/(staticfiles|static)/js/respondent_research_boundary([.][a-f0-9]+)?[.]js$ && "$ASSETCSS" =~ ^/(staticfiles|static)/css/respondent_research_boundary([.][a-f0-9]+)?[.]css$ ]] || fail 'Unexpected static asset URL.'
systemctl restart "$WEB"
systemctl is-active --quiet "$WEB"
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o "$T/js.observed" -w '%{http_code}' "https://$IP$ASSETJS" 2>/dev/null || true)" == 200 && "$("${LOCAL[@]}" -o "$T/css.observed" -w '%{http_code}' "https://$IP$ASSETCSS" 2>/dev/null || true)" == 200 ]] && cmp -s "$T/legend.js" "$T/js.observed" && cmp -s "$T/legend.css" "$T/css.observed"; then break; fi
 sleep 1
done
cmp -s "$T/legend.js" "$T/js.observed" && cmp -s "$T/legend.css" "$T/css.observed" || fail 'New legend assets unavailable.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$GATEWAY_SHA" && "$(cat "$S/production-gateway/active.sha")" == "$GATEWAY_SHA" && "$(sha "$GEO")" == "$GEOSHA" && "$(sha "$TEMPLATE")" == "$TMPLSHA" ]] || fail 'Unrelated source changed unexpectedly.'
# Do not follow canonical redirect or submit any answers.
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production backend entry failed.'
CHANGED=0
echo 'Legend moved into map instruction panel; boundary geometry, template, cover, gateway, data untouched.'
