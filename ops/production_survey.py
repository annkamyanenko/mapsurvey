#!/usr/bin/env python3
"""Local maintenance: independent production copy of configured mandatory pilot.
No UUID, source session ID, survey wording/options or credentials in this file.
Default dry-run. Prepare makes a DRAFT. Publish uses separately configured UUID.
Optional explicit researcher-pilot import runs separately after owner selection.
Run from Mapsurvey source with its normal private app.env. Back up DB first.
"""
import argparse
import copy
import fcntl
import json
import os
import secrets
import tempfile
from pathlib import Path
import django
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
django.setup()
from django.db import transaction
from django.utils import timezone
from django.utils.html import strip_tags
from data.models import DatasetLink
from reports.models import Report
from survey import basemaps
from survey.cloning import clone_survey, plain_field_values
from survey.models import (Answer, Question, QuestionGroup, SurveyHeader,
    SurveySession, SurveyCollaborator, SurveyEvent, SurveyMapLayer, Upload)
from survey.services.context import Actor
from survey.services.publishing import transition
from survey.pilot_scope import pilot_enabled, production_enabled
from survey.pilot_required import valid_value
from survey.required_state import refresh

NOTICE = ('<p><strong>Об участии</strong></p><p>Участие добровольное. '
          'Имя и точный адрес проживания не запрашиваются. Ответы используются '
          'в научном исследовании. '
          'Вы можете прекратить заполнение в любой момент. Ответы раздела '
          'сохраняются при переходе к следующему шагу.</p>')

def tree(survey):
    sections=list(survey.surveysection_set.select_related('prev_section','next_section').order_by('code'))
    qs=list(Question.objects.filter(survey_section__survey_header=survey).select_related('survey_section','parent_question_id','group').order_by('code'))
    groups=list(QuestionGroup.objects.filter(survey_section__survey_header=survey).select_related('survey_section','parent_question').order_by('code'))
    return sections,qs,groups

def schema(survey):
    sections,qs,groups=tree(survey)
    return ([ (s.code,s.name,s.title,s.subheading,s.layout,s.is_head,s.prev_section.code if s.prev_section else None,s.next_section.code if s.next_section else None) for s in sections],
      [(q.code,q.survey_section.code,q.parent_question_id.code if q.parent_question_id else None,q.group.code if q.group else None,
        q.name,q.subtext,q.input_type,q.choices,q.required,q.order_number,q.display_style,q.validation_settings,q.tap_to_place,q.visibility_rule,q.audience) for q in qs],
      [(g.code,g.survey_section.code,g.parent_question.code if g.parent_question else None,g.title,g.description,g.order_number,g.display_style,g.visibility_rule,g.audience) for g in groups])

def notice_present(survey):
    first=survey.surveysection_set.get(is_head=True)
    text=strip_tags(first.get_translated_subheading('ru') or '').lower()
    return all(k in text for k in ('добровол','исследован','ответ','прекрат'))

def assert_structure(survey):
    sections,qs,groups=tree(survey)
    assert len(sections)==2 and {s.layout for s in sections}=={'form','map'} and sum(s.is_head for s in sections)==1
    assert survey.available_languages==['ru'], 'Unexpected languages; verify consent translation'
    first=next(s for s in sections if s.is_head)
    assert first.get_translated_subheading('ru')==first.subheading, 'Translated intro overrides base text; review before launch'
    assert len(qs)==22 and len({q.code for q in qs})==22 and all(q.required for q in qs)
    point=next(q for q in qs if q.input_type=='point')
    assert point.validation_settings.get('min_features')==1 and not point.validation_settings.get('max_features')
    assert len([q for q in qs if q.parent_question_id_id==point.pk])==14
    assert len([q for q in qs if q.parent_question_id_id is None and q.input_type=='choice'])==7
    assert not any(q.visibility_rule or q.audience!='everyone' or q.layer_id for q in qs)
    assert not any(g.visibility_rule or g.audience!='everyone' for g in groups)
    assert not any(s.visibility_rule or s.audience!='everyone' for s in sections)
    # Refuse any additional response-derived overlay or dataset link; cloning
    # those could expose pilot observations even though Answer rows aren't copied.
    assert not SurveyMapLayer.objects.filter(survey=survey).exists(), 'Unexpected overlay; review before clone'
    assert not DatasetLink.objects.filter(survey=survey).exists(), 'Unexpected dataset link; review before clone'
    assert not survey.cover_image and not any(q.image for q in qs), 'Unexpected media; review before clone'
    return sections,qs,groups

