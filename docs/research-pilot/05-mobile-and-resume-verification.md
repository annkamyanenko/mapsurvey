# Mobile pilot and resumable respondent session (2026-12-29)

## Findings from first owner phone test
- Mobile map card hierarchy was too dense; tapping inputs could jump the scroll position. The finish action was shown immediately. Reopening the survey reset the anonymous session. Safari access requires further verification.

## Adaptation
- Four progressive sections of the existing point form; preserve DOM controls, question order, response schema and all existing required/optional flags. Separate values and consecutive attachment scale questions; compact mobile typography and explicit final confirmation. Prevent redundant popup layout updates on normal inputs and preserve scroll.
- Pilot-scoped session resume and a seven-day same-browser local draft for ordinary fields and placed feature geometry/answers; no uploads, credentials, or cross-device syncing. Server-side submitted answers remain in the database. Completion clears the scoped draft; no automatic submission.
- Generic integrated patch `ops/respondent-mobile-resume-combined.patch`, tested against exact source baseline. Deploy with `ops/deploy-respondent-pilot-v2.sh`, preserving source permissions. No questionnaire text, response data or preview bearer link are in this repository.

## Evidence
- Chromium 390×844 with actual Leaflet and a matching test component: four card stages (2/1/9/2), restored synthetic map point and selected answers after reload, stable lower-rating scroll position (1557→1557), and hidden-until-confirmed finish action. This was not a full iPhone/Safari run.
- On actual leased VPS, a private database/source/environment backup was created, the integrated files and static assets deployed, Django application restarted, and HTTPS gate tests passed. An initial permissions error rolled back safely; the updated installer preserved old file modes/ownership and succeeded.
- Actual HTTPS synthetic test `ops/verify-live-resume.py` submitted seven general answers and received the save acknowledgment, then reopened the preview URL with the same isolated cookie jar. Verified same session, map step and draft scope, one point question with 14 child fields. It intentionally left the fabricated session incomplete and did not store or finish a point. Only test runs happened, not actual research collection.

## Remaining acceptance checks
- Actual iPhone/Safari entry from the original private link and full point workflow; interrupted/reopened real browser with pending point and restored values; final submission plus protected export. Keep test responses out of research dataset and confirm launch separately.
