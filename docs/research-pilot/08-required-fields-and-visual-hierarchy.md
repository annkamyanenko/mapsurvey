# Required fields and final respondent hierarchy

Date: 2026-12-29

- Every respondent question is mandatory in the newly published test version, including at least one map point and all fields in each point card. The UI prevents an incomplete step and save; server-side validation checks values before writing or deleting answers. Existing questionnaire text and answer choices are unchanged.
- The version-aware publication uses native SurveyHeader draft and archive functions. Its precheck and postconditions confirmed the prior sessions, answer rows and question IDs/flags were preserved in the archived version, while the canonical published URL remained unchanged. A private database backup was made before deployment. An old in-progress client remains on its historical version; a clean session is needed to test the revised rules.
- The basemap tile layer returns to its natural colors; controls remain monochrome. Numeric group prefixes and duplicate headings are removed from the respondent presentation only, step progress remains, and required fields show subtle red asterisks.
- Component tests using Chromium and actual Leaflet at 390 × 844 verified all required markers, layout, group hierarchy, gating each stage, empty/whitespace text, ratings, multichoice, final save, at-least-one-point gate and draft restoration. Pure server validation tested missing/invalid inputs and two-point cases. A VPS precheck, atomic publication, static-file collection, private pilot gateway and services checks completed successfully. Full end-to-end live submission verification is a separate step.

No research data, questionnaire content, private access links or credentials are included here.
