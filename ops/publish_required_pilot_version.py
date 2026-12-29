#!/usr/bin/env python3
"""Private maintenance script; no questionnaire text, UUID, credentials or results.
Read-only by default. Run with the app's normal Django environment. Back up DB
before --apply. The existing published URL is retained; old test sessions move
to the closed archive AS IS by Mapsurvey's official versioning mechanism.
"""
import argparse
import copy
import os
import django
os.environ.setdefault('DJANGO_SETTINGS_MODULE', 'mapsurvey.settings')
django.setup()
from django.db import transaction
from survey.models import Answer, Question, QuestionGroup, SectionStudyArea, StudyArea, SurveyHeader, SurveySession
from survey.versioning import clone_survey_for_draft, check_draft_compatibility, publish_draft

p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--expect-version', type=int, required=True)
p.add_argument('--apply', action='store_true')
a=p.parse_args()
uid=os.environ.get('MAPSURVEY_RESUME_SURVEY_UUID')
if not uid: raise SystemExit('Configured pilot UUID is missing; nothing changed')

with transaction.atomic():
    canonical=SurveyHeader.objects.select_for_update().get(uuid=uid,is_canonical=True,status='published')
    assert canonical.version_number==a.expect_version, 'Unexpected version; stop without changes'
    assert not SurveyHeader.objects.filter(published_version=canonical).exists(), 'Existing draft: preserve it, stop'
    assert not StudyArea.objects.filter(survey=canonical,refuse_outside=True).exists()
    assert not SectionStudyArea.objects.filter(survey=canonical,refuse_outside=True).exists()
    qs=Question.objects.filter(survey_section__survey_header=canonical)
    sections=list(canonical.surveysection_set.all())
    assert len(sections)==2 and {s.layout for s in sections}=={'form','map'}
    assert all(not s.visibility_rule for s in sections)
    assert qs.count()==22 and all(not q.visibility_rule for q in qs)
    assert not any(g.visibility_rule for g in QuestionGroup.objects.filter(survey_section__survey_header=canonical))
    point=qs.get(input_type='point',parent_question_id__isnull=True)
    assert qs.filter(parent_question_id__isnull=True).count()==8
    assert qs.filter(parent_question_id__isnull=True,input_type='choice',required=True).count()==7
    assert point.subQuestions().count()==14
    assert {q.input_type for q in point.subQuestions()}=={'choice','text','multichoice','rating'}
    assert point.subQuestions().filter(input_type='rating').count()==9
    assert all(q.audience=='everyone' for q in qs)
    assert not any('необязатель' in (q.name or '').lower() for q in qs), 'Conflicting wording: resolve explicitly before publication'
    assert not point.required, 'Already mandatory: stop rather than create another version'
    assert not (point.validation_settings or {}).get('max_features'), 'Unexpected point cap'
    old_version=canonical.version_number
    old_questions=list(qs.order_by('pk').values_list('pk','required'))
    session_ids=list(SurveySession.objects.filter(survey=canonical).order_by('pk').values_list('pk',flat=True))
    answer_ids=list(Answer.objects.filter(survey_session__survey=canonical).order_by('pk').values_list('pk',flat=True))
    print('PRECHECK: version',old_version,'22 questions; 7 general; 1 point; 14 children;',len(session_ids),'old sessions;',len(answer_ids),'old answer rows')
    if not a.apply:
        print('DRY RUN ONLY; no database changes. Add --apply after backup and review.')
    else:
        old_pins=copy.deepcopy(canonical.basemap_pins)
        draft=clone_survey_for_draft(canonical)
        dq=Question.objects.filter(survey_section__survey_header=draft)
        assert dq.count()==22
        # All existing wording, options, codes, geometry and order are identical.
        fields=('code','name','input_type','choices','order_number','display_style','subtext')
        assert list(qs.order_by('code').values_list(*fields))==list(dq.order_by('code').values_list(*fields))
        dq.update(required=True)
        dp=dq.get(input_type='point',parent_question_id__isnull=True)
        dp.validation_settings={**(dp.validation_settings or {}),'min_features':1}
        dp.save(update_fields=['validation_settings'])
        assert not check_draft_compatibility(draft,canonical), 'Unexpected incompatible change'
        publish_draft(draft,force=False)
        canonical.refresh_from_db()
        assert canonical.version_number==old_version+1 and canonical.basemap_pins==old_pins
        archive=SurveyHeader.objects.get(canonical_survey=canonical,version_number=old_version,is_canonical=False,status='closed')
        assert list(Question.objects.filter(survey_section__survey_header=archive).order_by('pk').values_list('pk','required'))==old_questions
        assert list(SurveySession.objects.filter(survey=archive).order_by('pk').values_list('pk',flat=True))==session_ids
        assert list(Answer.objects.filter(survey_session__survey=archive).order_by('pk').values_list('pk',flat=True))==answer_ids
        assert Question.objects.filter(survey_section__survey_header=canonical,required=True).count()==22
        assert not SurveySession.objects.filter(survey=canonical).exists()
        print('PUBLISHED version',canonical.version_number,'; archived version',old_version,'with all original session/answer rows; unchanged survey URL.')
