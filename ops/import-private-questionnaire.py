#!/usr/bin/env python3
"""Import generic questionnaire payload from private stdin, no secret or research text embedded.
Run inside Mapsurvey source with its configured Django environment and owner role.
The caller must authorize unlisted publication for a limited phone pilot.
"""
import sys, os, json, zlib, hashlib, re, html
from pathlib import Path
import django
os.environ.setdefault("DJANGO_SETTINGS_MODULE","mapsurvey.settings")
django.setup()
from django.db import transaction
from django.contrib.gis.geos import Point
from django.contrib.auth.models import User
from survey.models import Organization, Membership, SurveyHeader, SurveySection, Question, QuestionGroup, MapStyle, MapStyleVersion
from survey.basemaps import resolve, pin_latest

# Input can be exact UTF-8 JSON, or lowercase zlib hex. SHA256 always checks decoded bytes.
def load_payload(data, expected_sha):
    if len(data)>100000: raise ValueError('payload too large')
    raw=data.strip() if data.lstrip().startswith(b'{') else zlib.decompress(bytes.fromhex(data.decode().strip()))
    if len(raw)>100000 or hashlib.sha256(raw).hexdigest()!=expected_sha: raise ValueError('private payload SHA256 mismatch')
    p=json.loads(raw); assert p['schema']==1
    assert re.fullmatch(r'[a-z0-9-]{1,45}',p['name'])
    assert len(p['general'])==7 and all(q['required'] for q in p['general'])
    assert len(p['groups'])>=1 and all(not q['required'] for g in p['groups'] for q in g['questions'])
    assert isinstance(p['point_required'],bool)
    for q in p['general']+[q for g in p['groups'] for q in g['questions']]:
        assert q['type'] in {'text','choice','multichoice','rating'}
        assert 0<len(q['text'])<=512
        assert isinstance(q['options'],list) and (q['type']=='text' or len(q['options'])>0)
        assert q.get('style','default') in {'default','dropdown','scale_strip'}
    return p

@transaction.atomic
def create(p, username, org_slug, payload_hash):
    user=User.objects.get(username=username,is_active=True)
    org=Organization.objects.get(slug=org_slug)
    assert Membership.objects.filter(user=user,organization=org,role='owner').exists(), 'Owner membership required'
    existing=SurveyHeader.objects.filter(organization=org,name=p['name'],is_canonical=True).first()
    if existing:
        print('EXISTS (unchanged; no overwrite) /surveys/'+str(existing.uuid)+'/'); return existing
    style=MapStyle.objects.create(organization=org,created_by=user,name='OpenStreetMap (pilot)')
    version=MapStyleVersion.objects.create(style=style,created_by=user,number=1,provider=MapStyleVersion.XYZ,status=MapStyleVersion.READY,tile_url='https://tile.openstreetmap.org/{z}/{x}/{y}.png',attribution='&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors',max_zoom=19)
    assert resolve(style.basemap_key,org).provider=='xyz'
    h=SurveyHeader.objects.create(organization=org,created_by=user,name=p['name'],status='published',visibility='private',available_languages=['ru'],start_map_postion=Point(*p['center'],srid=4326),start_map_zoom=p['zoom'],use_geolocation=False,basemaps=[style.basemap_key],default_basemap=style.basemap_key)
    intro='<h2>'+html.escape(p['title'])+'</h2><p>'+html.escape(p['subtitle'])+'</p>'
    s1=SurveySection.objects.create(survey_header=h,name='general',title=p['general_title'],subheading=intro,code='GENERAL',is_head=True,layout='form')
    s2=SurveySection.objects.create(survey_header=h,name='places',title=p['map_title'],subheading=html.escape(p['map_description']),code='PLACES',prev_section=s1,layout='map')
    s1.next_section=s2;s1.save(update_fields=['next_section'])
    def question(section,q,order,code,parent=None,group=None):
        kw={'survey_section':section,'name':q['text'],'input_type':q['type'],'order_number':order,'code':code,'required':q['required'],'display_style':q.get('style','default')}
        if q['options']:kw['choices']=[{'code':i+1,'name':v} for i,v in enumerate(q['options'])]
        if parent:kw['parent_question_id']=parent
        if group:kw['group']=group
        return Question.objects.create(**kw)
    for i,q in enumerate(p['general'],1):question(s1,q,i,f'G{i:02d}')
    point=Question.objects.create(survey_section=s2,name=p['map_prompt'],input_type='point',code='PLACE',order_number=1,required=p['point_required'],tap_to_place=True,validation_settings={})
    order=1;num=1
    for i,g in enumerate(p['groups']):
        group=None
        if g['title']:
            group=QuestionGroup.objects.create(survey_section=s2,parent_question=point,code=f'PG{i:02d}',title=g['title'],description=html.escape(g['description']),display_style='plain',order_number=order);order+=1
        for q in g['questions']:
            question(s2,q,order,f'P{num:02d}',parent=point,group=group);order+=1;num+=1
    pin_latest(h);h.save(update_fields=['basemap_pins'])
    assert Question.objects.filter(survey_section=s1,required=True).count()==7
    assert point.subQuestions().count()==sum(len(g['questions']) for g in p['groups'])
    print('CREATED UNLISTED PILOT /surveys/'+str(h.uuid)+'/')
    print('owner editor /editor/surveys/'+str(h.uuid)+'/; payload sha256='+payload_hash)
    return h

if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser();parser.add_argument('--sha256',required=True);parser.add_argument('--owner',required=True);parser.add_argument('--workspace',required=True)
    args=parser.parse_args();p=load_payload(sys.stdin.buffer.read(),args.sha256)
    create(p,args.owner,args.workspace,args.sha256)
