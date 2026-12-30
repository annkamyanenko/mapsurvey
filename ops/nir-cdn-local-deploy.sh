#!/usr/bin/env bash
# Production respondent CDN localization. Assets, questions, DB, gateway/cover remain untouched.
# Supply separately downloaded, SHA-pinned vendor archive. No live CDN downloads here.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native; SRC=$BASE/source; ENVFILE=$BASE/private/app.env
S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
INPUT=${1:-}
BUNDLE_SHA=c2ad21450b3fd5f2220c14c7c730dd512282a1c5c46a87aa48fbbb353574df8c
TEMPLATE1=survey/templates/base_survey_template.html
TEMPLATE2=survey/templates/base.html
MAINCSS=survey/assets/css/main.css
LOCALCSS=survey/assets/css/nir-main-local-cdn.css
VENDOR=survey/assets/vendor/nir-cdn
GEO=survey/assets/data/respondent_research_boundary.geojson
fail(){ echo "ERROR: $*" >&2; exit 1; }
sha(){ sha256sum "$1" | cut -d' ' -f1; }
[[ $EUID -eq 0 && $# -eq 1 && -f "$ENVFILE" && -d "$SRC/.git" ]] || fail 'Authorized VPS root and one argument required.'
[[ "$INPUT" == /tmp/nir-cdn-vendor.tar.gz && -f "$INPUT" && ! -L "$INPUT" && "$(stat -c %u "$INPUT")" == 0 ]] || fail 'Expected root-owned regular /tmp/nir-cdn-vendor.tar.gz.'
exec 9>"$S/lock"; flock -n 9 || fail 'Gateway operation in progress.'
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Unexpected production gateway baseline.'
cd "$SRC"
for f in "$TEMPLATE1" "$TEMPLATE2" "$MAINCSS" "$GEO"; do [[ -f "$f" && ! -L "$f" ]] || fail 'Expected deployed source absent.'; done
[[ ! -e "$VENDOR" && ! -e "$LOCALCSS" ]] || fail 'Vendor files already present; review rather than overwrite.'
T=$(mktemp -d /tmp/mapsurvey-cdn-local.XXXXXX); chmod 755 "$T"
BACKUP="$BASE/backups/cdn-local-$(date -u +%Y%m%dT%H%M%SZ)"
CHANGED=0
RELOADED=0
PARENT_CREATED=0
app_exec(){ (set -a; . "$ENVFILE"; set +a; export PYTHONPATH="$SRC" DJANGO_SETTINGS_MODULE=mapsurvey.settings HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u mapsurvey-pilot --preserve-environment -- "$BASE/venv/bin/python" "$@"); }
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
cleanup(){ local code=$?; trap - EXIT; set +e; if (( code != 0 && CHANGED == 1 )); then
  echo 'CDN verification failed; restore original templates, remove only newly added static sources (old collected assets preserved).' >&2
  cp -a "$BACKUP/$TEMPLATE1" "$SRC/$TEMPLATE1"
  cp -a "$BACKUP/$TEMPLATE2" "$SRC/$TEMPLATE2"
  rm -f -- "$SRC/$LOCALCSS"
  rm -rf -- "$SRC/$VENDOR"
  if (( PARENT_CREATED == 1 )); then rmdir -- "$SRC/$(dirname "$VENDOR")" 2>/dev/null || true; fi
  app_exec manage.py collectstatic --no-input || echo "Rollback collectstatic failed; inspect static manifest." >&2
  if (( RELOADED == 1 )); then graceful_reload || echo "Rollback HUP verification failed; inspect worker state." >&2; fi
fi; rm -rf -- "$T"; exit "$code"; }
trap cleanup EXIT
install -m 600 -o root -g root "$INPUT" "$T/vendor.tar.gz"
[[ "$(sha "$T/vendor.tar.gz")" == "$BUNDLE_SHA" ]] || fail 'Archive SHA mismatch; source not changed.'
cat > "$T/patch_templates.py" <<'PATCH_TEMPLATES'
"""Generate production-only local vendor references. Refuse unexpected preimages."""
import hashlib
import pathlib
import re
import sys

UUID = "1832cec5-29dd-4af8-8b6c-9b4e5c132765"
VENDOR = "vendor/nir-cdn/"
SOURCE_SHA = {
    "base_survey_template.html": "95042587f06d159c8889891f547a1423a177b82ee43eb1819cba6f3a3ac7125a",
    "base.html": "fd53fe486f5ad1ca1dfcbf54ab2ad56d4d7e1283825d2a5b58cea68565d833b4",
    "main.css": "85cce4106f38f8b14071f0b510ea84bdb6ef1b8dec8c3c7c0aabc60ceeb2f6fc",
}
SURVEY_GUARD = "{% if respondent_resume_enabled and not entry and not preview and survey.uuid|stringformat:'s' == '" + UUID + "' %}"
THANKS_GUARD = "{% if respondent_pilot_design and survey.uuid|stringformat:'s' == '" + UUID + "' %}"
END = "{% endif %}"
MAP = {
    "https://unpkg.com/leaflet@1.4.0/dist/leaflet.css": "leaflet/leaflet.css",
    "https://unpkg.com/leaflet@1.4.0/dist/leaflet.js": "leaflet/leaflet.js",
    "https://use.fontawesome.com/releases/v5.15.4/css/all.css": "fontawesome/css/all.css",
    "https://stackpath.bootstrapcdn.com/bootstrap/4.3.1/css/bootstrap.min.css": "bootstrap/bootstrap.min.css",
    "https://code.jquery.com/jquery-3.3.1.slim.min.js": "jquery/jquery-3.3.1.slim.min.js",
    "https://cdnjs.cloudflare.com/ajax/libs/popper.js/1.14.7/umd/popper.min.js": "popper/popper.min.js",
    "https://stackpath.bootstrapcdn.com/bootstrap/4.3.1/js/bootstrap.min.js": "bootstrap/bootstrap.min.js",
    "https://cdnjs.cloudflare.com/ajax/libs/leaflet.draw/1.0.4/leaflet.draw.css": "leaflet.draw/leaflet.draw.css",
    "https://cdnjs.cloudflare.com/ajax/libs/leaflet.draw/1.0.4/leaflet.draw.js": "leaflet.draw/leaflet.draw.js",
    "https://unpkg.com/htmx.org@1.9.10": "htmx/htmx.min.js",
}
BASE = {u: p for u,p in MAP.items() if not (p.startswith("leaflet") or p.startswith("htmx"))}
BASE["https://fonts.googleapis.com/css2?family=DM+Sans:wght@400;500;700&display=swap"] = "dm-sans/base.css"
FONT_IMPORT = "@import url('https://fonts.googleapis.com/css2?family=DM+Sans:ital,opsz,wght@0,9..40,300;0,9..40,400;0,9..40,500;0,9..40,600;1,9..40,400&display=swap');"

def sha(raw):
    return hashlib.sha256(raw).hexdigest()

def verified(path, name):
    raw = path.read_bytes()
    assert sha(raw) == SOURCE_SHA[name], f"Unexpected preimage {path}"
    return raw.decode("utf-8")

def scoped_tag(text, url, local_path, guard, *, already_static=False, extra=""):
    # Exact URL in a single link/script start tag (the original may span lines).
    pattern = r'(?P<tag><(?:link|script)\b[^>]*?"' + re.escape(url) + r'"[^>]*>(?:</script>)?)'
    matches = list(re.finditer(pattern,text))
    assert len(matches) == 1, (url,len(matches))
    old = matches[0].group("tag")
    local = old.replace(url, "{% static '" + (local_path if already_static else VENDOR+local_path) + "' %}")
    # ManifestStaticFilesStorage may rewrite relative asset URLs in CSS/JS.
    # Upstream SRI was verified before vendoring; installer verifies exact
    # source SHA256. A CDN SRI digest must not be used for transformed local files.
    local = re.sub(r'\s+integrity="[^"]+"', "", local)
    local = re.sub(r'\s+crossorigin="[^"]*"', "", local)
    return text.replace(old, guard+local+extra+"{% else %}"+old+END, 1)

def patch_survey(text):
    text = scoped_tag(text, "{% static 'css/main.css' %}", "css/nir-main-local-cdn.css", SURVEY_GUARD, already_static=True)
    for url,path in MAP.items():
        extra = ""
        if path == "leaflet/leaflet.js":
            # Leaflet 1.4 strips only the *unhashed* marker-icon.png basename
            # from a computed CSS URL. Django rewrites it to marker-icon.HASH.png.
            # Explicitly set the local original-image directory for that default
            # icon; original filenames remain served alongside hashed ones.
            extra = r'''<script>L.Icon.Default.imagePath="{% static 'vendor/nir-cdn/leaflet/images/marker-icon.png' %}".replace(/marker-icon(?:\.[0-9a-f]+)?\.png$/, "");</script>'''
        text = scoped_tag(text,url,path,SURVEY_GUARD,extra=extra)
    return text

def patch_base(text):
    for url,path in BASE.items():
        text = scoped_tag(text,url,path,THANKS_GUARD)
    return text

def patch_css(text):
    assert text.count(FONT_IMPORT)==1
    assert text.count("@import")==1
    return text.replace(FONT_IMPORT,"@import url('../vendor/nir-cdn/dm-sans/survey.css');",1)

def run(source, out):
    templates=source / "survey/templates"
    css=source / "survey/assets/css"
    out.mkdir(parents=True,exist_ok=True)
    (out/"base_survey_template.html").write_text(patch_survey(verified(templates/"base_survey_template.html","base_survey_template.html")))
    (out/"base.html").write_text(patch_base(verified(templates/"base.html","base.html")))
    (out/"nir-main-local-cdn.css").write_text(patch_css(verified(css/"main.css","main.css")))
    for name in ("base_survey_template.html", "base.html", "nir-main-local-cdn.css"):
        print(f"{sha((out/name).read_bytes())}  {name}")

if __name__=="__main__":
    run(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
PATCH_TEMPLATES
cat > "$T/asset-manifest.sha256" <<'ASSET_MANIFEST'
60b19e5da6a9234ff9220668a5ec1125c157a268513256188ee80f2d2c8d8d36  bootstrap/bootstrap.min.css
c4c67449a48161948756315d653013fc88d1131448c52ae259c24b700f67923d  bootstrap/bootstrap.min.css.map
0a34a87842c539c1f4feec56bba982fd596b73500046a6e6fe38a22260c6577b  bootstrap/bootstrap.min.js
bcc7c16c45e6a2333d01a1eb232292a3edb49f924ceca3322640427cbe2980be  bootstrap/bootstrap.min.js.map
8d0ea07c520881094e27bdec469b0cdf073c87ca3a2bf8482cfeec092ca8b7ae  dm-sans/base.css
5d18d31d23ada61ebee1d589b11d5da30db9e158f589d5e35221ba2b1a45de54  dm-sans/rP2Hp2ywxg089UriCZ2IHSeH.woff2
ca72d2bcea8f4daa783dbdfa2d9b46068c3ce38168e05918fb867aa453b4f890  dm-sans/rP2Hp2ywxg089UriCZOIHQ.woff2
2a32f58c4865640d84d60e6bade92c9345d8ad70376e6bdae4c0553d2f5b6f31  dm-sans/rP2Wp2ywxg089UriCZaSExdy3sGt9zz86GPwyKK58VXh.woff2
71f3c9851c5a94ad14308d00b15ea2ec207b65ba80a0e9a43d45b2ee9ea631bd  dm-sans/rP2Wp2ywxg089UriCZaSExdy3sGt9zz86GPwyKy58Q.woff2
9fea608a947e67020c33cad9a6fe3d60c54119dfb8cff87768a8117a15ed7543  dm-sans/rP2Yp2ywxg089UriI5-g4vlH9VoD8Cmcqbu0-K4.woff2
a5d38fe99f930275684999b462c7123faa063d9e44e73b4b241723d884aa0f49  dm-sans/rP2Yp2ywxg089UriI5-g4vlH9VoD8Cmcqbu6-K6h9Q.woff2
89ec35aaa61ed5bf792500aad9571398b513cfd1717c3de40dbb414781cfe4cd  dm-sans/survey.css
99464ceb71bc9bbdcc72275faefe44f98eb5cbb6b5d8ee665b87b35376f1a96e  fontawesome/css/all.css
e4299464e7b012968eed63ac2db1c9509f56bca409ef9f71f2926a8c3c80b2a9  fontawesome/webfonts/fa-brands-400.eot
a3b9817780214caf01e8aec20bcdc2305a1ff34a15fae81ecd0923df9cd5cd0a  fontawesome/webfonts/fa-brands-400.svg
cda59d6efffa685830fd95b55f64ae9cb51279cd34b2410b69f84c7ec30157d9  fontawesome/webfonts/fa-brands-400.ttf
f9217f66874b0c01cd8c10b6a295dbc4f609acb6f5adc41c37da46641b57eb02  fontawesome/webfonts/fa-brands-400.woff
8ea8791754915a898a3100e63e32978a6d1763be6df8e73a39d3a90d691cdeef  fontawesome/webfonts/fa-brands-400.woff2
79d088064beb3826054fb88165416235897a856ca952fca1498b1c59b16aaa48  fontawesome/webfonts/fa-regular-400.eot
be0a084962d8066884f7fe9bd27ec16e51f5a93b72a502c92c5a24dc87eb2ebc  fontawesome/webfonts/fa-regular-400.svg
e8711bbb871afd8e9dea60e16d30f00c7e4837bbc9807065017475b849fa2313  fontawesome/webfonts/fa-regular-400.ttf
cb9e9e693192413cde2b1f21c1dc1d44b6fe7b27cc2b458e8b359d18f9ff8f4e  fontawesome/webfonts/fa-regular-400.woff
e42a88444448ac3d60549cc7c1ff2c8a9cac721034c073d80a14a44e79730cca  fontawesome/webfonts/fa-regular-400.woff2
373c04fd2418f5c77eea49d514731058f1907a94ff3b4e5d7c3e5767e8b53d8b  fontawesome/webfonts/fa-solid-900.eot
9674eb1bd5504717903837093a67668ea88f2ed006d91367d0d4b7aa1f9211fc  fontawesome/webfonts/fa-solid-900.svg
af6397503fcefbd613976c21ad5c1e37298c18bbe07d096db03ccd3af6e05ba8  fontawesome/webfonts/fa-solid-900.ttf
3f6d3488cf65374f6f676c315340b0ac2be832bd55240c809448e36ef9b96326  fontawesome/webfonts/fa-solid-900.woff
9834b82ad26e2a37583d22676a12dd2eb0fe7c80356a2114d0db1aa8b3899537  fontawesome/webfonts/fa-solid-900.woff2
b3bdcf5c741897a53648b1207fff0469a0d61901429ba1f6e88f98ebd84e669e  htmx/htmx.min.js
dde76b9b2b90d30eb97fc81f06caa8c338c97b688cea7d2729c88f529f32fbb1  jquery/jquery-3.3.1.slim.min.js
066daca850d8ffbef007af00b06eac0015728dee279c51f3cb6c716df7c42edf  leaflet/images/layers-2x.png
1dbbe9d028e292f36fcba8f8b3a28d5e8932754fc2215b9ac69e4cdecf5107c6  leaflet/images/layers.png
00179c4c1ee830d3a108412ae0d294f55776cfeb085c60129a39aa6fc4ae2528  leaflet/images/marker-icon-2x.png
574c3a5cca85f4114085b6841596d62f00d7c892c7b03f28cbfa301deb1dc437  leaflet/images/marker-icon.png
264f5c640339f042dd729062cfc04c17f8ea0f29882b538e3848ed8f10edb4da  leaflet/images/marker-shadow.png
611e07ac3138efd12961981e4e441f81526ad3cfb6efb517c4c2db8bf60febda  leaflet/leaflet.css
e8165148436ade4c48e186010ea276df1834af51b04c7129be9de891d688a81c  leaflet/leaflet.js
cfb63b573f9c5e755b6b07902afd25cbd044406e046dfe64660933e14559a1d8  leaflet/leaflet.js.map
76ca9e16668b033117f69922befd93944781ed1a9ca150243d7726043fdb08b4  leaflet.draw/images/spritesheet-2x.png
7aefbb34fa5d9a38b37bcd2d297ae2148a365692c5eff9d4162be9d2609fcbbc  leaflet.draw/images/spritesheet.png
7077bae968047180921324df351d95fe2f021cdaefa01e20645162402f767da4  leaflet.draw/images/spritesheet.svg
5f30f74696873efee5cd7f6ab7eda7d63e5c5a3e3c3b6e0ab2068662928df31f  leaflet.draw/leaflet.draw.css
b22a1f7385308e5adadd85a4c2d84e9fc523ebd70d37868cba0fe2387362460b  leaflet.draw/leaflet.draw.js
eaf003ef9d4321de625381657eaa69e0093fa6ab00c0201e3fd4847dd9878461  licenses/bootstrap-LICENSE.txt
9af36190332437f5ecd09974de43c1f7c77a310a996cdd8ceb25628b458840e1  licenses/dm-sans-OFL.txt
e779748dfe75e84f974df3c7bc07f842011a100159158b0f1f49b2f2a5a515cb  licenses/fontawesome-LICENSE.txt
aaf7cde8da1892839eb8045213df5bbe555ffd6fdf6fdc74ca21f9c5848cea2f  licenses/htmx-LICENSE.txt
2b3ed8ba424423a50b023e728530d94bc385cfc7c328ad65a3dfee9c7c0531c5  licenses/jquery-LICENSE.txt
fd18f1729c262487f89dcfff95c43b742a9a9f25ebe061977138b9bcd1e0123c  licenses/leaflet-LICENSE.txt
320f2c68ac27b7f7f2a78c490470a273d297e753ab37ba026944616bf0a62f47  licenses/leaflet-draw-LICENSE.txt
2961310ed05cd9373a08b8191c071425a7fede0ca5d807ca38fa5f5f61c5b834  licenses/popper-LICENSE.txt
66f3a07e1fa9b64a686b66381e4458dbc8abf3dbbff954720c4eec07b84411c2  popper/popper.min.js
6375ee05cbe54617e86bae446710b1535e93502a41e28d17df412ca7e7008f06  popper/popper.min.js.map
ASSET_MANIFEST
python3 - "$T/vendor.tar.gz" "$T/asset-manifest.sha256" "$T/assets" <<'VERIFY_VENDOR'
import hashlib,pathlib,sys,tarfile
bundle,manifest,dest=map(pathlib.Path,sys.argv[1:])
known={}
for line in manifest.read_text().splitlines():
    digest,name=line.split("  ",1)
    if name in known: raise ValueError("Duplicate manifest entry")
    known[name]=digest
assert len(known)==53
dest.mkdir()
seen=set();total=0
with tarfile.open(bundle,"r:gz") as archive:
    for m in archive:
        assert m.isfile() and m.name in known and m.name not in seen, "Unexpected archive member"
        assert 0 < m.size <= 2_000_000
        total+=m.size
        assert total < 6_000_000
        data=archive.extractfile(m).read()
        assert len(data)==m.size and hashlib.sha256(data).hexdigest()==known[m.name], "Asset SHA mismatch"
        p=dest/m.name
        assert dest.resolve() in p.resolve().parents
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_bytes(data)
        seen.add(m.name)
assert seen==set(known), "Missing vendor assets"
print("All 53 vendor SHA256 values verified.")
VERIFY_VENDOR
python3 "$T/patch_templates.py" "$SRC" "$T/generated"
# Only after all source hashes, vendor asset hashes and patch anchors pass.
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
GATEWAY_SHA=$(sha "$S/nginx.conf"); GEO_SHA=$(sha "$GEO"); MAIN_SHA=$(sha "$MAINCSS")
install -d -m 700 "$BACKUP"
cp --parents -a "$TEMPLATE1" "$TEMPLATE2" "$BACKUP/"
CHANGED=1
VENDOR_PARENT=$(dirname "$VENDOR")
if [[ ! -e "$VENDOR_PARENT" && ! -L "$VENDOR_PARENT" ]]; then
 install -d -m 755 -o root -g root "$VENDOR_PARENT"
 PARENT_CREATED=1
fi
[[ -d "$VENDOR_PARENT" && ! -L "$VENDOR_PARENT" ]] || fail "Unexpected vendor parent."
install -d -m 755 -o root -g root "$VENDOR"
cp -a "$T/assets/." "$VENDOR/"
chown -R root:root "$VENDOR"
find "$VENDOR" -type d -exec chmod 755 {} +
find "$VENDOR" -type f -exec chmod 644 {} +
( cd "$VENDOR" && sha256sum --quiet -c "$T/asset-manifest.sha256" )
install -m 644 -o root -g root "$T/generated/base_survey_template.html" "$TEMPLATE1"
install -m 644 -o root -g root "$T/generated/base.html" "$TEMPLATE2"
install -m 644 -o root -g root "$T/generated/nir-main-local-cdn.css" "$LOCALCSS"
for f in "$TEMPLATE1" "$TEMPLATE2" "$LOCALCSS"; do runuser -u mapsurvey-pilot -- test -r "$SRC/$f" || fail 'Unreadable template/style.'; done
app_exec manage.py check
app_exec -c 'import django; django.setup(); from django.template.loader import get_template; [get_template(x) for x in ("base_survey_template.html","base.html","survey_thanks.html")]; print("Full respondent templates compiled.")'
app_exec manage.py collectstatic --no-input
# All pinned assets and clone CSS must resolve to collected, preferably hashed,
# static files. Verify public TLS can serve every critical top-level asset.
app_exec -c 'import django, pathlib; django.setup(); from django.conf import settings; from django.templatetags.static import static; names=["css/nir-main-local-cdn.css"]+[str(p.relative_to(pathlib.Path(settings.BASE_DIR)/"survey/assets")) for p in (pathlib.Path(settings.BASE_DIR)/"survey/assets/vendor/nir-cdn").rglob("*") if p.is_file()]; paths=[static(n) for n in names]; assert all(p.startswith("/staticfiles/") for p in paths); print("\n".join(paths))' > "$T/paths"
[[ "$(sort -u "$T/paths" | grep -c '^/staticfiles/' || true)" == 54 ]] || fail 'Static manifest incomplete.'
RELOADED=1
graceful_reload || fail "Could not verify graceful worker replacement."
systemctl is-active --quiet "$WEB"
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o /dev/null -w '%{http_code}' "https://$IP$(head -n1 "$T/paths")" 2>/dev/null || true)" == 200 ]]; then break; fi
 sleep 1
done
# No reliance on browser-side CDN availability. Direct local TLS checks only.
while IFS= read -r p; do
 [[ "$p" =~ ^/staticfiles/(css/nir-main-local-cdn|vendor/nir-cdn/)[A-Za-z0-9._/-]+$ ]] || fail 'Unexpected collected static path.'
 [[ "$("${LOCAL[@]}" -o /dev/null -w '%{http_code}' "https://$IP$p")" == 200 ]] || fail "Localized asset unavailable: $p"
done < "$T/paths"
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$GATEWAY_SHA" && "$(cat "$S/production-gateway/active.sha")" == "$GATEWAY_SHA" && "$(sha "$GEO")" == "$GEO_SHA" && "$(sha "$MAINCSS")" == "$MAIN_SHA" ]] || fail 'Unrelated source changed unexpectedly.'
# Do not follow canonical redirect; no test answer submission.
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production backend entry failed.'
CHANGED=0
echo 'Production-only local CDN resources deployed; old assets retained, original CSS, boundary, cover, gateway, questions and data unchanged.'