def assert_clone(preview,prod):
    assert prod.pk!=preview.pk and prod.is_canonical and not prod.canonical_survey_id and not prod.published_version_id
    assert prod.organization_id==preview.organization_id and prod.created_by_id==preview.created_by_id
    assert prod.visibility=='private' and not prod.has_password() and prod.redirect_url=='#'
    assert prod.basemaps==preview.basemaps and prod.default_basemap==preview.default_basemap
    assert prod.start_map_postion==preview.start_map_postion and prod.start_map_zoom==preview.start_map_zoom
    assert prod.available_languages==preview.available_languages and prod.thanks_html==preview.thanks_html
    assert_structure(prod)
    a,b,c=schema(preview); x,y,z=schema(prod)
    assert b==y and c==z, 'Question / choices / groups differ'
    # Only allowed section text change: appended neutral participation notice.
    for old,new in zip(a,x):
        expected=(old[3] or '')+NOTICE if old[5] and not notice_present(preview) else old[3]
        assert old[:3]==new[:3] and old[4:]==new[4:] and new[3]==expected, 'Section mismatch'
    assert notice_present(prod), 'Participation notice missing'
    assert not Report.objects.filter(survey=prod,is_published=True).exists(), 'Unexpected public report'

def counts(survey):
    return (SurveySession.objects.filter(survey=survey).count(),Answer.objects.filter(survey_session__survey=survey).count())

def old_snapshot(preview):
    family=SurveyHeader.objects.filter(pk=preview.pk) | SurveyHeader.objects.filter(canonical_survey=preview)
    return (list(SurveySession.objects.filter(survey__in=family).order_by('pk').values_list('pk','survey_id')),list(Answer.objects.filter(survey_session__survey__in=family).order_by('pk').values_list('pk','survey_session_id','question_id')))

def private_save(path,data):
    path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(prefix='.pilot-manifest-',dir=path.parent)
    try:
        os.fchmod(fd,0o600)
        with os.fdopen(fd,'w') as f:json.dump(data,f,indent=2);f.flush();os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp):os.unlink(tmp)


def answer_values(a):
    return dict(selected_choices=copy.deepcopy(a.selected_choices),allocation=copy.deepcopy(a.allocation),numeric=a.numeric,text=a.text,yn=a.yn,point=a.point.clone() if a.point else None,line=a.line.clone() if a.line else None,polygon=a.polygon.clone() if a.polygon else None,multipoint=a.multipoint.clone() if a.multipoint else None,hidden=a.hidden)

