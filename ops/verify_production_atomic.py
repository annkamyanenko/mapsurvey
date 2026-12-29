#!/usr/bin/env python3
"""Production Django integration smoke using only rollback-only synthetic writes.
Usage inside configured app env: python3 verify_production_atomic.py --host HOST
No external HTTP. Enforced CSRF, isolated production cookies, exact proxy marker.
Never writes answers to the real dataset persistently. Run once before distribution.
"""
import argparse
import copy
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
        self.completed_scope=None; self.error=False; self.sel=None; self.script=None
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


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--host',required=True);a=p.parse_args()
    host=a.host;parsed=urllib.parse.urlsplit('//'+host)
    assert parsed.netloc==host and parsed.hostname and not parsed.username and not parsed.password and not parsed.path and host not in ('*',''), 'Invalid host'
    uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','');assert uid and uid!=os.environ.get('MAPSURVEY_RESUME_SURVEY_UUID')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published');assert production_enabled(prod)
    root='/surveys/'+uid+'/'
    absolute='https://'+host
    before=(SurveySession.objects.filter(survey=prod).count(),Answer.objects.filter(survey_session__survey=prod).count())
    client=Client(enforce_csrf_checks=True)
    # Deliberately fake preview jar entries (not real credentials). Public route
    # must neither use nor replace these; its first-party names are distinct.
    old_session='z'*32;old_csrf='y'*32
    client.cookies[settings.SESSION_COOKIE_NAME]=old_session
    client.cookies[settings.CSRF_COOKIE_NAME]=old_csrf
    prod_session_keys=set(); sid=None
    def get(path,follow=False,marker='1'):
        return client.get(path,follow=follow,secure=True,HTTP_HOST=host,HTTP_X_FORWARDED_PROTO='https',HTTP_X_MAPSURVEY_PRODUCTION=marker)
    def post(path,page,fields,csrf=True):
        target=urllib.parse.urlsplit(page.form['hx-post'])
        assert not target.netloc and target.path.startswith(root),'Unexpected form target'
        data=dict(fields)
        if csrf:data['csrfmiddlewaretoken']=page.csrf
        response=client.post(target.path,data=data,secure=True,HTTP_HOST=host,HTTP_X_FORWARDED_PROTO='https',HTTP_X_MAPSURVEY_PRODUCTION='1',HTTP_HX_REQUEST='true',HTTP_ORIGIN=absolute,HTTP_REFERER=absolute+path)
        remember_cookie();return response
    def remember_cookie():
        key=client.cookies.get('__Host-ms_prod_session')
        if key and key.value:prod_session_keys.add(key.value)
        assert client.cookies[settings.SESSION_COOKIE_NAME].value==old_session
        assert client.cookies[settings.CSRF_COOKIE_NAME].value==old_csrf
    def parse(response):
        assert response.status_code==200,'Expected successful form render'
        return Parsed(response.content.decode('utf-8'))
    def scope(page):return tuple(page.section.get(k) for k in ('data-session-id','data-draft-scope','data-draft-step'))
    def rejected(path,page,data,label,expected_rows):
        response=post(path,page,data);returned=parse(response)
        assert not response.get('X-Mapsurvey-Draft-Saved') and not response.get('HX-Redirect')
        assert scope(returned)==scope(page) and returned.error,'Rejection must retain same section'
        assert Answer.objects.filter(survey_session_id=sid).count()==expected_rows,'Invalid POST wrote data'
        print('PASS rejected:',label,flush=True);return returned
    try:
        with transaction.atomic():
            try:
                for path,marker in [('/admin/','1'),('/surveys/'+uid+'/download','1'),('/surveys/'+uid+'/upload/','1'),('/surveys/other/','1'),(root,'0')]:
                    assert get(path,marker=marker).status_code==404,'Unexpected exposed path'
                response=get(root,follow=True);general=parse(response);remember_cookie()
                assert general.section.get('data-layout')=='form' and all(scope(general));sid=int(scope(general)[0])
                assert SurveySession.objects.filter(pk=sid,survey=prod).exists()
                assert b'data-pilot-ui="1"' in response.content and 'noindex' in response.get('X-Robots-Tag','')
                for name in ('__Host-ms_prod_session','__Host-ms_prod_csrf'):
                    cookie=client.cookies[name];assert cookie.value and cookie['secure'] and cookie['path']=='/' and not cookie['domain'] and cookie['samesite']=='Lax'
                assert client.cookies['__Host-ms_prod_session']['httponly']
                assert len(general.card_names)==7 and general.required==general.card_names
                general_path=response.wsgi_request.path;good_general=general.data()
                assert not Answer.objects.filter(survey_session_id=sid).exists()
                # Enforcement is real, rather than a Client with CSRF disabled.
                invalid_csrf=post(general_path,general,good_general,csrf=False);assert invalid_csrf.status_code==403 and not Answer.objects.filter(survey_session_id=sid).exists()
                print('PASS route isolation, seven required fields, production session/CSRF cookies and missing-token rejection',flush=True)
                bad=good_general.copy();bad.pop(next(iter(bad)));returned=rejected(general_path,general,bad,'general missing field',0)
                response=post(general_path,returned,good_general);map_page=parse(response)
                assert response.get('X-Mapsurvey-Draft-Saved')==scope(general)[2]
                assert map_page.section.get('data-layout')=='map' and scope(map_page)[:2]==scope(general)[:2] and scope(map_page)[2]!=scope(general)[2]
                assert Answer.objects.filter(survey_session_id=sid).count()==7
                # Re-enter the actual production URL; same isolated session/step.
                response=get(root,follow=True);fresh=parse(response);remember_cookie();assert scope(fresh)==scope(map_page)
                map_path=response.wsgi_request.path
                assert len(fresh.geo)==1 and fresh.geo[0][1];name=fresh.geo[0][0]
                forms=json.loads(fresh.scripts['sq-forms-data']);assert set(forms)=={name}
                card=Parsed(forms[name]);assert len(card.card_names)==14 and card.required==card.card_names
                child=card.data();texts=[k for k in child if card.controls[k][0]=='text'];multis=[k for k in child if card.controls[k][0]=='checkbox'];assert texts and multis
                props={k:[v] for k,v in child.items()};props['question_id']=name
                def wire(properties):
                    f={'type':'Feature','geometry':{'type':'Point','coordinates':[0.0,0.0]},'properties':properties}
                    return {name:json.dumps(f,ensure_ascii=False).replace('|',r'\u007c')+'|'}
                returned=rejected(map_path,fresh,{},'no point',7)
                bad=copy.deepcopy(props);bad.pop(next(iter(child)));returned=rejected(map_path,returned,wire(bad),'point child missing',7)
                bad=copy.deepcopy(props);bad[texts[0]]=['   '];returned=rejected(map_path,returned,wire(bad),'point whitespace',7)
                bad=copy.deepcopy(props);bad[multis[0]]=[];returned=rejected(map_path,returned,wire(bad),'point empty multiselect',7)
                response=post(map_path,returned,wire(props))
                assert response.get('X-Mapsurvey-Draft-Saved')==scope(fresh)[2] and response.get('HX-Redirect')
                target=urllib.parse.urlsplit(response['HX-Redirect']);assert not target.netloc or target.netloc==host
                assert target.path==root+'thanks/','Unexpected final path'
                thanks=parse(get(target.path));remember_cookie();assert thanks.completed_scope==scope(fresh)[1]
                s=SurveySession.objects.get(pk=sid,survey=prod);rows=Answer.objects.filter(survey_session=s)
                assert s.end_datetime is not None and s.required_complete and not s.required_missing
                assert rows.count()==22 and rows.filter(point__isnull=False).count()==1 and rows.filter(parent_answer_id__isnull=False).count()==14
                print('PASS actual Django production completion: one synthetic point, 22 answer rows, required_complete=True; rolling back',flush=True)
            finally:
                transaction.set_rollback(True)
    finally:
        # Never purge a row; the outer transaction must make it disappear.
        if sid is not None:
            assert not SurveySession.objects.filter(pk=sid).exists()
            assert not Answer.objects.filter(survey_session_id=sid).exists()
            assert not SurveyEvent.objects.filter(session_id=sid).exists()
            assert not Upload.objects.filter(session_id=sid).exists()
        for key in prod_session_keys:assert not Session.objects.filter(session_key=key).exists()
        after=(SurveySession.objects.filter(survey=prod).count(),Answer.objects.filter(survey_session__survey=prod).count())
        print('PASS synthetic transaction rollback; no synthetic session/answers/events/uploads/session cookie persisted.',flush=True)
        print('Production session/answer counts unchanged:',before==after,'(concurrent real traffic can change these independently).',flush=True)

if __name__=='__main__':main()
