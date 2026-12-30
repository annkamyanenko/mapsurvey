#!/usr/bin/env bash
# Production research boundary only: geometry from local approved file. No DB writes.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
INPUT=${1:-}; EXPECTED_SHA=${2:-}
TEMPLATE=survey/templates/base_survey_template.html
JS=survey/assets/js/respondent_research_boundary.js
CSS=survey/assets/css/respondent_research_boundary.css
GEO=survey/assets/data/respondent_research_boundary.geojson
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root required.'
[[ "$INPUT" == /tmp/nir-research-boundary.geojson && -f "$INPUT" && ! -L "$INPUT" && "$EXPECTED_SHA" =~ ^[a-f0-9]{64}$ ]] || fail 'Pass approved local GeoJSON and SHA256.'
[[ "$(stat -c %u "$INPUT")" == 0 ]] || fail 'Candidate must be root-owned.'
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" ]] || fail 'Canonical production UUID mismatch.'
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Gateway baseline mismatch.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
T=$(mktemp -d /tmp/mapsurvey-boundary.XXXXXX); chmod 755 "$T"
BACKUP="$BASE/backups/research-boundary-$(date -u +%Y%m%dT%H%M%SZ)"
CHANGED=0
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && CHANGED == 1 )); then
  echo 'Boundary verification failed: restore original template and remove only newly added source assets.' >&2
  cp -a "$BACKUP/$TEMPLATE" "$SRC/$TEMPLATE"
  rm -f -- "$SRC/$JS" "$SRC/$CSS" "$SRC/$GEO"
  app_exec manage.py collectstatic --no-input
  systemctl restart "$WEB"
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
install -m 600 -o root -g root "$INPUT" "$T/input.geojson"
[[ "$(sha "$T/input.geojson")" == "$EXPECTED_SHA" ]] || fail 'Approved GeoJSON checksum mismatch.'
# No geometry embedded in this generic script; all source attributes are discarded.
cat > "$T/validate_boundary.py" <<'VALIDATOR'
"""Validate the approved RFC7946 geometry; emit only geometry, never imported attributes.
No database connection. No geometry simplification, repair, clipping, or coordinate transform."""
import json
import math
import sys
from pathlib import Path

MAX_BYTES = 2_500_000
MAX_POINTS = 100_000

def validate(data):
    count = 0
    def crs(obj):
        value = obj.get("crs")
        if value is not None:
            name = value.get("properties", {}).get("name", "") if isinstance(value, dict) else ""
            if name not in ("EPSG:4326", "urn:ogc:def:crs:EPSG::4326", "urn:ogc:def:crs:OGC:1.3:CRS84", "OGC:CRS84"):
                raise ValueError("Only EPSG:4326 / RFC7946 longitude-latitude accepted.")
    def ring(r):
        nonlocal count
        if not isinstance(r, list) or len(r) < 4:
            raise ValueError("Invalid closed polygon ring.")
        result = []
        for p in r:
            if not isinstance(p, list) or len(p) != 2 or any(type(v) not in (int,float) or not math.isfinite(v) for v in p):
                raise ValueError("Each position must be a finite 2D longitude-latitude pair.")
            if not (-180 <= p[0] <= 180 and -90 <= p[1] <= 90):
                raise ValueError("Coordinate outside geographic range.")
            result.append(p)
            count += 1
            if count > MAX_POINTS:
                raise ValueError("More than 100,000 vertices: prepare a separately approved display export.")
        if r[0] != r[-1] or len({tuple(p) for p in r[:-1]}) < 3:
            raise ValueError("Ring not closed or degenerate.")
        return result
    def polygon(p):
        if not isinstance(p,list) or not p:
            raise ValueError("Empty polygon.")
        return [ring(r) for r in p]
    def feature(g):
        if not isinstance(g,dict):
            raise ValueError("Missing geometry.")
        crs(g)
        kind = g.get("type")
        coords = g.get("coordinates")
        if kind == "Polygon":
            checked = polygon(coords)
        elif kind == "MultiPolygon" and isinstance(coords,list) and coords:
            checked = [polygon(p) for p in coords]
        else:
            raise ValueError("Only Polygon or MultiPolygon accepted.")
        return {"type":"Feature","properties":{},"geometry":{"type":kind,"coordinates":checked}}
    if not isinstance(data,dict):
        raise ValueError("Expected GeoJSON object.")
    crs(data)
    kind = data.get("type")
    if kind == "FeatureCollection":
        if not isinstance(data.get("features"),list) or not data["features"]:
            raise ValueError("Empty collection.")
        features=[]
        for f in data["features"]:
            if not isinstance(f,dict) or f.get("type")!="Feature":
                raise ValueError("Invalid feature.")
            crs(f)
            features.append(feature(f.get("geometry")))
    elif kind == "Feature":
        features=[feature(data.get("geometry"))]
    else:
        features=[feature(data)]
    return {"type":"FeatureCollection","features":features},count