def import_plan(preview,prod,sid,rows_expected,points_expected):
    old=SurveySession.objects.select_related('survey').get(pk=sid,is_deleted=False,end_datetime__isnull=False)
    assert old.survey_id==preview.pk or old.survey.canonical_survey_id==preview.pk,'Source is not selected preview family'
    old_rows=list(Answer.objects.filter(survey_session=old).select_related('question','question__parent_question_id').order_by('pk'))
    target={q.code:q for q in Question.objects.filter(survey_section__survey_header=prod).select_related('parent_question_id')}
    assert len(old_rows)==rows_expected and sum(a.point is not None for a in old_rows)==points_expected,'Unexpected source row/point count'
    assert points_expected>=1 and rows_expected==7+points_expected*15,'Source row shape not exactly as verified'
    by_parent={}; tops=[]; incomplete=set()
    for a in old_rows:
        q=target.get(a.question.code); assert q is not None
        assert (a.question.name,a.question.input_type,a.question.choices)==(q.name,q.input_type,q.choices),'Question/choice mapping differs'
        assert (a.question.parent_question_id.code if a.question.parent_question_id else None)==(q.parent_question_id.code if q.parent_question_id else None),'Parent question mismatch'
        assert not a.upload_id and not a.layer_object_id and not a.hidden and a.line is None and a.polygon is None and a.multipoint is None,'Unsupported answer feature'
        assert 'SMOKE_TEST_DO_NOT_USE' not in (a.text or '').upper() and 'ТЕСТ:' not in (a.text or '').upper(),'Known synthetic marker; refusing to import'
        if a.parent_answer_id_id:by_parent.setdefault(a.parent_answer_id_id,[]).append(a)
        else:tops.append(a)
        if q.input_type!='point':
            if q.input_type in ('choice','multichoice','rating'):
                v=[str(c) for c in (a.selected_choices or [])]
            else:v=[a.text or '']
            if not valid_value(q,v):
                # Preserve legitimate old optional blanks exactly. A nonblank
                # value outside the target codes is not schema-compatible.
                assert not any(x.strip() for x in v),'Nonblank invalid typed value; stop'
                incomplete.add(q.code)
        else:
            assert a.point is not None and not a.parent_answer_id_id
    general={q.code for q in target.values() if q.parent_question_id_id is None and q.input_type!='point'}
    generals={a.question.code:a for a in tops if a.question.code in general}
    assert len([a for a in tops if a.question.code in general])==len(general)==7 and set(generals)==general
    points=[a for a in tops if a.point is not None]
    for pt in points:
        expected={q.code for q in target.values() if q.parent_question_id and q.parent_question_id.code==pt.question.code}
        children=by_parent.get(pt.pk,[])
        assert len(children)==len(expected)==14 and {a.question.code for a in children}==expected,'Source point incomplete/duplicate child rows'
    assert set(by_parent)=={p.pk for p in points},'Unattached child rows'
    return old,old_rows,generals,points,by_parent,target,incomplete


def csvints(text):
    return [int(x) for x in text.split(',') if x.strip()]


def select_demographics(plans, explicit_source_id=None):
    # Compare every original to the latest only to detect disagreement. The
    # owner may explicitly select ONE complete general block, never silently
    # mix answers from multiple attempts. No values are emitted.
    latest=plans[-1]
    latest_general=latest[2]
    differences=sorted({code for plan in plans[:-1] for code,a in plan[2].items()
                        if answer_values(a)!=answer_values(latest_general[code])})
    if explicit_source_id is None:
        assert not differences,'Demographics differ at codes '+','.join(differences)+'; ask owner before merge'
        chosen=latest
    else:
        candidates=[plan for plan in plans if plan[0].pk==explicit_source_id]
        assert len(candidates)==1,'Demographic source must be one selected source session'
        chosen=candidates[0]
    return chosen,differences


