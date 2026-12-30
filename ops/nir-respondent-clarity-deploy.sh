#!/usr/bin/env bash
# NIR respondent guidance + truthful save status: JavaScript only. No DB/env or template changes.
set -Eeuo pipefail
umask 077
B=/opt/mapsurvey-native; SRC=$B/source; S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
JS=survey/assets/js/respondent_resume.js
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
OLD=966f18679a1da0d287dd081e242f1ad577c4dfcde4568e4b8feb8944c1eb20f3
NEW=1ce88191a2821ee05b8ddb26275ea117008b1df42a6823dfd28f31bbce8afe6e
sha(){ sha256sum "$1" | cut -d' ' -f1; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && $# -eq 0 && -r "$B/private/app.env" ]] || fail 'Authorized VPS root required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Concurrent gateway operation.'
cd "$SRC"
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
[[ -f "$JS" && ! -L "$JS" ]] || fail 'Unexpected source layout.'
if [[ "$(sha "$JS")" == "$NEW" ]]; then echo 'Respondent clarity patch already present; no overwrite.'; exit 0; fi
[[ "$(sha "$JS")" == "$OLD" ]] || fail 'Resume JS differs from exact baseline; no overwrite.'
T=$(mktemp -d /tmp/nir-respondent-clarity.XXXXXX); chmod 755 "$T"
BACKUP="$B/backups/respondent-clarity-$(date -u +%Y%m%dT%H%M%SZ)"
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
 echo 'Respondent clarity verification failed: restore previous JS only.' >&2
 cp -a "$BACKUP/$JS" "$SRC/$JS"
 app manage.py collectstatic --no-input
 if (( RELOADED == 1 )); then graceful_reload || echo 'Rollback worker drain unconfirmed; inspect.' >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
graceful_supported || fail 'Expected native draining Gunicorn unit without preload.'
cat > "$T/candidate.js" <<'RESPONDENT_JS'
/* Pending responses stay in the same browser, scoped to a random server-issued
   draft namespace and section. No credentials, uploads or third-party access.
   Submitted answers remain in the database; drafts never submit automatically. */
(function () {
    'use strict';
    if (window.RespondentResume) return;
    var prefix = 'mapsurvey.pending.v1.', ttl = 7 * 86400000, active = null;
    var requests = new WeakMap(), pending = false, restoring = false;
    var productionPath = '/surveys/1832cec5-29dd-4af8-8b6c-9b4e5c132765/';
    var previousAccepted = null;
    function productionPathMatches() { return location.pathname.indexOf(productionPath) === 0; }
    function pilot() { return productionPathMatches() && document.body && document.body.hasAttribute('data-pilot-ui'); }
    function addPilotInstructions(c) {
        if (!c.pilot) return;
        var heading = document.querySelector('#section-panel #content > .subheading');
        if (!heading) return;
        if (c.layout === 'form' && !heading.querySelector('[data-ms-research-purpose]')) {
            var purpose = document.createElement('p');
            purpose.dataset.msResearchPurpose = '1';
            purpose.textContent = 'Магистерское исследование Университета ИТМО: как люди воспринимают пойму Урала.';
            // Place one line before the existing voluntary-participation notice.
            var notice = Array.from(heading.querySelectorAll('p')).find(function(p) {return p.textContent.trim() === 'Об участии';});
            if (notice) heading.insertBefore(purpose,notice); else heading.appendChild(purpose);
        }
        if (c.layout === 'map') {
            // Keep the original question, study-area legend and other copy.
            // Replace only the exact existing introductory count sentence.
            var walker=document.createTreeWalker(heading,NodeFilter.SHOW_TEXT);
            var node; while ((node=walker.nextNode())) {
                if(node.nodeValue.indexOf('Количество мест не ограничено.')!==-1) {
                    node.nodeValue=node.nodeValue.replace('Количество мест не ограничено.','Достаточно отметить одно место, по желанию — несколько.');
                    break;
                }
            }
        }
    }
    function acceptedSectionText() { return 'Предыдущий раздел сохранён на сервере. Опрос ещё не завершён.'; }
    function draftText() { return 'Черновик сохранён на этом устройстве, в этом браузере (до 7 дней). Опрос ещё не завершён.'; }
    function unavailableText() { return 'Не удалось сохранить черновик на устройстве. Не закрывайте страницу до отправки ответов.'; }
    function failedText(c) {
        return c.localSaved ? 'Отправка не подтверждена сервером. Черновик сохранён в этом браузере; попробуйте снова.' : 'Отправка не подтверждена сервером. Черновик не сохранён на устройстве; не закрывайте страницу и попробуйте снова.';
    }
    function keys() {
        try { return Object.keys(localStorage).filter(function(k){ return k.indexOf(prefix) === 0; }); }
        catch (_) { return []; }
    }
    function remove(k) { try { localStorage.removeItem(k); } catch (_) {} }
    function read(k) { try { return JSON.parse(localStorage.getItem(k) || 'null'); } catch (_) { return null; } }
    function cleanup() {
        keys().forEach(function(k) { var d=read(k); if (!d || d.expires < Date.now()) remove(k); });
    }
    cleanup();
    var complete = document.getElementById('respondent-draft-complete');
    if (complete) {
        var scope = complete.dataset.scope;
        if (scope) keys().filter(function(k){return k.indexOf(prefix+scope+'.')===0;}).forEach(remove);
        if (scope && productionPathMatches()) {
            // The server-rendered completion marker is only present on the
            // acknowledgement page. Never claim completion on localStorage/HTMX alone.
            function confirmedThanks() {
                var p=document.querySelector('.pilot-thanks .text-center p');
                if (p && p.textContent.trim() === 'Ваши ответы сохранены.') p.textContent='Ответы отправлены и сохранены.';
            }
            if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded',confirmedThanks); else confirmedThanks();
        }
        return;
    }
    function controls(form) {
        return Array.from(form.elements).filter(function(e){
            return e.name && ['csrfmiddlewaretoken','nav_direction','goto'].indexOf(e.name)<0 &&
                /^(INPUT|TEXTAREA|SELECT)$/.test(e.tagName) && !/^(hidden|file|password|submit|button|reset|image)$/i.test(e.type);
        });
    }
    function current() {
        var d=document.getElementById('section-data'), f=document.getElementById('section_question_form');
        if (!d || !f || !d.dataset.draftScope || !d.dataset.draftStep) return null;
        return {key:prefix+d.dataset.draftScope+'.'+d.dataset.draftStep, scope:d.dataset.draftScope, step:d.dataset.draftStep, layout:d.dataset.layout, form:f, pilot:!!pilot(), localSaved:false};
    }
    function snapshot(c) {
        var values=controls(c.form).map(function(e){
            return {name:e.name, type:e.type, value:/^(radio|checkbox)$/.test(e.type)? e.value :
                e.multiple? Array.from(e.selectedOptions).map(function(o){return o.value;}) :e.value,
                checked:!!e.checked};
        });
        var geo=null;
        if (window._resumeGeoGet) { try { geo=window._resumeGeoGet(); } catch (_) {} }
        return {expires:Date.now()+ttl,values:values,geo:geo};
    }
    function persist() {
        if (restoring || !active || !active.form.isConnected) return;
        var d=snapshot(active), raw=JSON.stringify(d);
        active.localSaved=false;
        // Keep only small local draft data. No arbitrary binary upload data.
        if (raw.length>2000000) { status(active.pilot ? 'Черновик слишком большой для сохранения на устройстве. Не закрывайте страницу до отправки ответов.' : 'Черновик слишком большой. Нажмите «Далее», чтобы сохранить ответы на сервере.');return; }
        try { localStorage.setItem(active.key,raw); active.localSaved=true; pending=true; status(active.pilot ? draftText() : 'Черновик сохранен в этом браузере.'); }
        catch (_) { status(active.pilot ? unavailableText() : 'Черновик недоступен. Нажмите «Далее», чтобы сохранить ответы на сервере.'); }
    }
    function status(text) {
        var e=document.getElementById('respondent-draft-status');
        if (e && e.textContent !== text) e.textContent=text;
    }
    function restore(c,d) {
        if (!d || d.expires<Date.now() || !Array.isArray(d.values)) return;
        var list=controls(c.form);
        d.values.forEach(function(saved,i) {
            var e=list[i]; if(!e || e.name!==saved.name || e.type!==saved.type) return;
            if (/^(radio|checkbox)$/.test(e.type)) { if(e.value===saved.value) e.checked=saved.checked; }
            else if(e.multiple && Array.isArray(saved.value)) Array.from(e.options).forEach(function(o){o.selected=saved.value.indexOf(o.value)>=0;});
            else if(typeof saved.value==='string') e.value=saved.value;
        });
        if(window._resumeGeoRestore && d.geo && typeof d.geo==='object') {
            try { window._resumeGeoRestore(d.geo); } catch (_) {}
        }
        // Sync widget visibility/presentation with restored controls, without posting.
        list.forEach(function(e){
            // The upstream searchable dropdown stores the answer in a hidden
            // select. Its visible text is maintained by its own pick handler,
            // not by change events. Restore that presentation without firing
            // an input event (which would clear the restored selection).
            if(e.matches('select.cd-select')) {
                var box=e.closest('[data-choice-dropdown]');
                if(box) {
                    var search=box.querySelector('.cd-search'), label='';
                    box.querySelectorAll('.cd-option').forEach(function(option){
                        var selected=e.value!=='' && option.dataset.value===e.value;
                        if(selected) {label=option.textContent.trim();option.setAttribute('aria-selected','true');}
                        else option.removeAttribute('aria-selected');
                    });
                    if(search) search.value=label;
                }
            }
            e.dispatchEvent(new Event('change',{bubbles:true}));
        });
    }
    function init() {
        var c=current();
        if (!c || (active && active.form===c.form)) return;
        active=c; pending=false;
        addPilotInstructions(c);
        var label=c.form.querySelector('#respondent-draft-status');
        if (!label) {
            label=document.createElement('p');
            label.id='respondent-draft-status'; label.className='text-muted small mt-1';
            label.setAttribute('role','status');
            c.form.appendChild(label);
        }
        if (c.pilot) {
            label.textContent=c.layout==='map' ? 'Черновик хранится в этом браузере до 7 дней. Чтобы отправить ответы, завершите опрос.' : 'Черновик хранится в этом браузере до 7 дней. Нажатие «Далее» сохраняет раздел на сервере.';
            if (previousAccepted && previousAccepted.scope===c.scope && previousAccepted.step!==c.step) label.textContent=acceptedSectionText();
            previousAccepted=null;
        } else label.textContent='Черновик сохраняется в этом браузере до 7 дней.';
        // HTMX swaps the section without updating the browser URL upstream.
        // Keep reload on the section now displayed; no new history entries.
        try {
            var next=new URL(c.form.getAttribute('hx-post'),location.href);
            if(next.origin===location.origin && next.pathname.indexOf('/surveys/')===0 && location.pathname!==next.pathname)
                history.replaceState(history.state,'',next.pathname+next.search);
        } catch (_) {}
        var d=read(c.key);
        if(d && d.expires>=Date.now()) { restoring=true; try {restore(c,d);} finally {restoring=false;} pending=true;c.localSaved=true;status(c.pilot ? 'Черновик восстановлен из этого браузера. Опрос ещё не завершён.' : 'Черновик восстановлен.'); }
    }
    function changed(e) {
        if(active && (active.form.contains(e.target) || e.target.closest('.leaflet-popup form')) && e.target.name!=='csrfmiddlewaretoken') persist();
    }
    document.addEventListener('input', changed);
    document.addEventListener('change',changed);
    document.addEventListener('visibilitychange',function(){if(document.visibilityState==='hidden' && pending) persist();});
    window.addEventListener('pagehide',function(){if(pending) persist();});
    document.addEventListener('htmx:beforeRequest',function(e) {
        if(active && e.detail.elt===active.form) {
            persist(); requests.set(e.detail.xhr,active);
            if(active.pilot) status(active.localSaved ? 'Отправляем ответы. Черновик сохранён в этом браузере.' : 'Отправляем ответы. Не закрывайте страницу до подтверждения.');
        }
    });
    document.addEventListener('htmx:afterRequest',function(e) {
        var c=requests.get(e.detail.xhr);if(!c)return;
        if(e.detail.xhr.getResponseHeader('X-Mapsurvey-Draft-Saved')===c.step) {
            remove(c.key);
            if(c.pilot) {
                if(e.detail.xhr.getResponseHeader('HX-Redirect')) {
                    // The acknowledgement page, not this in-flight transition,
                    // confirms that the complete questionnaire is on the server.
                    if(active===c) status('Ответы получены сервером. Ожидайте подтверждения.');
                } else {
                    previousAccepted={scope:c.scope,step:c.step};
                    // HTMX can initialise the next section before afterRequest.
                    if(active && active!==c && active.scope===c.scope && active.step!==c.step) {
                        if(!pending) status(acceptedSectionText());
                        previousAccepted=null;
                    }
                }
            }
            if(active===c){active=null;pending=false;}
        } else if(!c.pilot) status('Ответы еще не отправлены. Черновик сохранен в этом браузере; попробуйте снова.');
        else if(active===c) status(failedText(c));
    });
    window.RespondentResume={init:init,changed:function(){if(active) persist();}};
    document.addEventListener('DOMContentLoaded',function(){setTimeout(init,0);});
    document.addEventListener('htmx:afterSettle',function(){setTimeout(init,0);});
})();
RESPONDENT_JS
[[ "$(sha "$T/candidate.js")" == "$NEW" ]] || fail 'Packaged JS checksum mismatch.'
# Snapshot current unrelated files: completion and CDN can be deployed independently.
sha256sum survey/views.py survey/templates/base_survey_template.html survey/templates/base.html survey/templates/survey_section.html survey/templates/survey_thanks.html survey/templates/partials/survey_section_partial.html survey/assets/css/respondent_pilot_design.css survey/assets/data/respondent_research_boundary.geojson "$S/nginx.conf" > "$T/unchanged.sha256"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
static_url(){ app -c 'import django; django.setup(); from django.templatetags.static import static; print(static("js/respondent_resume.js"))' | tail -n 1; }
validate_url(){ [[ "$1" =~ ^/(staticfiles|static)/js/respondent_resume([.][a-f0-9]+)?[.]js$ ]]; }
OLD_ASSET=$(static_url)
validate_url "$OLD_ASSET" || fail 'Unexpected existing static asset URL.'
[[ "$("${LOCAL[@]}" -o "$T/old.before" -w '%{http_code}' "https://$IP$OLD_ASSET")" == 200 ]] && cmp -s "$JS" "$T/old.before" || fail 'Baseline asset not served.'
install -d -m 700 "$BACKUP"
cp --parents -a "$JS" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/candidate.js" "$JS"
runuser -u mapsurvey-pilot -- test -r "$SRC/$JS" || fail 'Unreadable candidate JS.'
app manage.py check
# Do not clear the old hashed static files: in-progress browsers can keep their existing resources.
app manage.py collectstatic --no-input
ASSET=$(static_url)
validate_url "$ASSET" || fail 'Unexpected new static asset URL.'
[[ "$ASSET" != "$OLD_ASSET" ]] || fail 'Expected distinct content-hashed asset URL.'
RELOADED=1
graceful_reload || fail 'Could not verify graceful worker replacement.'
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o "$T/new.observed" -w '%{http_code}' "https://$IP$ASSET" 2>/dev/null || true)" == 200 ]] && cmp -s "$T/candidate.js" "$T/new.observed"; then break; fi
 sleep 1
done
cmp -s "$T/candidate.js" "$T/new.observed" || fail 'New JS not served.'
[[ "$("${LOCAL[@]}" -o "$T/old.after" -w '%{http_code}' "https://$IP$OLD_ASSET")" == 200 ]] && cmp -s "$T/old.before" "$T/old.after" || fail 'Previously served asset not retained.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
sha256sum --quiet -c "$T/unchanged.sha256" || fail 'Unrelated source changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Gateway baseline changed.'
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production entry check failed.'
CHANGED=0
echo 'PASS: localized respondent guidance and truthful save statuses served; old asset retained, cover, geometry, templates, backend and questionnaire untouched.'
