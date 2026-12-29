# Monochrome respondent interface verification

Date: 2026-12-29

## Changes

The respondent interface uses black, white and neutral gray typography and controls, grayscale map tiles, restrained translucent floating map controls, and opaque readable survey fields. Point cards use a full available viewport, clear typographic hierarchy, and sticky navigation. The value choices are no longer in a nested small scroll area; the nine-choice fixture is visible at a 390 × 844 viewport. At smaller viewports the page itself scrolls. Ratings use one row of five controls without duplicate selected-number badges or repeated endpoint labels. Editing and deletion are outside the primary card navigation, with explicit confirmation for destructive actions.

Question wording, choice values and validation remain unchanged. The patch adapts generic respondent components, not the research questionnaire or data.

## Verification

- Chromium component-level tests at 390 × 844 and 320 × 568: layout, visible value choices on standard phone viewport, rating selection, navigability and controlled exit behavior.
- Deployment patch and script verified by SHA-256 on the pilot host. The private deployment backup was retained.
- On the pilot VPS, system checks, static asset delivery, private pilot page and denial of unauthenticated gateway access passed after deployment.
- A prior live mobile test recorded two mapped places in one completed session; data are private and separate from future participant data. The updated layout still needs actual mobile acceptance testing.
- VPN reachability remains a separate network-path issue under investigation. External HTTPS probes from five locations and direct TLS 1.2/1.3 handshakes passed; the exact affected client VPN route has not yet been reproduced. The original IP HTTPS configuration was unchanged from its prior version.

No credentials, participant data, or private access links are included here.