def import_selected(preview,prod,args):
    assert prod.status=='published' and production_enabled(prod)
    assert args.manifest and args.expect_rows and args.expect_points,'Explicit manifest and expected counts are required'
    ids=csvints(args.import_session_ids);row_counts=csvints(args.expect_rows);point_counts=csvints(args.expect_points)
    assert ids and len(ids)==len(set(ids))==len(row_counts)==len(point_counts),'Each unique source ID requires expected row/point count'
    path=Path(args.manifest).resolve();assert path.is_absolute()
    path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    assert path.parent.stat().st_mode & 0o077==0,'Manifest directory must be private (0700)'
    lock=path.with_suffix(path.suffix+'.lock')
    fd=os.open(lock,os.O_CREAT|os.O_WRONLY|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'w') as lf:
        fcntl.flock(lf,fcntl.LOCK_EX)
        if path.exists():assert path.is_file() and path.stat().st_mode & 0o077==0,'Existing manifest not private'
        records=json.loads(path.read_text()) if path.exists() else {}
        key=f'{prod.uuid}:'+','.join(map(str,sorted(ids)))
        plans=[import_plan(preview,prod,s,r,n) for s,r,n in zip(ids,row_counts,point_counts)]
        plans.sort(key=lambda plan:(plan[0].end_datetime,plan[0].pk))
        chosen,mismatch_codes=select_demographics(plans,args.demographics_from_session)
        chosen_general=chosen[2]
        points_total=sum(point_counts);merged_expected=7+15*points_total
        target=chosen[5]
        # All original point blanks are retained. The seven general answers
        # come from the single selected source, including any original blanks.
        general_codes=set(chosen_general)
        incomplete=(set().union(*(plan[6]-general_codes for plan in plans))
                    | (chosen[6]&general_codes))
        for other_key,record in records.items():
            if other_key!=key and record.get('target_uuid')==str(prod.uuid):
                overlap=set(record.get('source_sessions',[]))&set(ids)
                assert not overlap,'A selected source was already reserved/imported in another merge'
        print('MERGE PRECHECK:',len(ids),'completed source sessions;',points_total,'points;',merged_expected,'rows; chosen demographics source:',chosen[0].pk,'; mismatch codes:',mismatch_codes,'; missing required codes:',len(incomplete),flush=True)
        if args.dry_run_import: print('IMPORT DRY RUN: no response or manifest record written.');return
        if key not in records:
            records[key]={'source_sessions':sorted(ids),'source_versions':{str(plan[0].pk):plan[0].survey.version_number for plan in plans},'target_uuid':str(prod.uuid),'demographics_source_session':chosen[0].pk,'demographics_mismatch_codes':mismatch_codes,'tag':'pilot-import-'+secrets.token_hex(16),'rows':merged_expected,'points':points_total,'state':'pending'}
            private_save(path,records)
        rec=records[key]
        assert rec['rows']==merged_expected and rec['points']==points_total
        assert rec.get('demographics_source_session')==chosen[0].pk and rec.get('demographics_mismatch_codes')==mismatch_codes,'Existing private manifest demographic choice differs; stop before duplicate/change'
        existing=list(SurveySession.objects.filter(survey=prod,tags__contains=[rec['tag']]))
        assert len(existing)<=1,'Duplicate import marker; stop'
        if existing:
            new=existing[0];assert Answer.objects.filter(survey_session=new).count()==merged_expected
            if rec.get('target_session'):assert rec['target_session']==new.pk
            print('ALREADY IMPORTED production session:',new.pk)
        else:
            assert rec['state']=='pending','Manifest says imported, but session not found; stop'
            with transaction.atomic():
                now=timezone.now()
                tags=['researcher-pilot','imported-preview',rec['tag']]+(['legacy-incomplete'] if incomplete else [])
                new=SurveySession.objects.create(survey=prod,start_datetime=now,end_datetime=now,last_activity_at=now,language=chosen[0].language,source=SurveySession.SOURCE_OTHER,opened_by_kind=SurveySession.OPENED_BY_OWNER,tags=tags,notes='Researcher pilot response merged from authorized preview; exclude from external-respondent count unless explicitly included. Any original unanswered fields are retained.')
                pairs=[]
                for a in chosen_general.values():
                    b=Answer.objects.create(survey_session=new,question=target[a.question.code],**answer_values(a));pairs.append((a,b.pk,None))
                for _,_,_,points,children,_,_ in plans:
                    for a in points:
                        b=Answer.objects.create(survey_session=new,question=target[a.question.code],**answer_values(a));pairs.append((a,b.pk,None))
                        for child in children[a.pk]:
                            c=Answer.objects.create(survey_session=new,question=target[child.question.code],parent_answer_id=b,**answer_values(child));pairs.append((child,c.pk,b.pk))
                saved={a.pk:a for a in Answer.objects.filter(survey_session=new).select_related('question')}
                assert len(saved)==len(pairs)==merged_expected
                for a,bpk,parent in pairs:
                    b=saved[bpk]
                    assert b.question.code==a.question.code and b.parent_answer_id_id==parent and answer_values(a)==answer_values(b),'Copied value/parent mismatch; rolled back'
                missing=set(refresh(new));assert incomplete==missing and new.required_complete==(not incomplete),'Required state mismatch; rolled back'
                assert not SurveyEvent.objects.filter(session=new).exists() and not Upload.objects.filter(session=new).exists()
            print('IMPORTED ONE researcher-pilot production session:',new.pk,'rows:',merged_expected,'points:',points_total,'required_complete:',new.required_complete)
        rec['state']='complete';rec['target_session']=new.pk;rec['required_complete']=new.required_complete;private_save(path,records)
        print('Private manifest updated; original sources preserved. Use all-responses export and researcher-pilot tag to include/select legacy incomplete record.')


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--expect-version',type=int,required=True)
    p.add_argument('--name',default='nir-production')
    mode=p.add_mutually_exclusive_group();mode.add_argument('--prepare',action='store_true');mode.add_argument('--publish',action='store_true');mode.add_argument('--import-session-ids')
    p.add_argument('--expect-rows');p.add_argument('--expect-points');p.add_argument('--manifest');p.add_argument('--dry-run-import',action='store_true')
    p.add_argument('--demographics-from-session',type=int,help='Explicit owner-selected source for the entire seven-field general block; must be among --import-session-ids')
    a=p.parse_args(); assert a.demographics_from_session is None or a.import_session_ids,'Demographic override only for selected merge'; preview_id=os.environ.get('MAPSURVEY_RESUME_SURVEY_UUID','');prod_id=os.environ.get('MAPSURVEY_PRODUCTION_SURVEY_UUID','')
    assert preview_id and preview_id!=prod_id,'Separate configured IDs required'
    preview=SurveyHeader.objects.get(uuid=preview_id,is_canonical=True,status='published');assert preview.version_number==a.expect_version
    assert_structure(preview);assert preview.created_by is not None and pilot_enabled(preview)
    print('PRECHECK preview version',preview.version_number,'structure 22 mandatory, source consent notice:',notice_present(preview),'source counts',counts(preview),flush=True)
    if a.import_session_ids:
        prod=SurveyHeader.objects.get(uuid=prod_id,is_canonical=True);assert_clone(preview,prod);import_selected(preview,prod,a);return
    if a.publish:
        assert prod_id,'Set production UUID in app.env first';prod=SurveyHeader.objects.get(uuid=prod_id,is_canonical=True,name=a.name,status='draft')
        assert production_enabled(prod) and pilot_enabled(preview);assert_clone(preview,prod);assert counts(prod)==(0,0)
        before=old_snapshot(preview);old_pins=copy.deepcopy(preview.basemap_pins)
        with transaction.atomic():
            basemaps.pin_latest(prod);assert prod.basemap_pins==old_pins,'Basemap style changed; refuse silent change'
            result=transition(Actor(user=preview.created_by),prod,'published',acknowledge_translation_gaps=False,clear_test_data=False)
            assert result.review is None,'Publication content review pending; do not bypass'
            prod.refresh_from_db();assert prod.status=='published' and prod.basemap_pins==old_pins and counts(prod)==(0,0)
            Report.objects.filter(survey=prod).update(visibility='workspace',is_published=False,show_on_thanks=False)
            assert old_snapshot(preview)==before,'Source/archived answer identities changed; rolled back'
        print('PUBLISHED link-accessible, unlisted, noindex production route /surveys/'+str(prod.uuid)+'/; no test sessions or answers copied.')
        return
    assert not prod_id,'Production UUID already configured; no second clone'
    assert not SurveyHeader.objects.filter(organization=preview.organization,name=a.name,deleted_at__isnull=True).exists(),'Existing production name; inspect, do not duplicate'
    if not a.prepare:
        print('DRY RUN ONLY. Source notice missing -> neutral notice will be appended to production first-section intro only. No DB changes.');return
    before=old_snapshot(preview)
    with transaction.atomic():
        preview=SurveyHeader.objects.select_for_update().get(pk=preview.pk)
        prod=clone_survey(preview,created_by=preview.created_by)
        prod.name=a.name;prod.visibility='private';prod.password_hash=None;prod.redirect_url='#';prod.use_geolocation=False
        prod.save(update_fields=['name','visibility','password_hash','redirect_url','use_geolocation'])
        SurveyCollaborator.objects.create(survey=prod,user=preview.created_by,role='owner')
        if not notice_present(preview):
            first=prod.surveysection_set.get(is_head=True);first.subheading=(first.subheading or '')+NOTICE;first.save(update_fields=['subheading'])
        assert_clone(preview,prod);assert counts(prod)==(0,0)
        assert not Report.objects.filter(survey=prod).exists() and old_snapshot(preview)==before
    print('PREPARED independent production DRAFT UUID:',prod.uuid,'version',prod.version_number,'zero sessions/answers. Not publicly reachable. Set MAPSURVEY_PRODUCTION_SURVEY_UUID in app.env, then run --publish.')

if __name__=='__main__':main()
