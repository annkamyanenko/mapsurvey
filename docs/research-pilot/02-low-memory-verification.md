# Low-memory technical verification / Проверка облегчённой конфигурации

**Date:** 2026-12-29. **Status:** local synthetic-data test passed; not yet deployed to a budget VPS.

## Tested configuration

- Gunicorn: one worker, two threads.
- Celery: solo worker, concurrency 1; beat retained.
- PostgreSQL/PostGIS: 64 MiB shared buffers, up to 20 connections.
- Redis: 64 MiB memory setting; no eviction, persistent storage retained in the proposed staging configuration.
- Django DEBUG off. No local speech recognition or AI workload.

## Observed results

| Check | Result |
| --- | --- |
| Anonymous survey with related map points and text | 13 completed synthetic sessions, 26 map points with 26 linked text answers. |
| Concurrent submissions | Three groups of four successful concurrent respondents. Local POST-to-thanks durations: 0.173–0.291 seconds. |
| Authorized export | CSV and GeoJSON verified; anonymous export rejected by redirect. |
| Backup and recovery | `pg_dump -Fc -Z6`, then `pg_restore` into a separate test database. All 13 sessions and 52 answer rows recovered. Test dump size: 938,159 bytes. |
| Peak measured service process memory | PSS 450,487 KiB (about 440 MiB); RSS sum 791,280 KiB (about 773 MiB; shared pages may be counted repeatedly). |

Memory measurement included PostgreSQL, Redis, Gunicorn master and worker, Celery worker and beat. It excluded the OS, file cache, Docker build overhead, reverse proxy, browser, test runner, and unrelated tasks. The test did not enforce a 2 GB or 4 GB VPS memory ceiling. It therefore demonstrates that a lean deployment is plausible, not that any particular VPS is guaranteed to work. A persistent staging deployment must be exercised before admitting real participants.

The local test did not verify Internet latency, mobile map tiles, access from Russia with VPN enabled/disabled, or uptime. The proposed Docker Compose/HTTPS configuration has been checked for syntax but has not been run as a production stack. No real respondent data, credentials, or private research documents are included.
