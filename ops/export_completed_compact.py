#!/usr/bin/env python3
"""Read-only export of completed geo-survey responses, no login or respondent identity.
Outputs compact compressed JSON to stdout; callers must store in a private path.
"""
import os, sys, json, zlib, datetime
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
import django
django.setup()
from django.db import transaction, connection
from django.utils import timezone
from survey.models import SurveyHeader, SurveySession, Answer
from survey import export as ex
uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
assert uid=='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
with transaction.atomic():
    with connection.cursor() as cur: cur.execute('SET TRANSACTION READ ONLY')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published')
    g=list(prod.surveysection_set.get(name='general').questions())
    point=prod.geo_questions().get(input_type='point') if hasattr(prod.geo_questions(),'get') else next(q for q in prod.geo_questions() if q.input_type=='point')
    sub=list(point.subQuestions())
    assert len(g)==7 and len(sub)==14
    def value(q,rows):
        if not rows:return None
        v=ex._answer_cell(q,rows)
        return None if v is ex.EXPORT_NO_COLUMN else v
    def ts(t):return t.isoformat() if t else None
    result={'exported_at':timezone.now().isoformat(),'general':[q.name for q in g],'card':[q.name for q in sub],'sessions':[],'points':[]}
    for s in SurveySession.objects.filter(survey=prod,is_deleted=False).order_by('id'):
        own='researcher-pilot' in (s.tags or [])
        if not (own or s.required_complete):continue
        pts=list(Answer.objects.filter(survey_session=s,question=point,point__isnull=False).order_by('id'))
        if not pts:continue
        gen={a.question_id:a for a in Answer.objects.filter(survey_session=s,question__in=g,parent_answer_id__isnull=True)}
        source='researcher' if own else 'external'
        result['sessions'].append([s.id,source,bool(s.required_complete),ts(s.start_datetime),ts(s.end_datetime),len(pts),[value(q,[gen[q.id]] if q.id in gen else []) for q in g]])
        for p in pts:
            child={a.question_id:a for a in Answer.objects.filter(survey_session=s,parent_answer_id=p)}
            result['points'].append([s.id,p.id,p.point.x,p.point.y,[value(q,[child[q.id]] if q.id in child else []) for q in sub]])
    assert len(result['sessions'])>0
    assert sum(s[5] for s in result['sessions'])==len(result['points'])
    raw=json.dumps(result,ensure_ascii=False,separators=(',',':'),default=str).encode('utf-8')
    sys.stdout.buffer.write(zlib.compress(raw,9))
