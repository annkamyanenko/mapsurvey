#!/usr/bin/env bash
# Mapsurvey text/map-only pilot. One-shot install on owner's Debian 12 amd64 VPS.
# Default: loopback only; do not use for real respondents until HTTPS, network,
# privacy, basemap and actual questionnaire have been separately tested/approved.
# Never pipe from a mutable branch to shell. Download by immutable Git commit and
# verify this file's SHA256 from the owner's trusted chat before invoking.
set -Eeuo pipefail
umask 077
export DEBIAN_FRONTEND=noninteractive
export COMPOSE_PARALLEL_LIMIT=1
BASE=/opt/mapsurvey-pilot
SOURCE_REF=''
MODE=${1:-help}
shift || true
while [[ $# -gt 0 ]]; do
  case "$1" in --commit) [[ $# -ge 2 ]] || { echo 'Missing --commit value'; exit 2; }; SOURCE_REF=$2; shift 2;; *) echo "Unknown argument: $1"; exit 2;; esac
done
usage() {
  cat <<'HELP'
Usage: bash nir-pilot-bootstrap.sh preflight
       bash nir-pilot-bootstrap.sh install --commit FULL_40_HEX_APPROVED_COMMIT
       bash nir-pilot-bootstrap.sh status
Install uses only the authorized annkamyanenko/mapsurvey public fork at the
explicit immutable commit, Docker's signed Debian repository (if needed), and
pinned package lockfile. No remote auto-update, no public network binding,
no password printing, no real respondent data. Files in /opt/mapsurvey-pilot.
HELP
}
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
step(){ printf '\n[MAPSURVEY] %s\n' "$*"; }
preflight(){
  [[ ${EUID} -eq 0 ]] || fail 'Use the authorized VPS root/sudo SSH session.'
  [[ -r /etc/os-release ]] || fail 'OS release unknown.'
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "$ID" == debian && "$VERSION_ID" == 12 ]] || fail 'This script is for a Debian 12 (bookworm) VPS only.'
  [[ "$(uname -m)" == x86_64 ]] || fail 'This profile supports amd64 only.'
  command -v systemctl >/dev/null || fail 'systemd required.'
  ram_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
  free_kib=$(df -Pk /opt | awk 'NR==2 {print $4}')
  swap_kib=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
  [[ "$ram_kib" =~ ^[0-9]+$ && "$free_kib" =~ ^[0-9]+$ ]] || fail 'Could not measure RAM/free disk.'
  printf 'RAM: %s MiB; swap: %s MiB; /opt available: %s MiB; vCPU: %s\n' "$((ram_kib/1024))" "$((swap_kib/1024))" "$((free_kib/1024))" "$(nproc)"
  [[ "$ram_kib" -ge 1700000 ]] || fail 'Less than expected 2 GB RAM.'
  [[ "$free_kib" -ge 12582912 ]] || fail 'Less than 12 GiB free disk; image build could exhaust disk.'
  [[ "$swap_kib" -gt 0 ]] || printf 'Note: no swap. Build may OOM; no swap or host configuration changed automatically.\n'
  if [[ ! -d "$BASE/source/.git" ]]; then
    command -v ss >/dev/null || fail 'ss not installed: verify port 8000 availability.'
    [[ -z "$(ss -H -ltn 'sport = :8000')" ]] || fail 'Port 8000 is already in use; no existing service will be replaced.'
  fi
  printf 'Preflight passed. This does not test Docker image availability or Internet reachability.\n'
}
case "$MODE" in
 help|-h|--help) usage; exit 0;;
 preflight) preflight; exit 0;;
 status)
  [[ -d "$BASE/source" ]] || fail 'Not installed.'
  cd "$BASE/source"; docker compose -f compose.private.yml ps; curl -fsS --max-time 10 http://127.0.0.1:8000/robots.txt >/dev/null && echo 'Local HTTP health check OK'; exit 0;;
 install) ;;
 *) usage; exit 2;;
