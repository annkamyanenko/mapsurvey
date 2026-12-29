#!/usr/bin/env bash
# Audited fallback for fresh Debian 12 amd64: no Docker repository, no public exposure.
# Fetch from immutable owner-approved Git commit and verify SHA256 BEFORE execution.
set -Eeuo pipefail
umask 077
export DEBIAN_FRONTEND=noninteractive
BASE=/opt/mapsurvey-native
SRC=$BASE/source
APP_USER=mapsurvey-pilot
PGCLUSTER=mapsurveypilot
PGPORT=55434
REDISPORT=56379
WEBPORT=8000
MODE=${1:-help}; shift || true
COMMIT=''
while [[ $# -gt 0 ]]; do case "$1" in --commit) [[ $# -ge 2 ]] || exit 2; COMMIT=$2; shift 2;; *) echo "Unknown arg: $1"; exit 2;; esac; done
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
step(){ printf '\n[MAPSURVEY NATIVE] %s\n' "$*"; }
if [[ "$MODE" == help || "$MODE" == --help ]]; then
 echo 'Usage: bash nir-pilot-native.sh install --commit FULL_40_HEX_APPROVED_COMMIT'
 echo '        bash nir-pilot-native.sh status'
 echo 'Debian 12 amd64, Python 3.12.16, separate PostgreSQL 15/PostGIS + Redis, loopback only.'; exit 0
fi
[[ $EUID -eq 0 ]] || fail 'Use your authorized root VPS SSH/VNC.'
[[ -r /etc/os-release ]] || fail 'No OS info.'
. /etc/os-release
[[ "$ID" == debian && "$VERSION_ID" == 12 && "$(uname -m)" == x86_64 ]] || fail 'Requires Debian 12 amd64.'
if [[ "$MODE" == status ]]; then
 systemctl --no-pager status mapsurvey-native-web mapsurvey-native-celery mapsurvey-native-redis postgresql@15-mapsurveypilot || true
 curl -fsS --max-time 10 http://127.0.0.1:8000/robots.txt >/dev/null && echo 'Local HTTP health check OK'; exit
fi
[[ "$MODE" == install && "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail 'install requires full lowercase 40-hex immutable commit.'
[[ ! "$(systemctl is-active mapsurvey-pilot-install 2>/dev/null || true)" =~ ^(active|activating)$ ]] || fail 'Original Docker installer active. Stop its unit and let apt unlock; never delete package locks.'
[[ -z "$(dpkg --audit)" ]] || fail 'Interrupted Debian package configuration; inspect and repair normally before trying again.'
ram=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo); disk=$(df -Pk /opt | awk 'NR==2 {print $4}')
[[ "$ram" -ge 1700000 && "$disk" -ge 8388608 ]] || fail 'Need server with approximately 2 GB RAM and 8 GiB+ free disk.'
printf 'RAM %s MiB, free disk %s MiB, vCPU %s\n' "$((ram/1024))" "$((disk/1024))" "$(nproc)"
if [[ ! -e "$BASE/private/source-commit" ]]; then
 for port in "$PGPORT" "$REDISPORT" "$WEBPORT"; do [[ -z "$(ss -H -ltn "sport = :$port")" ]] || fail "Port $port already occupied; no existing services changed."; done
fi
install -d -m 755 "$BASE"; install -d -m 700 "$BASE/private" "$BASE/backups" "$BASE/logs"
exec 9>"$BASE/private/install.lock"; flock -n 9 || fail 'Native installer already running.'
exec > >(tee -a "$BASE/logs/install.log") 2>&1
trap 'rc=$?; printf "\n[MAPSURVEY NATIVE] FAILED at line %s (status %s); no databases deleted. Inspect local log.\n" "$LINENO" "$rc" >&2' ERR
if [[ -f "$BASE/private/source-commit" ]]; then
 [[ "$(cat "$BASE/private/source-commit")" == "$COMMIT" ]] || fail 'Different initialized source commit; not auto-updating.'
else printf '%s\n' "$COMMIT" > "$BASE/private/source-commit"; fi

step 'Debian signed APT repositories only (temporary source list excludes stalled Docker repository)'
# Do not change global apt sources, keys or delete locks. Never use insecure APT flags.
[[ -f /usr/share/keyrings/debian-archive-keyring.gpg ]] || fail 'Debian archive keyring unavailable.'
apt_tmp=$(mktemp -d /var/tmp/mapsurvey-native-apt.XXXXXX); chmod 755 "$apt_tmp"
mkdir -p "$apt_tmp/parts" "$apt_tmp/lists/partial" "$apt_tmp/cache/archives/partial"; chmod -R a+rX "$apt_tmp"
cat > "$apt_tmp/debian.list" <<'APT'
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://deb.debian.org/debian bookworm-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://security.debian.org/debian-security bookworm-security main
APT
chmod 644 "$apt_tmp/debian.list"
APT_OPTIONS=(-o "Dir::Etc::sourcelist=$apt_tmp/debian.list" -o "Dir::Etc::sourceparts=$apt_tmp/parts" -o "Dir::State::lists=$apt_tmp/lists" -o "Dir::Cache=$apt_tmp/cache" -o 'Acquire::Retries=2' -o 'Acquire::https::Timeout=30' -o 'Acquire::http::Timeout=30' -o 'DPkg::Lock::Timeout=120' -o 'APT::Get::List-Cleanup=false' -o 'APT::Update::Error-Mode=any')
if ! apt-get "${APT_OPTIONS[@]}" update -q; then
  step 'Official Debian HTTPS route failed: retry official HTTP mirrors; Debian archive signature/hash verification unchanged'
  # The apt metadata is still authenticated by the pinned Debian archive keyring,
  # plus Valid-Until and package hashes. Never allow insecure/unsigned repositories.
  sed -i 's|https://deb.debian.org/|http://deb.debian.org/|g;s|https://security.debian.org/|http://security.debian.org/|g' "$apt_tmp/debian.list"
  apt-get "${APT_OPTIONS[@]}" update -q
fi
apt-get "${APT_OPTIONS[@]}" install -y --no-install-recommends ca-certificates curl git openssl python3 xz-utils binutils postgresql-15 postgresql-15-postgis-3 postgresql-15-postgis-3-scripts postgresql-client-15 redis-server gdal-bin libgdal32 libproj25

step 'Dedicated non-login app account and persistent folders'
if ! getent passwd "$APP_USER" >/dev/null; then
 useradd --system --user-group --home-dir "$BASE/state" --shell /usr/sbin/nologin "$APP_USER"
else [[ "$(getent passwd "$APP_USER" | cut -d: -f6)" == "$BASE/state" ]] || fail 'Existing account differs; no account modified.'; fi
install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$BASE/state" "$BASE/state/mediafiles"
# If existing source is not exact same, stop rather than overwrite any edits.
step 'Get exact immutable approved fork commit'
if [[ ! -d "$SRC/.git" ]]; then
 [[ ! -e "$SRC" ]] || fail 'Unexpected existing source directory.'
 (umask 022; git init "$SRC"; git -C "$SRC" remote add origin https://github.com/annkamyanenko/mapsurvey.git; GIT_TERMINAL_PROMPT=0 git -C "$SRC" fetch --depth 1 origin "$COMMIT"; git -C "$SRC" checkout --detach FETCH_HEAD)
fi
[[ "$(git -C "$SRC" remote get-url origin)" == https://github.com/annkamyanenko/mapsurvey.git && "$(git -C "$SRC" rev-parse HEAD)" == "$COMMIT" ]] || fail 'Source checkout mismatch.'
[[ -f "$SRC/Pipfile.lock" && -f "$SRC/manage.py" ]] || fail 'Missing Mapsurvey source.'

step 'Python 3.12.16 (upstream lock requires 3.12, NumPy 2.5.4 does not support 3.11)'
PY="$BASE/python/bin/python3.12"
if [[ ! -x "$PY" ]]; then
 [[ ! -e "$BASE/python" ]] || fail 'Partial Python directory; inspect first.'
 archive="$BASE/private/python-3.12.16-standalone.tar.gz"
 pyurl='https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz'
 pysha='482ab7e324d42b0701f9ae88a8a86e9591b84a9a89d69e91d760796474609aad'
 if [[ -f "$archive" ]] || curl --proto '=https' -fL --connect-timeout 15 --max-time 150 --retry 1 "$pyurl" -o "$archive.partial"; then
  if [[ ! -f "$archive" ]]; then mv -- "$archive.partial" "$archive"; fi
  printf '%s  %s\n' "$pysha" "$archive" | sha256sum -c - || fail 'Python standalone hash mismatch; stop, never bypass integrity check.'
  extracted=$(mktemp -d "$BASE/private/python-unpack.XXXXXX")
  tar --no-same-owner -xf "$archive" -C "$extracted"
  [[ -x "$extracted/python/bin/python3.12" ]] || fail 'Python archive layout unexpected.'
  mv "$extracted/python" "$BASE/python"; rmdir "$extracted"; chmod -R a+rX "$BASE/python"
 else
  step 'Binary release unreachable, compile verified official CPython source (can take tens of minutes on 1 vCPU)'
  rm -f -- "$archive.partial"
  tarball="$BASE/private/Python-3.12.16.tar.xz"
  [[ -f "$tarball" ]] || { curl --proto '=https' -fL --connect-timeout 15 --max-time 150 --retry 1 https://www.python.org/ftp/python/3.12.16/Python-3.12.16.tar.xz -o "$tarball.partial"; mv -- "$tarball.partial" "$tarball"; }
  printf '%s  %s\n' 'b5796915dc45ff745cfb4e990a7e7c93d6f546328a102ce31448d69ebc37575c' "$tarball" | sha256sum -c - || fail 'Official Python source hash mismatch.'
  apt-get "${APT_OPTIONS[@]}" install -y --no-install-recommends build-essential pkg-config libssl-dev zlib1g-dev libbz2-dev libreadline-dev libsqlite3-dev libffi-dev liblzma-dev libgdbm-dev libncursesw5-dev uuid-dev tk-dev
  build=$(mktemp -d "$BASE/private/python-build.XXXXXX"); tar --no-same-owner -xf "$tarball" -C "$build"
  (cd "$build/Python-3.12.16"; ./configure --prefix="$BASE/python" --with-ensurepip=install; make -j1; make altinstall)
  chmod -R a+rX "$BASE/python"
 fi
fi
[[ "$("$PY" -c 'import sys; print(".".join(map(str,sys.version_info[:3])))')" == 3.12.16 ]] || fail 'Unexpected Python version.'
"$PY" -c 'import ssl,sqlite3,bz2,lzma,ctypes,venv;print("Python 3.12.16 runtime modules OK")'

step 'Install exact lockfile with hashes, binary wheels only, no pip resolver downgrades'
"$PY" - <<'PYTHON'
import json,pathlib
root=pathlib.Path('/opt/mapsurvey-native')
lock=json.loads((root/'source/Pipfile.lock').read_text())
lines=[]
for name,v in lock['default'].items():
 assert v.get('version','').startswith('==') and v.get('hashes')
 req=name+('['+','.join(v['extras'])+']' if v.get('extras') else '')+v['version']+ ('; '+v['markers'] if v.get('markers') else '')
 lines.append(req+' '+ ' '.join('--hash='+h for h in v['hashes']))
(root/'private/requirements-hashed.txt').write_text('\n'.join(lines)+'\n')
PYTHON
if [[ ! -x "$BASE/venv/bin/python" ]]; then (umask 022; "$PY" -m venv "$BASE/venv"); fi
(umask 022; "$BASE/venv/bin/python" -m pip --isolated install --disable-pip-version-check --no-cache-dir --require-hashes --only-binary=:all: --index-url https://pypi.org/simple -r "$BASE/private/requirements-hashed.txt")
"$BASE/venv/bin/python" -m pip check
chmod -R a+rX "$BASE/venv"

step 'Generate service-local secret files only once'
ENVFILE="$BASE/private/app.env"
if [[ ! -f "$ENVFILE" ]]; then
 key=$(openssl rand -hex 48); dbpass=$(openssl rand -hex 24); redispass=$(openssl rand -hex 24)
 tmp=$(mktemp "$BASE/private/app-env.XXXXXX")
 cat > "$tmp" <<ENV
SECRET_KEY=$key
DEBUG=0
DJANGO_ALLOWED_HOSTS='localhost 127.0.0.1'
SITE_URL=http://127.0.0.1:8000
SQL_ENGINE=django.contrib.gis.db.backends.postgis
SQL_DATABASE=mapsurveypilot
SQL_USER=mapsurvey_pilot
SQL_PASSWORD=$dbpass
SQL_HOST=127.0.0.1
SQL_PORT=55434
DB_CONN_MAX_AGE=30
CELERY_BROKER_URL=redis://:$redispass@127.0.0.1:56379/0
CELERY_RESULT_BACKEND=redis://:$redispass@127.0.0.1:56379/0
REDIS_URL=redis://:$redispass@127.0.0.1:56379/1
CELERY_TASK_ALWAYS_EAGER=False
CLOUDFLARE_TRUSTED=False
USE_S3=FALSE
POSTHOG_PROJECT_KEY=
POSTHOG_SESSION_REPLAY=False
EMAIL_BACKEND=django.core.mail.backends.dummy.EmailBackend
DJANGO_SETTINGS_MODULE=mapsurvey.settings
ENV
 chmod 600 "$tmp"; mv "$tmp" "$ENVFILE"
 printf '%s\n' "$redispass" > "$BASE/private/redis-password"; chmod 600 "$BASE/private/redis-password"
 unset key dbpass redispass
fi
[[ -s "$ENVFILE" && -s "$BASE/private/redis-password" ]] || fail 'Missing private environment; do not generate mismatched credentials for existing DB.'
chmod 600 "$ENVFILE" "$BASE/private/redis-password"
[[ -f "$BASE/private/owner-password" ]] || openssl rand -hex 24 > "$BASE/private/owner-password"; chmod 600 "$BASE/private/owner-password"
app_exec(){ (set -a; . "$ENVFILE"; set +a; export HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u "$APP_USER" --preserve-environment -- "$@"); }
write_once(){ local dest=$1 tmp; tmp=$(mktemp "$BASE/private/generated.XXXXXX");cat > "$tmp";if [[ -e "$dest" ]]; then cmp -s "$dest" "$tmp" || { rm -f "$tmp"; fail "$dest differs; no existing configuration overwritten."; }; rm -f "$tmp"; else mv "$tmp" "$dest"; fi; }

step 'Dedicated PostgreSQL 15 cluster, localhost only, no existing cluster changed'
if ! pg_lsclusters -h | awk '{print $1 "/" $2}' | grep -Fxq "15/$PGCLUSTER"; then
 pg_createcluster 15 "$PGCLUSTER" --port "$PGPORT" --start-conf=auto -- --auth-local=peer --auth-host=scram-sha-256
 printf '%s\n' 15/$PGCLUSTER > "$BASE/private/pg-cluster"
 pg_conftool 15 "$PGCLUSTER" set listen_addresses 127.0.0.1
 # Debian pg_conftool may render dotted IPv4 unquoted; set the actual config literal.
 sed -i "s/^listen_addresses[[:space:]]*=.*/listen_addresses = '127.0.0.1'/" "/etc/postgresql/15/$PGCLUSTER/postgresql.conf"
 pg_conftool 15 "$PGCLUSTER" set shared_buffers '64MB'
 pg_conftool 15 "$PGCLUSTER" set max_connections '20'
 pg_conftool 15 "$PGCLUSTER" set work_mem '2MB'
 pg_conftool 15 "$PGCLUSTER" set maintenance_work_mem '32MB'
 pg_conftool 15 "$PGCLUSTER" set autovacuum_max_workers '1'
 pg_conftool 15 "$PGCLUSTER" set password_encryption scram-sha-256
else [[ "$(cat "$BASE/private/pg-cluster" 2>/dev/null || true)" == "15/$PGCLUSTER" ]] || fail 'Named PG cluster already exists from other work; no changes.'; fi
systemctl daemon-reload; systemctl enable --now "postgresql@15-$PGCLUSTER.service"
pg_isready -h 127.0.0.1 -p "$PGPORT" -d postgres
pgtune=$(runuser -u postgres -- psql -p "$PGPORT" -d postgres -tAc "SHOW listen_addresses;")
[[ "$pgtune" == 127.0.0.1 ]] || fail 'PG listen_addresses not loopback; no public access allowed.'
# Local Unix socket peer login for postgres; password via stdin, not command line.
if [[ "$(runuser -u postgres -- psql -p "$PGPORT" -d postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname='mapsurvey_pilot';")" != 1 ]]; then
 ( . "$ENVFILE"; printf "CREATE ROLE mapsurvey_pilot LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '%s';\n" "$SQL_PASSWORD" ) | runuser -u postgres -- psql --set ON_ERROR_STOP=1 -p "$PGPORT" -d postgres
fi
if [[ "$(runuser -u postgres -- psql -p "$PGPORT" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='mapsurveypilot';")" != 1 ]]; then
 runuser -u postgres -- createdb -p "$PGPORT" -O mapsurvey_pilot mapsurveypilot
fi
runuser -u postgres -- psql -p "$PGPORT" -d mapsurveypilot --set ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS postgis; SELECT postgis_full_version();'

step 'Separate Redis with password and persistent append-only logs'
install -d -m 750 -o redis -g redis "$BASE/redis-data"; install -d -m 755 "$BASE/config"
runuser -u redis -- test -w "$BASE/redis-data" || fail 'Redis dedicated directory is not writable by Redis service user.'
write_once "$BASE/config/redis.conf" <<REDIS
bind 127.0.0.1
port 56379
protected-mode yes
requirepass $(cat "$BASE/private/redis-password")
dir $BASE/redis-data
appendonly yes
save ""
maxmemory 64mb
maxmemory-policy noeviction
logfile ""
REDIS
chown root:redis "$BASE/config/redis.conf"; chmod 640 "$BASE/config/redis.conf"
runuser -u redis -- test -r "$BASE/config/redis.conf" || fail 'Redis config is not readable by Redis service user.'
write_once /etc/systemd/system/mapsurvey-native-redis.service <<UNIT
[Unit]
Description=Mapsurvey private Redis
After=network.target
[Service]
User=redis
Group=redis
ExecStart=/usr/bin/redis-server $BASE/config/redis.conf --daemonize no --supervised no
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$BASE/redis-data
MemoryMax=128M
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/mapsurvey-native-redis.service
systemctl daemon-reload; systemctl enable --now mapsurvey-native-redis.service
for i in $(seq 1 20); do if REDISCLI_AUTH="$(cat "$BASE/private/redis-password")" redis-cli -h 127.0.0.1 -p "$REDISPORT" ping | grep -qx PONG; then break; fi; sleep 1; done
REDISCLI_AUTH="$(cat "$BASE/private/redis-password")" redis-cli -h 127.0.0.1 -p "$REDISPORT" ping | grep -qx PONG

step 'Django migrations and static assets (dedicated user)'
install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$SRC/staticfiles" "$SRC/mediafiles"
runuser -u "$APP_USER" -- test -r "$SRC/manage.py" || fail 'App source is not readable by service account.'
runuser -u "$APP_USER" -- test -x "$BASE/venv/bin/python" || fail 'Python venv not executable by service account.'
runuser -u "$APP_USER" -- test -w "$SRC/staticfiles" || fail 'Static directory not writable during setup.'
runuser -u "$APP_USER" -- test -w "$SRC/mediafiles" || fail 'Media directory not writable by service account.'
runuser -u "$APP_USER" -- test -w "$BASE/state" || fail 'App state directory not writable by service account.' 
app_exec "$BASE/venv/bin/python" manage.py check
app_exec "$BASE/venv/bin/python" manage.py migrate --noinput
app_exec "$BASE/venv/bin/python" manage.py collectstatic --no-input
step 'Install least-privilege systemd services, web port 127.0.0.1 only'
write_once /etc/systemd/system/mapsurvey-native-web.service <<UNIT
[Unit]
Description=Mapsurvey private web server
After=network.target postgresql@15-$PGCLUSTER.service mapsurvey-native-redis.service
Requires=postgresql@15-$PGCLUSTER.service mapsurvey-native-redis.service
[Service]
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$SRC
EnvironmentFile=$ENVFILE
Environment=HOME=$BASE/state
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=$BASE/venv/bin/gunicorn --bind 127.0.0.1:8000 --workers 1 --threads 2 --worker-class mapsurvey.gunicorn_workers.DrainingThreadWorker --timeout 60 --max-requests 300 --max-requests-jitter 60 mapsurvey.wsgi:application
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$BASE/state $SRC/mediafiles
MemoryMax=512M
[Install]
WantedBy=multi-user.target
UNIT
write_once /etc/systemd/system/mapsurvey-native-celery.service <<UNIT
[Unit]
Description=Mapsurvey private Celery worker and beat
After=network.target postgresql@15-$PGCLUSTER.service mapsurvey-native-redis.service
Requires=postgresql@15-$PGCLUSTER.service mapsurvey-native-redis.service
[Service]
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$SRC
EnvironmentFile=$ENVFILE
Environment=HOME=$BASE/state
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=$BASE/venv/bin/celery -A mapsurvey worker --pool=solo --concurrency=1 -B -Q celery,styles -s $BASE/state/celerybeat-schedule --loglevel=info
Restart=on-failure
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$BASE/state $SRC/mediafiles
MemoryMax=512M
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/mapsurvey-native-web.service /etc/systemd/system/mapsurvey-native-celery.service
systemctl daemon-reload; systemd-analyze verify /etc/systemd/system/mapsurvey-native-{web,celery,redis}.service
systemctl enable --now mapsurvey-native-web.service mapsurvey-native-celery.service
for i in $(seq 1 90); do if curl -fsS --max-time 4 http://127.0.0.1:8000/robots.txt >/dev/null 2>&1; then break; fi; sleep 2; done
curl -fsS --max-time 10 http://127.0.0.1:8000/robots.txt >/dev/null
for p in 8000 55434 56379; do
 [[ -n "$(ss -H -ltn "sport = :$p")" ]] || fail "Expected service port $p not listening."
 ss -H -ltn "sport = :$p" | awk '{print $4}' | grep -vx "127.0.0.1:$p" && fail "Unexpected non-loopback listener on $p" || true
done
step 'Private fake map+text survey smoke: authorization, PostGIS, protected exports'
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
app_exec "$BASE/venv/bin/python" -c "$(cat "$BASE/private/pilot-smoke.py")" < "$BASE/private/owner-password"
step 'Host-private PostgreSQL backup and catalog verification'
backup="$BASE/backups/technical-smoke-$(date -u +%Y%m%dT%H%M%SZ).dump"
tmp=$(mktemp "$BASE/backups/.technical-smoke.XXXXXX")
runuser -u postgres -- pg_dump -p "$PGPORT" -d mapsurveypilot -Fc -Z6 > "$tmp"
[[ -s "$tmp" ]] || fail 'Empty backup.'
pg_restore -l "$tmp" >/dev/null; mv "$tmp" "$backup"; chmod 600 "$backup"
step 'Status (no credentials displayed)'
systemctl --no-pager is-active "postgresql@15-$PGCLUSTER.service" mapsurvey-native-web mapsurvey-native-celery mapsurvey-native-redis
free -m; df -h /opt
printf '\n[MAPSURVEY NATIVE] DONE: private loopback only. No public deployment.\n'
printf 'Use SSH tunnel for laptop browser http://127.0.0.1:8000/editor/ ; username pilot-owner; owner password local file /opt/mapsurvey-native/private/owner-password.\nLog: %s/logs/install.log; initial test backup: %s\n' "$BASE" "$backup"
printf 'No research data. Next: HTTPS and actual questionnaire/real phone/map test.\n'