def main():
    src,dst=map(Path,sys.argv[1:3])
    raw=src.read_bytes()
    if not 0 < len(raw) <= MAX_BYTES:
        raise ValueError("File empty or larger than 2.5 MB: provide an approved display export.")
    data,vertices=validate(json.loads(raw))
    out=json.dumps(data,ensure_ascii=False,separators=(",",":"),allow_nan=False).encode("utf-8")
    if len(out)>MAX_BYTES:
        raise ValueError("Sanitized file too large.")
    dst.write_bytes(out+b"\n")
    print(f"Validated geometry only: {len(data['features'])} features, {vertices} vertices. No simplification or attributes.")
if __name__=="__main__":
    main()

VALIDATOR
cat > "$T/patch_template.py" <<'PATCH_TEMPLATE'
"""Add two scoped static includes and one map lifecycle call; preserve all other bytes."""
import sys
from pathlib import Path
src,dst=map(Path,sys.argv[1:3])
old=src.read_bytes()
uuid='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
cond=f"{{% if respondent_resume_enabled and not entry and not preview and survey.uuid|stringformat:'s' == '{uuid}' %}}"
end="{% endif %}"
anchors=[
    (b"{% if respondent_resume_enabled and not entry and not preview %}<link rel=\"stylesheet\" href=\"{% static 'css/respondent_pilot_design.css' %}\">{% endif %}",
     (cond+"<link rel=\"stylesheet\" href=\"{% static 'css/respondent_research_boundary.css' %}\">"+end).encode()),
    (b"<script src=\"{% static 'js/study_area.js' %}\"></script>",
     (cond+"<script src=\"{% static 'js/respondent_research_boundary.js' %}\"></script>"+end).encode()),
    (b"        window.applyRefLayerVisibility(visibleLayers);",
     ("        "+cond+"\n        if (window.ResearchBoundary) window.ResearchBoundary.show(map, hasMap, \"{% static 'data/respondent_research_boundary.geojson' %}\");\n        "+end).encode())
]
out=old
for a,b in anchors:
    assert out.count(a)==1, "Expected exact deployed template anchor."
    pair=a+b"\n"+b
    if out.count(pair)==1: continue
    assert b not in out, "Unexpected partial boundary integration."
    out=out.replace(a,pair,1)
undo=out
for a,b in anchors:
    assert undo.count(a+b"\n"+b)==1
    undo=undo.replace(a+b"\n"+b,a,1)
if old != out:
    # First install: prove no other template byte changed.
    assert undo==old, "Unexpected template difference."
dst.write_bytes(out)