esac
[[ "$SOURCE_REF" =~ ^[0-9a-f]{40}$ ]] || fail '--commit must be a full lowercase 40-hex immutable Git commit.'
preflight
install -d -m 700 "$BASE" "$BASE/private" "$BASE/backups" "$BASE/logs"
# This finite installer is idempotent but mutually exclusive. No scheduled remote jobs.
exec 9>"$BASE/private/install.lock"
flock -n 9 || fail 'Another pilot installer is running.'
exec > >(tee -a "$BASE/logs/install.log") 2>&1
trap 'rc=$?; printf "\n[MAPSURVEY] FAILED at line %s (status %s); review local log, no database removed.\n" "$LINENO" "$rc" >&2' ERR
step 'Read-only existing project safety check'
if [[ -d "$BASE/source/.git" ]]; then
  [[ "$(git -C "$BASE/source" rev-parse HEAD)" == "$SOURCE_REF" ]] || fail 'Existing source uses a different commit. Do not overwrite or auto-update.'
  [[ "$(git -C "$BASE/source" remote get-url origin)" == https://github.com/annkamyanenko/mapsurvey.git ]] || fail 'Unexpected existing repository.'
elif [[ -e "$BASE/source" ]]; then
  fail 'Existing source directory is not this checkout; inspect it first.'
fi
step 'Install base utilities from Debian repositories; no distro upgrade'
apt-get update -q
apt-get install -y --no-install-recommends ca-certificates curl git gnupg openssl python3 util-linux

step 'Install modern signed Docker Engine + Compose only if missing'
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  # Never uninstall conflicting packages or overwrite unrelated Docker installs.
  for p in docker.io docker-compose docker-compose-v2 podman-docker containerd runc; do
    if dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null | grep -qx installed; then
      fail "Existing potentially conflicting package $p; no package was removed."
    fi
  done
  install -d -m 0755 /etc/apt/keyrings
  keytmp=$(mktemp /tmp/mapsurvey-docker-key.XXXXXX)
  curl --proto '=https' --tlsv1.2 -fsSLo "$keytmp" https://download.docker.com/linux/debian/gpg
  fp=$(gpg --batch --show-keys --with-colons "$keytmp" | awk -F: '$1=="fpr" {print $10; exit}')
  [[ "$fp" == 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ]] || fail 'Docker signing key fingerprint did not match; review official docs.'
  if [[ -e /etc/apt/keyrings/mapsurvey-docker.asc ]]; then
    cmp -s "$keytmp" /etc/apt/keyrings/mapsurvey-docker.asc || fail 'Existing pilot Docker signing-key differs; review manually.'
  else install -m 0644 "$keytmp" /etc/apt/keyrings/mapsurvey-docker.asc; fi
  rm -f -- "$keytmp"
  expected_source='deb [arch=amd64 signed-by=/etc/apt/keyrings/mapsurvey-docker.asc] https://download.docker.com/linux/debian bookworm stable'
  if [[ -e /etc/apt/sources.list.d/mapsurvey-docker.list ]]; then
    [[ "$(cat /etc/apt/sources.list.d/mapsurvey-docker.list)" == "$expected_source" ]] || fail 'Existing pilot Docker APT source differs.'
  else printf '%s\n' "$expected_source" > /etc/apt/sources.list.d/mapsurvey-docker.list; chmod 644 /etc/apt/sources.list.d/mapsurvey-docker.list; fi
  apt-get update -q
  apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker
server_version=$(docker version --format '{{.Server.Version}}')
[[ "$server_version" =~ ^([0-9]+)\. ]] || fail 'Unexpected Docker server version.'
[[ "${BASH_REMATCH[1]}" -ge 28 ]] || fail 'Require Docker >=28 for correct localhost port isolation. Do not downgrade protection.'
docker compose version

step 'Fetch only explicitly approved immutable fork commit, without Git credentials'
if [[ ! -d "$BASE/source/.git" ]]; then
  git init "$BASE/source"
  git -C "$BASE/source" remote add origin https://github.com/annkamyanenko/mapsurvey.git
  GIT_TERMINAL_PROMPT=0 git -C "$BASE/source" fetch --depth 1 origin "$SOURCE_REF"
  git -C "$BASE/source" checkout --detach FETCH_HEAD
fi
[[ "$(git -C "$BASE/source" rev-parse HEAD)" == "$SOURCE_REF" ]] || fail 'Source commit mismatch.'
cd "$BASE/source"
[[ -f Pipfile.lock && -f manage.py && -f mapsurvey/settings.py ]] || fail 'Expected Mapsurvey project not found.'
# Protected files remain outside git checkout/build context; generate only once.
step 'Generate local secrets and private loopback configuration'
if [[ ! -e "$BASE/private/.env.pilot" ]]; then
  # Do not log random secrets. New fresh deployment only.
  key=$(openssl rand -hex 48); dbpass=$(openssl rand -hex 24)
  tmp=$(mktemp "$BASE/private/.env-pilot.XXXXXX")
  cat > "$tmp" <<ENV
SECRET_KEY=$key
DEBUG=0
DJANGO_ALLOWED_HOSTS=localhost 127.0.0.1
SITE_URL=http://127.0.0.1:8000
SQL_ENGINE=django.contrib.gis.db.backends.postgis
SQL_DATABASE=mapsurvey
SQL_USER=mapsurvey
SQL_PASSWORD=$dbpass
SQL_HOST=db
SQL_PORT=5432
POSTGRES_DB=mapsurvey
POSTGRES_USER=mapsurvey
POSTGRES_PASSWORD=$dbpass
CELERY_BROKER_URL=redis://redis:6379/0
CELERY_RESULT_BACKEND=redis://redis:6379/0
REDIS_URL=redis://redis:6379/1
CLOUDFLARE_TRUSTED=False
USE_S3=FALSE
POSTHOG_PROJECT_KEY=
EMAIL_BACKEND=django.core.mail.backends.dummy.EmailBackend
ENV
  chmod 600 "$tmp"; mv -- "$tmp" "$BASE/private/.env.pilot"
  unset key dbpass
fi
[[ -s "$BASE/private/.env.pilot" ]] || fail 'Protected .env missing/empty; do not recreate on existing database.'
chmod 600 "$BASE/private/.env.pilot"
if [[ ! -e "$BASE/private/owner-password" ]]; then
  (umask 077; openssl rand -hex 24 > "$BASE/private/owner-password")
fi
chmod 600 "$BASE/private/owner-password"
# Generated generic bootstrap config files. Verify any existing file before overwriting.
write_once(){
  local dest=$1 tmp; tmp=$(mktemp "$BASE/private/generated.XXXXXX")
  cat > "$tmp"
  if [[ -e "$dest" ]]; then
    cmp -s "$dest" "$tmp" || { rm -f -- "$tmp"; fail "$dest already exists and differs. No manual edits overwritten."; }
    rm -f -- "$tmp"
  else mv -- "$tmp" "$dest"; fi
}
write_once Dockerfile.pilot <<'DOCKERFILE'
# Reduced build cache and no unrelated distro upgrade; pinned project lockfile.
FROM python:3.12-slim
ENV PIP_NO_CACHE_DIR=1 PIPENV_NOSPIN=1 PIPENV_IGNORE_VIRTUALENVS=1 PYTHONDONTWRITEBYTECODE=1
RUN apt-get update && apt-get install -y --no-install-recommends binutils libproj-dev gdal-bin postgresql-client && rm -rf /var/lib/apt/lists/*
RUN addgroup --system app && adduser --system --ingroup app --home /home/app app
WORKDIR /home/app/web
COPY Pipfile Pipfile.lock ./
RUN pip install --no-cache-dir pipenv && pipenv sync --system
COPY . .
RUN mkdir -p /home/app/web/mediafiles && python manage.py collectstatic --no-input && chown -R app:app /home/app
USER app
EXPOSE 8000
DOCKERFILE
write_once compose.private.yml <<'COMPOSE'
# Standalone compose for a small private-to-invited-respondents text+map pilot.
# Use INSTEAD of upstream docker-compose.yml: no inherited public DB/Redis ports.
# Image tags and config must be verified on selected VPS before collecting responses.
name: mapsurvey-pilot
x-log: &bounded-logs
  driver: json-file
  options:
    max-size: "10m"
    max-file: "2"
x-app-base: &app-base
  image: mapsurvey-pilot:local
  env_file: ../private/.env.pilot
  volumes:
    - media-data:/home/app/web/mediafiles
  environment:
    DJANGO_SETTINGS_MODULE: mapsurvey.settings
    DEBUG: "0"
    DB_CONN_MAX_AGE: "30"
    CELERY_TASK_ALWAYS_EAGER: "False"
    POSTHOG_PROJECT_KEY: ""
    POSTHOG_SESSION_REPLAY: "False"
    USE_S3: "FALSE"
  restart: unless-stopped
  logging: *bounded-logs
services:
  db:
    image: postgis/postgis:17-3.5
    env_file: ../private/.env.pilot
    command: ["postgres", "-c", "shared_buffers=64MB", "-c", "max_connections=20", "-c", "work_mem=2MB", "-c", "maintenance_work_mem=32MB", "-c", "autovacuum_max_workers=1", "-c", "effective_cache_size=512MB"]
    volumes:
      - postgres-data:/var/lib/postgresql/data
    mem_limit: 384m
    restart: unless-stopped
    logging: *bounded-logs
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $$POSTGRES_USER -d $$POSTGRES_DB"]
      interval: 5s
      timeout: 3s
      retries: 12
  redis:
    image: redis:7-alpine
    command: ["redis-server", "--save", "", "--appendonly", "yes", "--maxmemory", "64mb", "--maxmemory-policy", "noeviction"]
    volumes:
      - redis-data:/data
    mem_limit: 128m
    restart: unless-stopped
    logging: *bounded-logs
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 12
  media-init:
    <<: *app-base
    user: "0:0"
    entrypoint: ["/bin/sh", "-ec"]
    command: ["mkdir -p /home/app/web/mediafiles && chown app:app /home/app/web/mediafiles && chmod 750 /home/app/web/mediafiles"]
    restart: "no"
  migrate:
    <<: *app-base
    entrypoint: ["python", "manage.py", "migrate", "--noinput"]
    mem_limit: 512m
    restart: "no"
    depends_on:
      db:
        condition: service_healthy
      media-init:
        condition: service_completed_successfully
  web:
    <<: *app-base
    build:
      context: .
      dockerfile: Dockerfile.pilot
    entrypoint: ["gunicorn"]
    command: ["--bind", ":8000", "--workers", "1", "--threads", "2", "--worker-class", "mapsurvey.gunicorn_workers.DrainingThreadWorker", "--timeout", "60", "--max-requests", "300", "--max-requests-jitter", "60", "mapsurvey.wsgi:application"]
    # Loopback only. First stage accessed via SSH tunnel; do NOT publish this port.
    ports: ["127.0.0.1:8000:8000"]
    mem_limit: 512m
    depends_on:
      migrate:
        condition: service_completed_successfully
      redis:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/robots.txt',timeout=5)"]
      interval: 30s
      timeout: 8s
      retries: 5
      start_period: 30s
  celery:
    <<: *app-base
    entrypoint: ["celery"]
    command: ["-A", "mapsurvey", "worker", "--pool=solo", "--concurrency=1", "-B", "-Q", "celery,styles", "-s", "/tmp/celerybeat-schedule", "--loglevel=info"]
    mem_limit: 512m
    depends_on:
      migrate:
        condition: service_completed_successfully
      redis:
        condition: service_healthy
volumes:
  postgres-data:
  redis-data:
  media-data:
COMPOSE
# Enforce generated configuration and no secret-bearing tracked changes.
docker compose -f compose.private.yml config --quiet
step 'Build application image before starting services (may take several minutes on 1 vCPU)'
docker compose -f compose.private.yml build web
step 'Pull database and Redis images; start local-only persistent stack'
docker compose -f compose.private.yml pull db redis
docker compose -f compose.private.yml up -d --no-build
step 'Wait for service; bounded local HTTP check'
for i in $(seq 1 180); do
  if curl -fsS --max-time 4 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1; then break; fi
  sleep 2
done
curl -fsS --max-time 10 http://127.0.0.1:8000/robots.txt >/dev/null || fail 'Local HTTP health check did not pass; inspect compose logs.'
# No public database ports; confirm Docker published the web port only on loopback.
webid=$(docker compose -f compose.private.yml ps -q web)
[[ "$(docker port "$webid" 8000/tcp)" == '127.0.0.1:8000' ]] || fail 'Unexpected web port binding; stop and inspect before exposure.'
for service in db redis; do
  cid=$(docker compose -f compose.private.yml ps -q "$service")
  [[ -z "$(docker port "$cid")" ]] || fail "Unexpected published port for $service; stop and inspect."
done
step 'Create private owner and verify sample point+text survey (fake answers only)'
# The password enters only local stdin, never command arguments, output, or Git.
# Account created once; no reset on rerun. Smoke script verifies current password.
write_once "$BASE/private/pilot-smoke.py" <<'PYTHON'
import sys, os, re, json, zipfile, io, csv
os.environ.setdefault('DJANGO_SETTINGS_MODULE','mapsurvey.settings')
import django
django.setup()
import requests
from django.contrib.auth.models import User
from django.contrib.gis.geos import Point
from survey.models import Organization, Membership, SurveyHeader, SurveySection, Question, Answer, SurveySession
password=sys.stdin.readline().rstrip('\n')
assert len(password)>=32
user, created=User.objects.get_or_create(username='pilot-owner',defaults={'email':'pilot-owner@example.invalid','is_active':True})
if created:
    user.set_password(password);user.save(update_fields=['password'])
assert user.check_password(password), 'Existing owner password differs; no reset performed'
org,_=Organization.objects.get_or_create(slug='pilot-workspace',defaults={'name':'Private pilot workspace'})
Membership.objects.get_or_create(user=user, organization=org, defaults={'role':'owner'})
survey,_=SurveyHeader.objects.get_or_create(organization=org,name='technical-smoke-only',defaults={'created_by':user,'status':'published','available_languages':['ru'],'start_map_postion':Point(55.1,51.75,srid=4326),'start_map_zoom':12,'visibility':'private','basemaps':['streets']})
assert survey.status=='published','Technical smoke form was changed; no overwrite'
section,_=SurveySection.objects.get_or_create(survey_header=survey,name='marked_places',defaults={'title':'ТЕСТ. Отметьте значимые места','code':'SMOKE','is_head':True})
q,_=Question.objects.get_or_create(survey_section=section,code='SMOKE_POINT',defaults={'name':'ТЕСТ. Отметьте точкой место','input_type':'point','order_number':1,'required':True,'tap_to_place':True})
t,_=Question.objects.get_or_create(survey_section=section,code='SMOKE_TEXT',defaults={'name':'ТЕСТ. Почему оно значимо?','input_type':'text','order_number':1,'parent_question_id':q,'required':True})
base='http://127.0.0.1:8000'; url=f'{base}/surveys/{survey.uuid}/'; anonymous=requests.Session();anonymous.headers['Accept-Language']='ru'
r=anonymous.get(url,timeout=20);r.raise_for_status();assert 'marked_places' in r.url and 'SMOKE_POINT' in r.text and 'ТЕСТ' in r.text
csrf=anonymous.cookies.get('csrftoken') or re.search(r'name="csrfmiddlewaretoken" value="([^"]+)"',r.text).group(1)
points=[[55.1,51.75],[55.12,51.76]]; texts=['ТЕСТ: вымышленный ответ 1','ТЕСТ: вымышленный ответ 2']
encoded='|'.join(json.dumps({'type':'Feature','geometry':{'type':'Point','coordinates':xy},'properties':{'question_id':q.code,t.code:[description]}},ensure_ascii=False) for xy,description in zip(points,texts))+'|'
r=anonymous.post(r.url,data={'csrfmiddlewaretoken':csrf,q.code:encoded},headers={'Referer':r.url},timeout=30);r.raise_for_status();assert '/thanks/' in r.url
session=SurveySession.objects.filter(survey=survey).latest('id');assert session.end_datetime is not None and session.opened_by_kind=='external'
answers=list(Answer.objects.filter(survey_session=session,question=q).order_by('id'));assert len(answers)==2
for answer,xy,description in zip(answers,points,texts):
    assert list(answer.point.coords)==xy
    assert Answer.objects.get(survey_session=session,question=t,parent_answer_id=answer).text==description
endpoint=f'{base}/surveys/{survey.uuid}/download';denied=anonymous.get(endpoint,timeout=20,allow_redirects=False);assert denied.status_code in {302,403,404}
creator=requests.Session();login=f'{base}/accounts/login/';r=creator.get(login,timeout=20);r.raise_for_status()
csrf=creator.cookies.get('csrftoken') or re.search(r'name="csrfmiddlewaretoken" value="([^"]+)"',r.text).group(1)
r=creator.post(login,data={'csrfmiddlewaretoken':csrf,'username':user.username,'password':password},headers={'Referer':login},timeout=30);r.raise_for_status();assert '/editor/' in r.url
for fmt in ('zip','csv'):
    r=creator.get(endpoint,params={'format':fmt},timeout=30);r.raise_for_status();assert r.headers.get('Content-Type','').startswith('application/zip')
    with zipfile.ZipFile(io.BytesIO(r.content)) as z:
        if fmt=='zip':
            name=next(n for n in z.namelist() if n.endswith('.geojson'));fc=json.loads(z.read(name));features=[f for f in fc['features'] if f['properties']['session_id']==session.id]
            assert [f['geometry']['coordinates'] for f in features]==points and [f['properties'][t.name] for f in features]==texts
        else:
            rows=[row for row in csv.DictReader(io.StringIO(z.read('observations.csv').decode('utf-8-sig'))) if int(row['session_id'])==session.id]
            assert [[float(row['lon']),float(row['lat'])] for row in rows]==points and [row[t.name] for row in rows]==texts
print('PASS: anonymous survey with two dummy points/texts, PostGIS, protected export, creator login, CSV + GeoJSON.')
print('PRIVATE DUMMY TEST URL (SSH tunnel only): '+url)
PYTHON
# Python source is piped separately as part of -c, stdin used for password.
docker compose -f compose.private.yml exec -T web python -c "$(cat "$BASE/private/pilot-smoke.py")" < "$BASE/private/owner-password"
step 'Create initial host-private consistent database backup and verify catalog'
backup="$BASE/backups/technical-smoke-$(date -u +%Y%m%dT%H%M%SZ).dump"
tmp=$(mktemp "$BASE/backups/.technical-smoke.XXXXXX")
docker compose -f compose.private.yml exec -T db pg_dump -U mapsurvey -d mapsurvey -Fc -Z6 > "$tmp"
[[ -s "$tmp" ]] || fail 'Empty backup.'
docker compose -f compose.private.yml exec -T db pg_restore -l < "$tmp" >/dev/null
mv -- "$tmp" "$backup"; chmod 600 "$backup"
step 'Status (no credentials displayed)'
docker compose -f compose.private.yml ps
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}'
free -m; df -h /opt
printf '\n[MAPSURVEY] DONE: private loopback only. No public deployment.\n'
printf 'Open SSH tunnel on your laptop: ssh -N -L 127.0.0.1:8000:127.0.0.1:8000 root@YOUR_VPS_IP\n'
printf 'Browser: http://127.0.0.1:8000/editor/ ; username pilot-owner. Password stored in /opt/mapsurvey-pilot/private/owner-password (show locally to owner only).\n'
printf 'Log: /opt/mapsurvey-pilot/logs/install.log ; initial backup: %s\n' "$backup"
printf 'Next: actual questionnaire, safe public HTTPS and phone/map test before collecting real responses.\n'
