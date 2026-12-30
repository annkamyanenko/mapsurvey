#!/usr/bin/env python3
"""Read-only anonymous aggregate health/counts. Does not read coordinates, free text, demographics or IDs into output."""
import os,collections
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
import django
django.setup()
from django.db import transaction,connection
from django.db.models import Count,Q
from django.utils import timezone
from survey.models import SurveyHeader,SurveySession,Answer
uid=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
assert uid=='1832cec5-29dd-4af8-8b6c-9b4e5c132765'
with transaction.atomic():
    with connection.cursor() as c:c.execute('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY')
    prod=SurveyHeader.objects.get(uuid=uid,is_canonical=True,status='published')
    point=next(q for q in prod.geo_questions() if q.input_type=='point')
    counts=dict(Answer.objects.filter(survey_session__survey=prod,survey_session__is_deleted=False,question=point,point__isnull=False).values_list('survey_session_id').annotate(n=Count('pk')).values_list('survey_session_id','n'))
    sess=collections.Counter();places=collections.Counter()
    for pk,complete,end,tags in SurveySession.objects.filter(survey=prod,is_deleted=False).values_list('pk','required_complete','end_datetime','tags'):
        n=counts.get(pk,0);tags=tags or []
        if 'researcher-pilot' in tags:status='researcher_pilot'
        elif not n:status='without_places'
        elif end is not None and complete:status='submitted'
        elif any(isinstance(t,str) and t.startswith('nir-point-checkpoint:') for t in tags) and complete:status='saved_checkpoint'
        elif complete:status='legacy_saved_unconfirmed'
        else:status='incomplete_not_exportable'
        sess[status]+=1;places[status]+=n
    print('Snapshot',timezone.now().isoformat())
    for k in ('submitted','saved_checkpoint','legacy_saved_unconfirmed','researcher_pilot','without_places','incomplete_not_exportable'):
        print(k,'sessions',sess[k],'places',places[k])
