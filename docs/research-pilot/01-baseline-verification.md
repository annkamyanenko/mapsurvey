# Baseline technical verification / Базовая техническая апробация

**Date:** 2026-12-29. **Status:** local technical test passed; field pilot not yet conducted.

## Upstream and scope

The project adapts the open-source [Mapsurvey](https://github.com/ganjasan/mapsurvey) platform, licensed under AGPL-3.0. Upstream commit tested: `054f6a942fb21d17bc9786268405019f60b31afc`. This milestone verifies the unchanged platform using synthetic responses; it is not evidence from real research participants. No changes were sent upstream.

## Verified in a private local development environment

| Test | Result |
| --- | --- |
| Django application and database migrations | Passed: PostGIS and Redis ran, dependencies were installed and migrations applied. |
| Anonymous survey access | HTTP 200 without respondent sign-in. |
| Two map points in one anonymous session | Both synthetic geometries and associated per-point text persisted in the database with a common session identifier. |
| Survey owner export | Authenticated CSV and ZIP containing GeoJSON and CSV returned HTTP 200; coordinates, text and session identifiers were inspected. |
| Guest export access | Guest request redirected; no survey results were returned. |

Test environment: Python 3.12, PostgreSQL 17.12/PostGIS 3.5.2, Redis 8.0.2. The app ran using unprivileged user-space dependencies rather than Docker in this particular environment. The original workspace was temporary; final installation scripts were archived separately and have not yet been rerun as an assembled bundle.

## Next validation on persistent staging

1. Deploy the application on a persistent server using the upstream production deployment instructions, with HTTPS and a private database. The upstream project recommends 2 vCPU / 8 GB RAM / 20 GB free disk; actual capacity has not yet been measured.
2. Import the research questionnaire configuration and verify the full mobile map interaction, including multiple points and per-point fields. The questionnaire itself has not yet been integrated into the live app.
3. Test availability on mobile networks with and without VPN; map tile availability has not yet been verified.
4. Check export and backup/restore with synthetic data; later conduct a small field pilot before collecting real responses.

No live respondent data, credentials, private research materials, hosting secrets, or database backups are included in this repository. No server has been purchased or publicly deployed in this test.
