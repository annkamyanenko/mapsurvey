#!/usr/bin/env bash
# Canonical NIR mobile map finish controls. CSS and mobile UX JS only; no DB writes.
set -Eeuo pipefail
umask 077
B=/opt/mapsurvey-native; SRC=$B/source; S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
CSS=survey/assets/css/respondent_pilot_design.css
JS=survey/assets/js/respondent_mobile_ux.js
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
OLD_CSS=0cf8bdaef100977d81460b1345e82c9b18efbbbcd967450db31033868eb9a718
NEW_CSS=c8a1482565da7f7b015a81ade0ded45656b508ba12c20d059c562036bd9b7edc
OLD_JS=b0855aacd887574dc8c6fc9bd49609a58cb43ef687621bc7eec832e9635687a1
NEW_JS=be6e983e5994341a77c7d3cdea232c91560ad1820acafed06d48c746647291a3
sha(){ sha256sum "$1" | cut -d' ' -f1; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && $# -eq 0 && -r "$B/private/app.env" ]] || fail 'Authorized VPS root required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Concurrent gateway operation.'
cd "$SRC"
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
[[ -f "$CSS" && ! -L "$CSS" && -f "$JS" && ! -L "$JS" ]] || fail 'Unexpected source layout.'
if [[ "$(sha "$CSS")" == "$NEW_CSS" && "$(sha "$JS")" == "$NEW_JS" ]]; then echo 'Mobile finish layout already present; no overwrite.'; exit 0; fi
[[ "$(sha "$CSS")" == "$OLD_CSS" && "$(sha "$JS")" == "$OLD_JS" ]] || fail 'CSS or JS differs from exact baseline; no overwrite.'
T=$(mktemp -d /tmp/nir-finish-layout.XXXXXX); chmod 755 "$T"
BACKUP="$B/backups/finish-layout-$(date -u +%Y%m%dT%H%M%SZ)"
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
 echo 'Mobile finish layout verification failed: restore prior CSS and JS.' >&2
 cp -a "$BACKUP/$CSS" "$SRC/$CSS"
 cp -a "$BACKUP/$JS" "$SRC/$JS"
 app manage.py collectstatic --no-input
 if (( RELOADED == 1 )); then graceful_reload || echo 'Rollback worker drain unconfirmed; inspect.' >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
graceful_supported || fail 'Expected native draining Gunicorn unit without preload.'
cp "$CSS" "$T/candidate.css"
printf '\n' >> "$T/candidate.css"
cat >> "$T/candidate.css" <<'FINISH_CSS'
/* NIR map finish layout v1: both actions stay in the mobile map panel.
   Only the canonical survey's last map step gets the JS-set marker class.
   The existing review/submit flow and the card sheet are not changed. */
@media (max-width:768px), (max-width:900px) and (max-height:480px) and (pointer:coarse) {
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout {
    position:fixed;left:50%;right:auto;top:50%;transform:translate(-50%,-50%);
    box-sizing:border-box;width:calc(100% - 16px);max-width:500px;height:auto;
    max-height:calc(100vh - 16px);
    max-height:calc(100dvh - max(16px,env(safe-area-inset-top) + env(safe-area-inset-bottom) + 12px));
    border:1px solid var(--pilot-rule);border-radius:10px;overflow:hidden;
    box-shadow:0 12px 45px #00000040;
  }
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout.hidden {
    transform:translate(-50%,-50%);visibility:hidden;opacity:0;pointer-events:none;
  }
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout > #section-panel,
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] {
    display:flex;flex-direction:column;flex:1 1 auto;min-height:0;min-width:0;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .header,
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .survey-progress,
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > #navig_buttons {
    flex:0 0 auto;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .header {
    padding:12px 15px 3px;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #title {
    font-size:clamp(19px,5vw,21px);line-height:1.2;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .survey-progress {
    padding:2px 15px 5px;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > #content {
    display:flex;flex-direction:column;flex:1 1 auto;min-height:0;overflow-y:auto;overflow-x:hidden;
    overscroll-behavior:contain;-webkit-overflow-scrolling:touch;padding:2px 15px 7px;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .subheading,
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .subheading p {
    font-size:14px;line-height:1.4;margin-bottom:6px;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #content > * {flex-shrink:0;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .subheading {margin-bottom:0;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .ms-research-boundary-legend {margin-bottom:8px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .drawbutton {min-height:52px;margin-bottom:4px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .geo-tap-hint {margin:3px 0 5px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #respondent-draft-status {margin-top:7px!important;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > #navig_buttons {
    background:var(--pilot-paper);padding:8px 15px 8px;padding-bottom:max(8px,env(safe-area-inset-bottom));border-top:1px solid var(--pilot-rule);
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #navig_buttons .row {
    flex-direction:row;align-items:flex-end;gap:8px;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #navig_buttons .row>.col:first-child {
    width:auto;order:1;flex:0 0 auto;align-self:flex-end!important;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #navig_buttons .row>.col:last-child {
    width:auto;order:2;flex:1 1 0;align-self:stretch!important;
  }
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .ms-map-finish-gate {margin:0;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .ms-map-finish-gate p {margin:0 0 5px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] .ms-map-finish-gate .btn,
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #navig_buttons .btn {min-height:44px;}
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout > .made-with-mapsurvey-wrap {flex:0 0 auto;max-width:100%;margin:3px auto!important;}
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout > .abuse-footer {flex:0 0 auto;padding:0 15px 6px!important;}
}
/* On very short screens keep the mark action at the top of the scrollable
   content (instructions/legend remain readable below). Navigation has its own
   non-scrolling row. No form fields or links are hidden. */
@media (max-width:768px) and (max-height:610px), (max-width:900px) and (max-height:480px) and (pointer:coarse) {
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #content > .questions {order:-1;margin-bottom:6px;flex-shrink:0;}
}
@media (max-width:420px) and (max-height:610px) {
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > #content {padding-left:12px;padding-right:12px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] #content > .ms-research-boundary-legend {order:-2;margin-top:3px;margin-bottom:6px;}
}
@media (max-width:900px) and (max-height:480px) and (pointer:coarse) {
  body[data-pilot-ui]:not(.survey-form-layout):not(.survey-image-layout) #info_page.nir-mobile-finish-layout {max-width:640px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .header {padding-top:6px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > .survey-progress {padding-bottom:2px;}
  body[data-pilot-ui] #info_page.nir-mobile-finish-layout #section-data[data-layout="map"] > #navig_buttons {padding-top:4px;padding-bottom:4px;}
}
FINISH_CSS
cat > "$T/candidate.js" <<'FINISH_JS'
/* Respondent-only progressive presentation. No new fields, names, storage or
 * required rules. All questions stay mounted and enabled for the existing
 * feature serializer. Complex/conditional forms keep upstream presentation. */
(function () {
    'use strict';
    function mobile() { return window.matchMedia('(max-width: 768px)').matches || document.body.hasAttribute('data-pilot-ui'); }
    function tr(en, ru) { return /^ru/i.test(document.documentElement.lang) ? ru : en; }
    function button(text, cls) {
        var b=document.createElement('button');b.type='button';b.className=cls;b.textContent=text;return b;
    }
    // Respondent presentation only. Never alter the stored questionnaire,
    // choice codes, input labels' for= attributes, or original answer values.
    function stripNumberPrefix(element) {
        if(!element)return;
        var walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);
        var node;while((node=walker.nextNode())){
            if(!node.nodeValue.trim())continue;
            node.nodeValue=node.nodeValue.replace(/^\s*\d{1,3}\s*(?:\/\s*|[.)]\s+)(?=\S)/u,'');
            break;
        }
    }
    function addRequiredStar(label) {
        if(!label||label.querySelector('.ms-required-star'))return;
        // A literal trailing * from existing presentation is replaced, not
        // duplicated. Preserve every other part of the title markup.
        var walker=document.createTreeWalker(label,NodeFilter.SHOW_TEXT), node, last;
        while((node=walker.nextNode()))if(node.nodeValue.trim())last=node;
        if(last)last.nodeValue=last.nodeValue.replace(/\s*\*+\s*$/,'').replace(/\s+$/,'');
        var star=document.createElement('span');star.className='ms-required-star';star.textContent='\u00a0*';star.setAttribute('aria-hidden','true');
        var accessible=document.createElement('span');accessible.className='sr-only ms-required-description';accessible.textContent=tr(' (required)',' (обязательный вопрос)');
        label.append(star,accessible);
    }
    function decorateQuestionUI(root) {
        if(!root||!document.body.hasAttribute('data-pilot-ui'))return;
        root.querySelectorAll('#title,.question-group__title,.question-card > label,.geo-question-title').forEach(stripNumberPrefix);
        root.querySelectorAll('.question-card[data-required="true"] > label').forEach(addRequiredStar);
        root.querySelectorAll('.geo-block').forEach(function(block){if(block.querySelector('.geo-inp[data-required="true"]'))addRequiredStar(block.querySelector('.geo-question-title'));});
    }
    function headingKey(text){return String(text||'').trim().toLowerCase().replace(/\s+/g,' ');}
    function kind(card) {
        if (card.classList.contains('question-card--scale')) return 'rating';
        if (card.querySelector('textarea')) return 'text';
        if (card.querySelector('input[type="checkbox"]')) return 'multi';
        if (card.querySelector('input[type="radio"],select')) return 'choice';
        return 'other';
    }
    function popupWizard(popup, options) {
        if (!mobile() || !popup) return;
        decorateQuestionUI(popup);
        var form=popup.querySelector('form'), controls=form && form.querySelector('.layer-controls');
        if (!form || !controls || form.dataset.msWizard) return;
        var cards=Array.from(form.querySelectorAll('.question-card[data-field-name]'));
        var groups=Array.from(form.querySelectorAll('.question-group'));
        var pilot=document.body.hasAttribute('data-pilot-ui');
        // Only the simple long grouped point questionnaire pattern is eligible.
        // A conditional/required/upload/ranking/budget form retains upstream UX.
        var rules=document.getElementById('section-data');
        var raw=rules && rules.dataset.popupVisibilityRules;
        try { if (raw && Object.keys(JSON.parse(raw)).length) return; } catch (_) { return; }
        if (cards.length < 6 || groups.length < 2 || (!pilot && form.querySelector('[data-required="true"]')) || form.querySelector('.question-group--collapsible, [data-ranking], [data-fu-init], .budget, input[type="file"]')) return;
        var types=cards.map(kind);
        var firstRating=types.indexOf('rating'), endRating=firstRating;
        while (endRating>=0 && types[endRating]==='rating') endRating++;
        // Preserve order: leading place type + narrative, values, consecutive
        // rating statements, remaining fields. If the structure is different,
        // do not impose these semantic steps on another questionnaire.
        if (types[0]!=='choice' || types[1]!=='text' || types[2]!=='multi' || firstRating!==3 || endRating<=firstRating || endRating===cards.length) return;
        var steps=[cards.slice(0,2),cards.slice(2,3),cards.slice(3,endRating),cards.slice(endRating)];
        var titles=[tr('About this place','О месте'),tr('What makes it important','Ценности места'),tr('Attachment to this place','Привязанность к месту'),tr('Visit and future','Посещение и развитие')];
        var progress=document.createElement('div');progress.className='ms-mobile-step-progress';progress.setAttribute('aria-live','polite');
        var stepTitle=document.createElement('span');stepTitle.className='ms-step-title';
        var stepCount=document.createElement('span');stepCount.className='ms-step-counter';
        progress.append(stepTitle,stepCount);
        var nav=document.createElement('div');nav.className='ms-mobile-step-nav';
        var back=button(tr('Back','Назад'),'btn btn-outline-primary ms-step-back');
        var next=button(tr('Next','Далее'),'btn btn-primary ms-step-next');
        var apply=controls.querySelector('.layer-apply'); if (!apply) return;
        // Existing save/apply stays in its original form and handler. The
        // same action is presented as a labelled button at the final step.
        apply.textContent=tr('Save place','Сохранить место');apply.classList.add('ms-save-place');
        var otherControls=Array.from(controls.querySelectorAll('.layer-delete,.layer-edit'));
        form.insertBefore(progress,form.firstChild);nav.append(back,next);form.insertBefore(nav,controls);
        form.dataset.msWizard='1';
        var current=0;
        var originalEdit=controls.querySelector('.layer-edit');
        var sheet=document.body.hasAttribute('data-pilot-ui');
        var scrollArea=null, valueCount=null, moreHint=null, valueInputs=[], requiredHint=null;
        if(sheet) {
            // Keep the one original Leaflet popup and its live form. The
            // map's transformed pane cannot contain a viewport-fixed dialog;
            // portal the popup itself into body, without cloning any input.
            popup.classList.add('ms-point-sheet');
            popup.setAttribute('role','dialog');popup.setAttribute('aria-modal','true');
            popup.setAttribute('aria-label',tr('Place questionnaire','Карточка места'));
            document.body.appendChild(popup);document.body.classList.add('ms-point-sheet-open');
            form.dataset.msSheet='1';
            var head=document.createElement('header');head.className='ms-sheet-head';
            var originalDelete=controls.querySelector('.layer-delete');
            var top=document.createElement('div');top.className='ms-sheet-top';top.append(progress);
            if(originalDelete){
                // A plain, visible destructive action; no hidden menu or
                // ambiguous cancel label. Both new and existing marks require
                // confirmation before the original delete handler runs.
                var discard=button(tr('Remove this place','Удалить место'),'ms-sheet-discard');
                discard.addEventListener('click',function(){
                    if(window.confirm(tr('Remove this place and its answers?','Удалить это место и его ответы?')))originalDelete.click();
                });top.append(discard);
            }
            head.append(top);
            valueCount=document.createElement('div');valueCount.className='ms-sheet-count';valueCount.setAttribute('aria-live','polite');head.append(valueCount);
            requiredHint=document.createElement('p');requiredHint.className='ms-sheet-required';requiredHint.setAttribute('role','alert');requiredHint.hidden=true;head.append(requiredHint);
            scrollArea=document.createElement('div');scrollArea.className='ms-sheet-scroll';scrollArea.tabIndex=0;
            var foot=document.createElement('footer');foot.className='ms-sheet-footer';
            moreHint=document.createElement('div');moreHint.className='ms-sheet-more';moreHint.textContent=tr('Scroll to see all choices ↓','Прокрутите, чтобы увидеть все варианты ↓');
            // Move existing nodes once into the scroll container. This leaves
            // every label, input, event listener and name in the original form.
            Array.from(form.childNodes).forEach(function(n){if(n!==progress&&n!==nav&&n!==controls)scrollArea.appendChild(n);});
            nav.append(apply);foot.append(moreHint,nav);form.append(head,scrollArea,foot);
            controls.hidden=true;
            steps[1][0].classList.add('ms-value-card');
            valueInputs=Array.from(steps[1][0].querySelectorAll('input[type="checkbox"]'));
            valueInputs.forEach(function(input){
                var label=input.closest('label');if(!label || input.parentElement!==label)return;
                var text=label.textContent.trim(), parts=text.match(/^(.+?)\s+[—–]\s+(.+)$/u);if(!parts)return;
                // Only presentation changes: checkbox identity, name, value
                // and exact original wording in the database are untouched.
                Array.from(label.childNodes).forEach(function(n){if(n!==input)n.remove();});
                var copy=document.createElement('span');copy.className='ms-value-copy';
                var name=document.createElement('strong');name.textContent=parts[1];
                var description=document.createElement('em');description.textContent='('+parts[2]+')';
                copy.append(name,description);label.append(copy);label.classList.add('ms-value-option');
            });
            function updateSheetMeta(){
                var showValues=current===1;valueCount.hidden=!showValues;
                if(showValues)valueCount.textContent=tr('Choices: ','Вариантов: ')+valueInputs.length+' · '+tr('selected: ','выбрано: ')+valueInputs.filter(function(i){return i.checked;}).length;
                moreHint.hidden=!showValues || scrollArea.scrollHeight-scrollArea.scrollTop-scrollArea.clientHeight<=4;
            }
            form.addEventListener('change',updateSheetMeta);
            form.addEventListener('input',function(e){var c=e.target.closest('.question-card');if(c && c.classList.contains('question-card--invalid') && cardFilled(c))c.classList.remove('question-card--invalid');});
            scrollArea.addEventListener('scroll',updateSheetMeta,{passive:true});
            // ResizeObserver is tied to the DOM and disconnected on close.
            if(window.ResizeObserver){
                var observer=new ResizeObserver(updateSheetMeta);observer.observe(scrollArea);popup._msSheetObserver=observer;
            }
            popup._msSheetMeta=updateSheetMeta;
        }
        function cardFilled(card){
            var inputs=Array.from(card.querySelectorAll('input,textarea,select')).filter(function(e){return !e.disabled&&e.name&&!/^(hidden|button|submit|file|password)$/.test(e.type);});
            if(inputs.some(function(e){return /^(radio|checkbox)$/.test(e.type);}))return inputs.some(function(e){return /^(radio|checkbox)$/.test(e.type)&&e.checked;});
            return inputs.some(function(e){return String(e.value||'').trim()!=='';});
        }
        function firstInvalid(list){return list.find(function(c){return c.dataset.required==='true'&&!cardFilled(c);});}
        function validate(list){
            list.forEach(function(c){c.classList.toggle('question-card--invalid',c.dataset.required==='true'&&!cardFilled(c));});
            var invalid=firstInvalid(list);
            if(requiredHint){requiredHint.hidden=!invalid;requiredHint.textContent=tr('Answer all questions on this step.','Ответьте на все вопросы этого шага.');}
            if(invalid){invalid.scrollIntoView({block:'nearest'});return false;}return true;
        }
        function show(index, intentional) {
            current=index;
            if(requiredHint)requiredHint.hidden=true;
            cards.forEach(function (c) { c.classList.toggle('ms-step-inactive',steps[index].indexOf(c)===-1); });
            // Groups are not recreated or reparented; conditional visibility's
            // hidden attribute and disabled fields remain independent.
            groups.forEach(function(g){
                var activeCards=steps[index].filter(function(c){return g.contains(c);});
                g.classList.toggle('ms-step-inactive',!activeCards.length);
                if(sheet){
                    var head=g.querySelector('.question-group__head'), title=head&&head.querySelector('.question-group__title');
                    if(title){
                        // The wizard heading already names the active block.
                        // If a group spans two steps, or exactly duplicates the
                        // heading, keep its wrapper/help but suppress that title.
                        var total=cards.filter(function(c){return g.contains(c);}).length;
                        var redundant=activeCards.length>0&&(activeCards.length<total||headingKey(title.textContent)===headingKey(titles[index]));
                        title.classList.toggle('ms-redundant-heading',redundant);
                        var description=head.querySelector('.question-group__desc');
                        head.classList.toggle('ms-redundant-group-head',redundant&&!(description&&description.textContent.trim()));
                    }
                }
            });
            stepTitle.textContent=titles[index];stepCount.textContent=' · '+(index+1)+' / '+steps.length;
            back.hidden=index===0&&(!sheet||!originalEdit);next.hidden=index===steps.length-1;
            if(sheet&&index===0&&originalEdit)back.setAttribute('aria-label',tr('Back to correct the point location','Назад, изменить положение точки'));else back.removeAttribute('aria-label');
            apply.classList.toggle('ms-step-inactive',index!==steps.length-1);
            if(!sheet) otherControls.forEach(function(b){
                b.classList.add('ms-compact-control');
                var label=b.classList.contains('layer-delete')?tr('Delete place','Удалить место'):tr('Move place','Переместить место');
                b.setAttribute('aria-label',label);b.title=label;
            });
            form.dispatchEvent(new CustomEvent('ms:popup-content-changed',{bubbles:true,detail:{stepNavigation:!!intentional}}));
            if(intentional){var content=scrollArea||popup.querySelector('.leaflet-popup-content');if(content)content.scrollTop=0;}
            if(sheet)popup._msSheetMeta();
        }
        back.addEventListener('click',function(e){e.preventDefault();if(current>0)show(current-1,true);else if(sheet&&originalEdit)originalEdit.click();});
        next.addEventListener('click',function(e){e.preventDefault();if(current<steps.length-1&&(!sheet||validate(steps[current])))show(current+1,true);});
        // Capture runs before the existing jQuery Apply handler writes properties.
        if(sheet) apply.addEventListener('click',function(e){
            var bad=firstInvalid(cards);if(!bad)return;
            e.preventDefault();e.stopImmediatePropagation();
            var badStep=steps.findIndex(function(list){return list.indexOf(bad)>=0;});
            if(badStep!==current)show(badStep,true);validate(steps[badStep]);
        },true);
        show(0,false);
    }
    function finishReview(section) {
        if (!mobile() || !section || section.dataset.layout!=='map' || section.dataset.sectionCurrent!==section.dataset.sectionTotal || !section.querySelector('.geo-block')) return;
        var submit=section.querySelector('#navig_buttons input.next_button[type="submit"]');
        if (!submit || section.querySelector('.ms-map-finish-gate')) return;
        var pilot=document.body.hasAttribute('data-pilot-ui');
        var canonical=pilot&&location.pathname.indexOf('/surveys/1832cec5-29dd-4af8-8b6c-9b4e5c132765/')===0;
        if(canonical){var panel=section.closest('#info_page');if(panel)panel.classList.add('nir-mobile-finish-layout');}
        if(pilot) section.querySelectorAll('.geo-tap-hint').forEach(function(hint){hint.textContent=tr('Tap the map or use the button.','Коснитесь карты или нажмите кнопку.');});
        var prompt=pilot?tr('Marked all places?','Отметили все места?'):tr('Add all the places you want. Finish only when you are done marking.','Добавьте все значимые места. Когда закончите отмечать, можно завершить опрос.');
        var reviewPrompt=pilot?tr('Submit or return to the map.','Отправьте ответы или вернитесь к карте.'):tr('Ready to submit? You can still add or edit places.','Все места отмечены? Можно отправить ответы или вернуться к карте.');
        var gate=document.createElement('div');gate.className='ms-map-finish-gate';
        var msg=document.createElement('p');msg.textContent=prompt;
        var done=button(tr('Done marking','Закончить работу с картой'),'btn btn-outline-primary ms-map-done');
        if(canonical){
            var finishLayoutMedia=window.matchMedia('(max-width:768px), (max-width:900px) and (max-height:480px) and (pointer:coarse)');
            function finishLayoutLabel(){done.textContent=finishLayoutMedia.matches?tr('Finish survey','Завершить опрос'):tr('Done marking','Закончить работу с картой');}
            finishLayoutLabel();
            function finishLayoutResize(){if(!done.isConnected){window.removeEventListener('resize',finishLayoutResize);return;}finishLayoutLabel();}
            window.addEventListener('resize',finishLayoutResize);
        }
        var cancel=button(tr('Keep marking','Продолжить отмечать места'),'btn btn-link ms-map-continue');cancel.hidden=true;
        gate.append(msg,done,cancel);submit.parentNode.insertBefore(gate,submit);
        submit.classList.add('ms-early-finish');
        function review(on){submit.classList.toggle('ms-early-finish',!on);done.hidden=on;cancel.hidden=!on;msg.textContent=on?reviewPrompt:prompt;}
        function updateGate(){
            if(!pilot)return;
            var missing=Array.from(section.querySelectorAll('.geo-inp[data-required="true"]')).some(function(input){
                var btn=input.closest('.geo-block').querySelector('.drawbutton');
                return (Number(btn.dataset.featureCount)||0)<Math.max(1,Number(btn.dataset.minFeatures)||1);
            });
            done.disabled=missing;
            if(missing){review(false);msg.textContent=tr('Mark at least one place.','Отметьте хотя бы одно место.');}
            else if(!done.hidden)msg.textContent=prompt;
        }
        section._msUpdateFinish=updateGate;
        done.addEventListener('click',function(){if(!done.disabled)review(true);});cancel.addEventListener('click',function(){review(false);updateGate();});updateGate();
    }
    function closePointSheet(popup){
        if(!popup||!popup.classList.contains('ms-point-sheet'))return;
        if(popup._msSheetObserver){popup._msSheetObserver.disconnect();delete popup._msSheetObserver;}
        delete popup._msSheetMeta;
        document.body.classList.remove('ms-point-sheet-open');
    }
    function clearPointProperties(properties,form){
        if(!form||!form.dataset.msSheet)return;
        // serializeArray omits unchecked controls. Drop their old values
        // first so deselecting the final option really clears a saved value.
        form.querySelectorAll('.question-card input[name],.question-card select[name],.question-card textarea[name]').forEach(function(input){
            if(input.name!=='question_id'&&input.name!=='csrfmiddlewaretoken')delete properties[input.name];
        });
    }
    window.RespondentMobileUX={decorateQuestionUI:decorateQuestionUI,initPointPopup:popupWizard,closePointSheet:closePointSheet,clearPointProperties:clearPointProperties,initFinishReview:finishReview,updateFinishReview:function(section){if(section&&section._msUpdateFinish)section._msUpdateFinish();}};
})();
FINISH_JS
[[ "$(sha "$T/candidate.css")" == "$NEW_CSS" && "$(sha "$T/candidate.js")" == "$NEW_JS" ]] || fail 'Packaged candidate checksum mismatch.'
# Observe current unrelated inputs dynamically to allow independent checkpoint release.
sha256sum survey/views.py survey/forms.py survey/templates/base.html survey/templates/base_survey_template.html survey/templates/survey_section.html survey/templates/survey_thanks.html survey/templates/partials/survey_section_partial.html survey/assets/js/respondent_resume.js survey/assets/data/respondent_research_boundary.geojson "$S/nginx.conf" > "$T/unchanged.sha256"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
static_url(){ app -c 'import django,sys; django.setup(); from django.templatetags.static import static; print(static(sys.argv[1]))' "$1" | tail -n 1; }
old_css=$(static_url css/respondent_pilot_design.css)
old_js=$(static_url js/respondent_mobile_ux.js)
validate_css(){ [[ "$1" =~ ^/(staticfiles|static)/css/respondent_pilot_design([.][a-f0-9]+)?[.]css$ ]]; }
validate_js(){ [[ "$1" =~ ^/(staticfiles|static)/js/respondent_mobile_ux([.][a-f0-9]+)?[.]js$ ]]; }
validate_css "$old_css" && validate_js "$old_js" || fail 'Unexpected baseline static paths.'
[[ "$("${LOCAL[@]}" -o "$T/old.css" -w '%{http_code}' "https://$IP$old_css")" == 200 ]] && cmp -s "$CSS" "$T/old.css" || fail 'Baseline CSS not served.'
[[ "$("${LOCAL[@]}" -o "$T/old.js" -w '%{http_code}' "https://$IP$old_js")" == 200 ]] && cmp -s "$JS" "$T/old.js" || fail 'Baseline JS not served.'
install -d -m 700 "$BACKUP"
cp --parents -a "$CSS" "$JS" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/candidate.css" "$CSS"
install -m 644 -o root -g root "$T/candidate.js" "$JS"
runuser -u mapsurvey-pilot -- test -r "$SRC/$CSS" || fail 'Unreadable candidate CSS.'
runuser -u mapsurvey-pilot -- test -r "$SRC/$JS" || fail 'Unreadable candidate JS.'
app manage.py check
app manage.py collectstatic --no-input
asset_css=$(static_url css/respondent_pilot_design.css)
asset_js=$(static_url js/respondent_mobile_ux.js)
validate_css "$asset_css" && validate_js "$asset_js" || fail 'Unexpected new static paths.'
[[ "$asset_css" != "$old_css" && "$asset_js" != "$old_js" ]] || fail 'Expected distinct content-hashed asset URLs.'
RELOADED=1
graceful_reload || fail 'Could not verify graceful worker replacement.'
for i in {1..30}; do
 if [[ "$("${LOCAL[@]}" -o "$T/new.css" -w '%{http_code}' "https://$IP$asset_css" 2>/dev/null || true)" == 200 && "$("${LOCAL[@]}" -o "$T/new.js" -w '%{http_code}' "https://$IP$asset_js" 2>/dev/null || true)" == 200 ]] && cmp -s "$T/candidate.css" "$T/new.css" && cmp -s "$T/candidate.js" "$T/new.js"; then break; fi
 sleep 1
done
cmp -s "$T/candidate.css" "$T/new.css" && cmp -s "$T/candidate.js" "$T/new.js" || fail 'New assets not served.'
[[ "$("${LOCAL[@]}" -o "$T/retained.css" -w '%{http_code}' "https://$IP$old_css")" == 200 ]] && cmp -s "$T/old.css" "$T/retained.css" || fail 'Prior CSS not retained.'
[[ "$("${LOCAL[@]}" -o "$T/retained.js" -w '%{http_code}' "https://$IP$old_js")" == 200 ]] && cmp -s "$T/old.js" "$T/retained.js" || fail 'Prior JS not retained.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
sha256sum --quiet -c "$T/unchanged.sha256" || fail 'Unrelated source changed unexpectedly.'
[[ "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Gateway baseline changed.'
code=$(curl --noproxy '*' -sS --max-time 15 -H "Host: $IP" -H 'X-Forwarded-Proto: https' -H 'X-Mapsurvey-Production: 1' -o /dev/null -w '%{http_code}' "http://127.0.0.1:8000/surveys/$UUID/")
[[ "$code" == 301 || "$code" == 302 || "$code" == 303 ]] || fail 'Production entry check failed.'
CHANGED=0
echo 'PASS: canonical mobile map CTA and finish gate visible; previous assets retained and unrelated source unchanged.'
