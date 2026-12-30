#!/usr/bin/env python3
"""Read-only, repeatable private export of explicitly saved complete places.
Compatible v1 point/session arrays, plus session_status keyed by string session ID.
No respondent identifiers other than internal research session/place IDs.
Compressed stdout only; never publish the output.
"""
import os,sys,json,zlib,collections
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
import django
django.setup()
from django.db import transaction,connection
from django.utils import timezone
from survey.models import SurveyHeader,SurveySession,Answer
from survey.pilot_required import valid_value
from survey import export as ex
uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
assert uid=='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
def stored_valid(q,rows):
    if len(rows)!=1:return False
    a=rows[0]
    vals=[str(v) for v in (a.selected_choices or [])] if q.input_type in ('choice','multichoice','rating') else [a.text or '']
    return valid_value(q,vals)
def value(q,rows):
    if len(rows)!=1:return None
    v=ex._answer_cell(q,rows)
    return None if v is ex.EXPORT_NO_COLUMN else v
def ts(t):return t.isoformat() if t else None
with transaction.atomic():
    with connection.cursor() as cur:cur.execute('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published')
    g=list(prod.surveysection_set.get(name='general').questions())
    point=next(q for q in prod.geo_questions() if q.input_type=='point')
    sub=list(point.subQuestions())
    assert len(g)==7 and len(sub)==14 and all(q.required for q in g+sub)
    result={'exported_at':timezone.now().isoformat(),'general':[q.name for q in g],'card':[q.name for q in sub],'sessions':[],'points':[],'session_status':{},'excluded':{}}
    excluded=collections.Counter()
    for s in SurveySession.objects.filter(survey=prod,is_deleted=False).order_by('id'):
        own='researcher-pilot' in (s.tags or [])
        checkpoint=any(isinstance(t,str) and t.startswith('nir-point-checkpoint:') for t in (s.tags or []))
        pts=Answer.objects.filter(survey_session=s,question=point,point__isnull=False).order_by('id')
        if not pts.exists():excluded['sessions_without_points']+=1;continue
        gen=collections.defaultdict(list)
        for a in Answer.objects.filter(survey_session=s,question__in=g,parent_answer_id__isnull=True):gen[a.question_id].append(a)
        if not own and not all(stored_valid(q,gen[q.id]) for q in g):
            excluded['sessions_without_valid_general']+=1;continue
        if not own and not (s.end_datetime or checkpoint or s.required_complete):
            excluded['sessions_without_confirmed_or_legacy_complete']+=1;continue
        source='researcher' if own else 'external'
        status='researcher_pilot' if own else 'submitted' if s.end_datetime else 'saved_checkpoint' if checkpoint else 'legacy_saved_unconfirmed'
        accepted=[]
        for p in pts:
            child=collections.defaultdict(list)
            for a in Answer.objects.filter(survey_session=s,parent_answer_id=p):child[a.question_id].append(a)
            if not own and not all(stored_valid(q,child[q.id]) for q in sub):
                excluded['incomplete_external_places']+=1;continue
            accepted.append([s.id,p.id,p.point.x,p.point.y,[value(q,child[q.id]) for q in sub]])
        if not accepted:excluded['sessions_without_accepted_places']+=1;continue
        result['sessions'].append([s.id,source,bool(s.required_complete),ts(s.start_datetime),ts(s.end_datetime),len(accepted),[value(q,gen[q.id]) for q in g]])
        result['points'].extend(accepted)
        result['session_status'][str(s.id)]=status
    result['excluded']=dict(excluded)
    assert sum(s[5] for s in result['sessions'])==len(result['points'])
    assert len(result['session_status'])==len(result['sessions'])
    raw=json.dumps(result,ensure_ascii=False,separators=(',',':'),default=str).encode('utf-8')
    sys.stdout.buffer.write(zlib.compress(raw,9))