PATCH_TEMPLATE
cat > "$T/boundary.js" <<'BOUNDARY_JS'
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
        if (state.map && state.legend) state.map.removeControl(state.legend);
        state.layer = null;
        state.legend = null;
    }
    function makeLegend(map) {
        var control = L.control({position: 'bottomleft'});
        control.onAdd = function () {
            var node = L.DomUtil.create('div', 'ms-research-boundary-legend');
            var symbol = document.createElement('span');
            symbol.className = 'ms-research-boundary-symbol';
            symbol.setAttribute('aria-hidden', 'true');
            node.appendChild(symbol);
            node.appendChild(document.createTextNode('Территория исследования'));
            return node;
        };
        return control.addTo(map);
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
        state.legend = makeLegend(map);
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
        if (state.layer) return;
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

BOUNDARY_JS
cat > "$T/boundary.css" <<'BOUNDARY_CSS'
body[data-pilot-ui] .ms-research-boundary-legend {
    display: flex;
    align-items: center;
    gap: 7px;
    max-width: calc(100vw - 90px);
    padding: 5px 8px;
    margin-left: 10px;
    margin-bottom: 5px;
    background: rgba(255,255,255,.94);
    color: #233238;
    border: 1px solid rgba(39,107,113,.25);
    border-radius: 4px;
    font: 500 11px/1.3 system-ui, sans-serif;
    box-shadow: 0 1px 5px #0001;
    pointer-events: none !important;
    white-space: normal;
}
body[data-pilot-ui] .ms-research-boundary-symbol {
    display: inline-block;
    flex: 0 0 17px;
    height: 11px;
    border: 2px dashed #276b71;
    background: transparent;
}
body[data-pilot-ui] .leaflet-researchBoundary-pane,
body[data-pilot-ui] .leaflet-researchBoundary-pane * { pointer-events: none !important; }
body[data-pilot-ui].ms-point-sheet-open .ms-research-boundary-legend { display: none; }
/* With crosshair placement active its central bottom buttons retain full space. */
body[data-pilot-ui]:has(#crosshair-overlay[style*="display: flex"]) .ms-research-boundary-legend,
body[data-pilot-ui]:has(#crosshair-overlay[style*="display: block"]) .ms-research-boundary-legend { display:none; }

BOUNDARY_CSS

python3 "$T/validate_boundary.py" "$T/input.geojson" "$T/boundary.geojson"
chmod 644 "$T/boundary.geojson"
# GEOS validity check via existing GIS runtime, without ORM or any database access.
app_exec -c 'import json,sys; from django.contrib.gis.geos import GEOSGeometry; data=json.load(open(sys.argv[1])); gs=[GEOSGeometry(json.dumps(f["geometry"]), srid=4326) for f in data["features"]]; assert all(g.geom_type in ("Polygon","MultiPolygon") and g.valid and not g.empty and g.area>0 for g in gs), "Invalid polygon topology; no repair attempted."; print("GEOS topology validated.")' "$T/boundary.geojson"
cd "$SRC"
[[ -f "$TEMPLATE" && ! -L "$TEMPLATE" && -d survey/assets/data ]] || fail 'Unexpected source layout.'
python3 "$T/patch_template.py" "$TEMPLATE" "$T/template.candidate"
if [[ -e "$JS" || -e "$CSS" || -e "$GEO" ]]; then
 if [[ -f "$JS" && -f "$CSS" && -f "$GEO" ]] && cmp -s "$JS" "$T/boundary.js" && cmp -s "$CSS" "$T/boundary.css" && cmp -s "$GEO" "$T/boundary.geojson" && cmp -s "$TEMPLATE" "$T/template.candidate"; then
   echo 'Exact boundary is already installed.'
   exit 0
 fi
 fail 'Existing or partial boundary differs; refusing overwrite. Review separately.'
fi
! cmp -s "$TEMPLATE" "$T/template.candidate" || fail 'Template already has partial boundary integration.'
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
GATEWAY_SHA=$(sha "$S/nginx.conf")
install -d -m 700 "$BACKUP"
cp --parents -a "$TEMPLATE" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/template.candidate" "$TEMPLATE"
install -m 644 -o root -g root "$T/boundary.js" "$JS"
install -m 644 -o root -g root "$T/boundary.css" "$CSS"
install -m 644 -o root -g root "$T/boundary.geojson" "$GEO"
for f in "$TEMPLATE" "$JS" "$CSS" "$GEO"; do runuser -u mapsurvey-pilot -- test -r "$SRC/$f" || fail 'Unreadable boundary source.'; done
app_exec manage.py check
app_exec -c 'import django; django.setup(); from django.template.loader import get_template; get_template("base_survey_template.html"); print("Scoped respondent template compiled.")'
app_exec manage.py collectstatic --no-input
ASSET=$(app_exec -c 'import django; django.setup(); from django.templatetags.static import static; print(static("data/respondent_research_boundary.geojson"))' | tail -n 1)
[[ "$ASSET" =~ ^/(staticfiles|static)/data/respondent_research_boundary([.][a-f0-9]+)?[.]geojson$ ]] || fail 'Unexpected static asset URL.'
systemctl restart "$WEB"
systemctl is-active --quiet "$WEB"
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o "$T/geometry.observed" -w '%{http_code}' "https://$IP$ASSET" 2>/dev/null || true)" == 200 ]] && cmp -s "$T/boundary.geojson" "$T/geometry.observed"; then break; fi
 sleep 1
done
cmp -s "$T/boundary.geojson" "$T/geometry.observed" || fail 'Static geometry differs or unavailable.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$GATEWAY_SHA" && "$(cat "$S/production-gateway/active.sha")" == "$GATEWAY_SHA" ]] || fail 'Gateway changed unexpectedly.'
# Do not follow canonical redirect, no test answers submitted.
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production backend entry failed.'
CHANGED=0
echo 'Boundary installed: sanitized geometry, no fill, dashed outline; no respondent data changed. Existing cover and gateway unchanged.'
