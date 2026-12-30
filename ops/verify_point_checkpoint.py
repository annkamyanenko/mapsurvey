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


def main():
    import collections
    from uuid import uuid4
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--host',required=True);a=p.parse_args()
    host=a.host;parsed=urllib.parse.urlsplit('//'+host)
    assert parsed.netloc==host and parsed.hostname and not parsed.username and not parsed.password and not parsed.path and host not in ('*','')
    uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published');assert production_enabled(prod)
    root='/surveys/'+uid+'/';absolute='https://'+host
    # Only use rollback-only synthetic sessions and verify their IDs do not persist.
    synthetic_ids=set();cookie_keys=set()
    def client():
        return Client(enforce_csrf_checks=True)
    c=client()
    def remember(c):
        k=c.cookies.get('__Host-ms_prod_session')
        if k and k.value:cookie_keys.add(k.value)
    def get(c,path,follow=False,marker='1'):
        r=c.get(path,follow=follow,secure=True,HTTP_HOST=host,HTTP_X_FORWARDED_PROTO='https',HTTP_X_MAPSURVEY_PRODUCTION=marker)
        remember(c);return r
    def post(c,page,fields,*,csrf=True,scope=True):
        target=urllib.parse.urlsplit(page.form['hx-post'])
        assert not target.netloc and target.path.startswith(root)
        data=dict(fields)
        if csrf:data['csrfmiddlewaretoken']=page.csrf
        if scope is True and page.draft_scope_input:data['_ms_draft_scope']=page.draft_scope_input
        elif isinstance(scope,str):data['_ms_draft_scope']=scope
        r=c.post(target.path,data=data,secure=True,HTTP_HOST=host,HTTP_X_FORWARDED_PROTO='https',HTTP_X_MAPSURVEY_PRODUCTION='1',HTTP_ORIGIN=absolute,HTTP_REFERER=absolute+target.path)
        remember(c);return r
    def parse(r):
        assert r.status_code==200,('Unexpected render HTTP status',r.status_code)
        return Parsed(r.content.decode('utf-8'))
    def rev(page):return page.section.get('data-point-checkpoint-revision')
    def start(c):
        general=parse(get(c,root,follow=True));sid=int(general.section['data-session-id']);synthetic_ids.add(sid)
        assert not rev(general) and len(general.card_names)==7
        r=post(c,general,general.data());assert r.status_code in (301,302,303)
        map_page=parse(get(c,root,follow=True))
        assert map_page.section['data-layout']=='map' and len(rev(map_page))==64 and map_page.section.get('data-point-checkpoint-used')=='0'
        assert len(map_page.geo)==1 and map_page.geo[0][1]
        q=map_page.geo[0][0]
        card=Parsed(json.loads(map_page.scripts['sq-forms-data'])[q])
        assert len(card.card_names)==14 and card.required==card.card_names
        props={k:[v] for k,v in card.data().items()};props['question_id']=q
        text=next(k for k in card.card_names if card.controls[k][0]=='text')
        feature={'type':'Feature','geometry':{'type':'Point','coordinates':[55.123456789012,51.754321123456]},'properties':props}
        feature['properties'][text]=['SMOKE_TEST_DO_NOT_USE Unicode | ё']
        return sid,map_page,q,feature,text
    def wire(features):
        return ''.join(json.dumps(f,ensure_ascii=False).replace('|',r'\u007c')+'|' for f in features)
    def checkpoint(c,page,q,features,*,revision=None,op=None,action='save',csrf=True,scope=True):
        fields={q:wire(features),'_ms_point_checkpoint':action,'_ms_point_revision':revision or rev(page),'_ms_point_operation':op or uuid4().hex}
        return post(c,page,fields,csrf=csrf,scope=scope)
    def accepted(r,n):
        assert r.status_code==200,('checkpoint expected 200',r.status_code)
        j=r.json();assert j['saved'] is True and j['count']==n and len(j['revision'])==64
        assert 'no-store' in r.get('Cache-Control','')
        return j['revision']
    def points(sid):
        return list(Answer.objects.filter(survey_session_id=sid,point__isnull=False).order_by('pk').values_list('pk',flat=True))
    def state(sid):
        return SurveySession.objects.get(pk=sid)
    def rows(sid):
        return Answer.objects.filter(survey_session_id=sid)
    def check(sid,n,finished=False):
        assert len(points(sid))==n and rows(sid).count()==7+n*15
        s=state(sid)
        assert bool(s.end_datetime)==finished and s.required_complete==bool(n)
        assert not SurveyEvent.objects.filter(session_id=sid,event_type='survey_complete').exists() if not finished else SurveyEvent.objects.filter(session_id=sid,event_type='survey_complete').count()==1
        for pk in points(sid):assert rows(sid).filter(parent_answer_id=pk).count()==14
        return s
    def fail(r,code,sid,n):
        assert r.status_code==code,('expected rejection',code,r.status_code)
        check(sid,n)
    try:
        with transaction.atomic():
            try:
                sid,page,q,first,txt=start(c)
                check(sid,0)
                bad=copy.deepcopy(first);bad['properties'][txt]=['   ']
                fail(checkpoint(c,page,q,[bad]),400,sid,0)
                fail(checkpoint(c,page,q,[first],csrf=False),403,sid,0)
                fail(checkpoint(c,page,q,[first],scope=False),409,sid,0)
                fail(checkpoint(c,page,q,[first],scope='foreign-scope'),409,sid,0)
                # Cross-session replay with another browser cannot access this session.
                fail(checkpoint(client(),page,q,[first]),403,sid,0)
                # Preserve a pre-existing arbitrary research tag while adding private receipt.
                SurveySession.objects.filter(pk=sid).update(tags=['synthetic-other-tag'])
                op=uuid4().hex;r1=accepted(checkpoint(c,page,q,[first],op=op),1)
                s=check(sid,1);saved=points(sid);assert 'synthetic-other-tag' in s.tags and any(t.startswith('nir-point-checkpoint:'+op+':') for t in s.tags)
                assert rows(sid).filter(text='SMOKE_TEST_DO_NOT_USE Unicode | ё').exists()
                repeat=checkpoint(c,page,q,[first],op=op)
                assert accepted(repeat,1)==r1 and points(sid)==saved
                assert not get(c,root+'thanks/').status_code==200 and state(sid).end_datetime is None
                second=copy.deepcopy(first)
                # Exact coordinates and exact answers intentionally repeated: keep two DB point rows.
                r2=accepted(checkpoint(c,page,q,[first,second],revision=r1),2)
                check(sid,2);both=points(sid)
                assert both[0]==saved[0] and both[0]!=both[1]
                # Reload restores both native rows with exact precision, no receipt token leak.
                reopened=parse(get(c,root,follow=True))
                assert rev(reopened)==r2 and reopened.section.get('data-point-checkpoint-used')=='1'
                geo=json.loads(reopened.scripts['geo-answers-data'])[q]
                assert len(geo)==2 and geo[0]['geometry']['coordinates']==first['geometry']['coordinates']
                assert not any(t in reopened.source for t in state(sid).tags if t.startswith('nir-point-checkpoint:'))
                # A stale tab, incomplete next card, old no-revision final and a wrong replay
                # may never replace the already stored complete cards.
                fail(checkpoint(c,page,q,[first,bad],revision=r2),400,sid,2)
                fail(checkpoint(c,page,q,[first],revision=r1),409,sid,2)
                fail(post(c,page,{q:wire([first])}),409,sid,2)
                fail(post(c,page,{q:wire([first]),'_ms_point_revision':r1}),409,sid,2)
                assert points(sid)==both
                # Explicit edit changes only one card; other unchanged row remains.
                changed=copy.deepcopy(second);changed['properties'][txt]=['SMOKE_TEST_DO_NOT_USE changed']
                r3=accepted(checkpoint(c,page,q,[first,changed],revision=r2),2)
                check(sid,2);edited=points(sid);assert both[0] in edited and both[1] not in edited
                # Delete last after first removing a distinct card; preserve remaining row and general.
                r4=accepted(checkpoint(c,page,q,[first],revision=r3,action='delete'),1)
                check(sid,1);assert points(sid)==saved
                r5=accepted(checkpoint(c,page,q,[],revision=r4,action='delete'),0)
                check(sid,0)
                fail(checkpoint(c,page,q,[first],revision=r4),409,sid,0)
                r6=accepted(checkpoint(c,page,q,[first,changed],revision=r5),2)
                final_rows=points(sid)
                # Final reconciles identical snapshot once, retains point IDs, sets end marker.
                final=post(c,page,{q:wire([first,changed]),'_ms_point_revision':r6})
                assert final.status_code in (301,302,303) and '/thanks' in final['Location'],final.status_code
                check(sid,2,True);assert points(sid)==final_rows
                # Lost final response can replay safely; checkpoint after final cannot mutate.
                replay=post(c,page,{q:wire([first,changed]),'_ms_point_revision':r6})
                assert replay.status_code in (301,302,303)
                check(sid,2,True);assert points(sid)==final_rows
                assert checkpoint(c,page,q,[first],revision=r6).status_code==409
                assert points(sid)==final_rows
                print('PASS explicit checkpoint saves native 14-child cards before finish; same payload replay, precise reload, same-coordinate duplicates, edit/delete, stale/old tab rejection, stable point IDs, final replay.',flush=True)
                # A predeployment page that never used a checkpoint is still compatible.
                c2=client();legacy,old,q2,f2,_=start(c2)
                r=post(c2,old,{q2:wire([f2])});assert r.status_code in (301,302,303)
                check(legacy,1,True);assert not any(t.startswith('nir-point-checkpoint:') for t in state(legacy).tags)
                print('PASS legacy uncheckpointed browser still completes normally.',flush=True)
            finally:
                transaction.set_rollback(True)
    finally:
        assert not SurveySession.objects.filter(pk__in=synthetic_ids).exists()
        assert not Answer.objects.filter(survey_session_id__in=synthetic_ids).exists()
        assert not SurveyEvent.objects.filter(session_id__in=synthetic_ids).exists()
        assert not Session.objects.filter(session_key__in=cookie_keys).exists()
        print('PASS every synthetic session, answer, event and cookie rolled back; no real records touched.',flush=True)
if __name__=='__main__':main()
