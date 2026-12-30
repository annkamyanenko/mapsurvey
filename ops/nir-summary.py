"""Private aggregate only; no individual answers or coordinates printed, read-only snapshot."""
import os, json, collections, hashlib
from pathlib import Path
from datetime import datetime
from zoneinfo import ZoneInfo
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
import django
django.setup()
from django.db import transaction, connection
from django.contrib.gis.geos import GEOSGeometry, Point
from survey.models import SurveyHeader, SurveySession, Answer
from survey import export as ex
uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
assert uid=='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
boundary=Path('survey/assets/data/respondent_research_boundary.geojson').read_bytes()
assert hashlib.sha256(boundary).hexdigest()=='5cc919d469f46f10a7e5e51251eb56726650cb2f870904ebf1e6f44b559b8deb'
data=json.loads(boundary);geom=GEOSGeometry(json.dumps(data['features'][0]['geometry']),srid=4326);assert geom.valid
with transaction.atomic():
    with connection.cursor() as cur:cur.execute('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published')
    point=next(q for q in prod.geo_questions() if q.input_type=='point')
    subs=list(point.subQuestions());assert len(subs)==14
    val=next(q for q in subs if q.name.startswith('Что делает это место значимым для вас?'))
    types=next(q for q in subs if q.name.startswith('Какой пространственный характер'))
    value_names=[(c['code'],val.get_choice_name(c['code'],'ru')) for c in val.choices]
    type_names=[(c['code'],types.get_choice_name(c['code'],'ru')) for c in types.choices]
    # ASCII short identifiers for console, fixed schema names verified.
    keys=['aesthetic','heritage','nature_learning','spiritual','inspiration','biodiversity','nature','social','recreation']
    prefixes=['Эстетическая ценность','Культурное наследие','Познание природы','Духовная ценность','Вдохновение','Биоразнообразие','Природная значимость','Социальные связи','Рекреация']
    vmap={label:next(k for k,p in zip(keys,prefixes) if label.startswith(p)) for _,label in value_names}
    ss=collections.Counter();ps=collections.Counter();inside=collections.Counter();vs=collections.Counter();vss=collections.defaultdict(set)
    type_counts=collections.Counter()
    for s in SurveySession.objects.filter(survey=prod,is_deleted=False):
        own='researcher-pilot' in (s.tags or [])
        pts=list(Answer.objects.filter(survey_session=s,question=point,point__isnull=False))
        complete=bool(s.required_complete)
        group='own' if own else 'external' if complete else 'unfinished'
        ss[group]+=1
        if complete and s.end_datetime:ss[group+'_confirmed']+=1
        if not pts:continue
        ss[group+'_with_places']+=1
        ps[group]+=len(pts)
        for p in pts:
            pt=p.point.clone()
            if pt.srid and pt.srid!=4326:pt.transform(4326)
            if geom.covers(pt):inside[group]+=1
            if group!='external':continue
            children=list(Answer.objects.filter(parent_answer_id=p,question__in=[val,types]))
            rv=ex._answer_cell(val,[a for a in children if a.question_id==val.id])
            if rv:
                selections=rv if isinstance(rv,list) else rv.split('; ')
                for lab in set(selections):
                    k=vmap[lab.strip()]
                    vs[k]+=1;vss[k].add(s.id)
            rt=ex._answer_cell(types,[a for a in children if a.question_id==types.id])
            for i,(_,label) in enumerate(type_names):
                if rt==label:type_counts[str(i+1)]+=1
    print('SNAPSHOT',datetime.now(ZoneInfo('Europe/Moscow')).isoformat())
    for g in ('external','own','unfinished'):
        print(g, 'sessions',ss[g], 'confirmed',ss[g+'_confirmed'],'with_places',ss[g+'_with_places'],'places',ps[g],'inside_web_boundary',inside[g])
    print('External values (points / sessions):')
    for k in sorted(keys,key=lambda k:(-vs[k],k)):print(k,vs[k],len(vss[k]))
    print('External spatial type counts in questionnaire order:',dict(type_counts))
