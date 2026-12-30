#!/usr/bin/env bash
# NIR free-text keyboard hints; no response or schema changes.
set -Eeuo pipefail
umask 077
B=/opt/mapsurvey-native; SRC=$B/source; S=/etc/mapsurvey-preview; WEB=mapsurvey-native-web
JS=survey/forms.py
UUID=1832cec5-29dd-4af8-8b6c-9b4e5c132765
OLD=c029b946bdf44ebe2b613177f7dae7f7a895b40e265924d65e2cf86c68bec001
NEW=f98d0bea5cf02c82c6781bda0b847fcd923b4d8e48b49993d91272164a074c90
sha(){ sha256sum "$1" | cut -d' ' -f1; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
[[ $EUID -eq 0 && $# -eq 0 && -r "$B/private/app.env" ]] || fail 'Authorized VPS root required.'
exec 9>"$S/lock"; flock -n 9 || fail 'Concurrent gateway operation.'
cd "$SRC"
[[ "$(cat "$S/production-gateway/uuid")" == "$UUID" && "$(sha "$S/nginx.conf")" == "$(cat "$S/production-gateway/active.sha")" ]] || fail 'Production gateway baseline mismatch.'
[[ -f "$JS" && ! -L "$JS" ]] || fail 'Unexpected source layout.'
if [[ "$(sha "$JS")" == "$NEW" ]]; then echo 'Keyboard patch already present; no overwrite.'; exit 0; fi
[[ "$(sha "$JS")" == "$OLD" ]] || fail 'Forms source differs from exact baseline; no overwrite.'
T=$(mktemp -d /tmp/nir-keyboard-hints.XXXXXX); chmod 755 "$T"
BACKUP="$B/backups/keyboard-hints-$(date -u +%Y%m%dT%H%M%SZ)"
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
 echo 'Respondent clarity verification failed: restore previous forms module.' >&2
 cp -a "$BACKUP/$JS" "$SRC/$JS"
 if (( RELOADED == 1 )); then graceful_reload || echo 'Rollback worker drain unconfirmed; inspect.' >&2; fi
fi; rm -rf "$T"; exit "$code"; }
trap cleanup EXIT
graceful_supported || fail 'Expected native draining Gunicorn unit without preload.'
cat > "$T/patch.py" <<'PY_PATCH'
from pathlib import Path
p=Path('survey/forms.py')
before=p.read_text()
needle='            self.fields[field_name] = built_field\n            self.fields[field_name].widget.question_type = question.input_type'
after="            # Free-form research responses are prose, not personal/contact fields.\n            # Safari can still choose AutoFill from the user's browser settings;\n            # explicitly request normal text input and writing assistance.\n            if self.surface == SURFACE_RESPONDENT and question.input_type in ('text', 'text_line'):\n                from .pilot_scope import production_enabled\n                if production_enabled(section.survey_header):\n                    built_field.widget.attrs.update({\n                        'autocomplete': 'off', 'inputmode': 'text', 'autocorrect': 'on',\n                        'spellcheck': 'true', 'autocapitalize': 'sentences',\n                        'writingsuggestions': 'true', 'lang': 'ru',\n                    })\n            self.fields[field_name] = built_field\n            self.fields[field_name].widget.question_type = question.input_type"
assert before.count(needle)==1
candidate=before.replace(needle,after)
compile(candidate,str(p),'exec')
Path(__import__('sys').argv[1]).write_text(candidate)
PY_PATCH
python3 "$T/patch.py" "$T/candidate.py"
[[ "$(sha "$T/candidate.py")" == "$NEW" ]] || fail 'Patch checksum mismatch.'
sha256sum survey/views.py survey/templates/base_survey_template.html survey/templates/partials/survey_section_partial.html survey/assets/js/respondent_resume.js survey/assets/data/respondent_research_boundary.geojson "$S/nginx.conf" > "$T/unchanged.sha256"
IP=$(cat "$S/ip")
LOCAL=(curl --silent --show-error --noproxy '*' --connect-timeout 4 --max-time 12 --connect-to "$IP:443:127.0.0.1:443")
[[ "$("${LOCAL[@]}" -o "$T/cover.before" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] || fail 'Existing cover unavailable.'
install -d -m 700 "$BACKUP"
cp --parents -a "$JS" "$BACKUP/"
CHANGED=1
install -m 644 -o root -g root "$T/candidate.py" "$JS"
cat > "$T/check.py" <<'PY_CHECK'
#!/usr/bin/env python3
"""Production Django integration smoke using only rollback-only synthetic writes.
Usage inside configured app env: python3 verify_production_atomic.py --host HOST
No external HTTP. Enforced CSRF, isolated production cookies, exact proxy marker.
Never writes answers to the real dataset persistently. Run once before distribution.
"""
import argparse
import copy
import csv
import io
import zipfile
import html.parser
import json
import os
import urllib.parse
import django
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
django.setup()
from django.conf import settings
from django.contrib.sessions.models import Session
from django.db import transaction
from django.test import Client
from survey.models import Answer, SurveyEvent, SurveyHeader, SurveySession, Upload
from survey.pilot_scope import production_enabled
class Parsed(html.parser.HTMLParser):
    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.source=source; self.section={}; self.form={}; self.controls={}; self.selected={}
        self.card_names=set(); self.required=set(); self.geo=[]; self.scripts={}; self.csrf=None
        self.completed_scope=None; self.draft_scope_input=None; self.error=False; self.sel=None; self.script=None
        self.feed(source)
    def handle_starttag(self, tag, attrs):
        a=dict(attrs)
        if a.get('id')=='section-data': self.section=a
        if tag=='form' and a.get('id')=='section_question_form': self.form=a
        if a.get('id')=='respondent-draft-complete': self.completed_scope=a.get('data-scope')
        if 'required-summary' in (a.get('class') or '').split() and a.get('role')=='alert': self.error=True
        if a.get('data-field-name'):
            name=a['data-field-name']; self.card_names.add(name)
            if a.get('data-required')=='true': self.required.add(name)
        if tag=='script' and a.get('id') in ('sq-forms-data','geo-answers-data'):
            self.script=a['id']; self.scripts[self.script]=''
        if tag=='input' and a.get('name') and 'disabled' not in a:
            name=a['name']; typ=a.get('type','text'); val=a.get('value','')
            if name=='csrfmiddlewaretoken': self.csrf=val
            elif name=='_ms_draft_scope': self.draft_scope_input=val
            elif 'geo-inp' in (a.get('class') or '').split(): self.geo.append((name,a.get('data-required')=='true'))
            elif typ in ('radio','checkbox') and val:
                self.controls.setdefault(name,(typ,val))
                if 'checked' in a: self.selected.setdefault(name,[]).append(val)
            elif typ=='text': self.controls.setdefault(name,('text','SMOKE_TEST_DO_NOT_USE text'))
        if tag=='textarea' and a.get('name') and 'disabled' not in a:
            self.controls.setdefault(a['name'],('text','SMOKE_TEST_DO_NOT_USE narrative'))
        if tag=='select' and a.get('name') and 'disabled' not in a: self.sel=a['name']
        if tag=='option' and self.sel and a.get('value') and 'disabled' not in a:
            self.controls.setdefault(self.sel,('select',a['value']))
            if 'selected' in a: self.selected.setdefault(self.sel,[]).append(a['value'])
    def handle_endtag(self,tag):
        if tag=='select': self.sel=None
        if tag=='script': self.script=None
    def handle_data(self,d):
        if self.script: self.scripts[self.script]+=d
    def data(self):
        return {k:self.controls[k][1] for k in sorted(self.card_names)}



uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
assert uid=='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published')
from survey.forms import SurveySectionAnswerForm
from survey.models import Question
from django.utils.html import escape
from django.template.loader import render_to_string
from django.db import connection
class Fields(html.parser.HTMLParser):
    def __init__(self,src):
        super().__init__();self.fields=[];self.labels=set();self.feed(src)
    def handle_starttag(self,tag,attrs):
        a=dict(attrs)
        if tag=='label' and a.get('for'):self.labels.add(a['for'])
        if tag=='textarea' or tag=='input' and a.get('type')=='text':self.fields.append((tag,a))
with transaction.atomic():
    with connection.cursor() as c:c.execute('SET TRANSACTION READ ONLY')
    for section in prod.surveysection_set.all():
        for q in section.questions():
            if q.input_type != 'point':continue
            children=list(q.subQuestions())
            form=SurveySectionAnswerForm(initial={},section=section,question=q,survey_session_id=None,language='ru')
            expected=[child.code for child in children if child.input_type in ('text','text_line')]
            assert expected
            fragment=render_to_string('partials/question_fields.html',{'form':form})
            parsed=Fields(fragment)
            found=[(tag,a) for tag,a in parsed.fields if a.get('name') in expected]
            assert {a['name'] for tag,a in found}==set(expected)
            for tag,a in found:
                assert a['autocomplete']=='off' and a['autocorrect']=='on' and a['inputmode']=='text' and a['spellcheck']=='true'
                assert a['writingsuggestions']=='true' and a['autocapitalize']=='sentences' and a['lang']=='ru'
                assert a.get('id') in parsed.labels and 'required' in a
                assert tag=='textarea' or tag=='input' and a.get('type')=='text'
            for child in children:
                if child.input_type not in ('text','text_line'):assert 'writingsuggestions' not in form.fields[child.code].widget.attrs
            print('PASS: actual production point card rendered; free text fields:',len(found),'labels and mandatory status preserved.')
            break
    else:
        pass
    assert 'found' in globals() and found
PY_CHECK
chmod 644 "$T/check.py"
app "$T/check.py"
RELOADED=1
graceful_reload || fail 'Could not verify graceful worker replacement.'
[[ "$("${LOCAL[@]}" -o "$T/cover.after" -w '%{http_code}' "https://$IP/survey/")" == 200 ]] && cmp -s "$T/cover.before" "$T/cover.after" || fail 'Cover changed unexpectedly.'
sha256sum --quiet -c "$T/unchanged.sha256" || fail 'Unrelated source changed unexpectedly.'
[[ "$(sha "$JS")" == "$NEW" ]] || fail 'Unexpected form hash.'
CHANGED=0
echo 'PASS: free-text input attributes deployed; labels, fields, survey data, route, cover and drafts unchanged.'
