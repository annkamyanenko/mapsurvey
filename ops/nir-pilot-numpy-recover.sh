#!/usr/bin/env bash
# One-time native pilot recovery: incompatible X86_V2 NumPy wheel -> exact SSE3-baseline wheel.
# No changes to secrets, apt, database config, original lockfile, source checkout or public access.
# Resume only the checksum-verified original installer's final Django/service/smoke/backup tail.
set -Eeuo pipefail
umask 077
BASE=/opt/mapsurvey-native
SRC=$BASE/source
APP_USER=mapsurvey-pilot
PGCLUSTER=mapsurveypilot
PGPORT=55434
REDISPORT=56379
WEBPORT=8000
ENVFILE=$BASE/private/app.env
COMMIT=f242ab1a39bba10e6af1ca50cc2e5ce31ff93370
ORIGINAL_SHA=482f51257bb3db2cd20ef303bd72805ffc67116a12ef30ccf9de77d598c78c74
WHEEL_SHA=0d8163f43acde9a73c2a33605353a4f1bc4798745a8b1d73183b28e5b435ae28
fail(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
step(){ printf '\n[MAPSURVEY NUMPY RECOVERY] %s\n' "$*"; }
if [[ ${1:-} == --help ]]; then echo 'Usage: bash nir-pilot-numpy-recover.sh [path-to-reviewed-native-v2-script]'; exit 0; fi
[[ $# -le 1 ]] || fail 'At most one optional path to the reviewed original installer.'
[[ $EUID -eq 0 ]] || fail 'Use authorized root terminal.'
[[ -f "$BASE/private/source-commit" && "$(cat "$BASE/private/source-commit")" == "$COMMIT" ]] || fail 'Existing deployment source marker does not match expected immutable commit.'
[[ -d "$SRC/.git" && "$(git -C "$SRC" rev-parse HEAD)" == "$COMMIT" ]] || fail 'Existing checkout does not match expected immutable commit.'
[[ -s "$ENVFILE" && -s "$BASE/private/owner-password" && -s "$BASE/private/redis-password" ]] || fail 'Original private credentials missing; no credentials regenerated.'
[[ -x "$BASE/venv/bin/python" ]] || fail 'Existing venv missing.'
[[ "$("$BASE/venv/bin/python" -c 'import sys; print(".".join(map(str, sys.version_info[:3])))')" == 3.12.16 ]] || fail 'Expected CPython 3.12.16.'
exec 9>"$BASE/private/install.lock"; flock -n 9 || fail 'Native installer/recovery still running.'
exec > >(tee -a "$BASE/logs/numpy-recovery.log") 2>&1
trap 'rc=$?; printf "\n[MAPSURVEY NUMPY RECOVERY] FAILED at line %s (status %s); no databases, secrets or original lockfile removed.\n" "$LINENO" "$rc" >&2' ERR
systemctl is-active --quiet "postgresql@15-$PGCLUSTER.service" || fail 'Existing PostgreSQL service not active.'
systemctl is-active --quiet mapsurvey-native-redis.service || fail 'Existing Redis service not active.'
for service in mapsurvey-native-web mapsurvey-native-celery; do
 if systemctl is-active --quiet "$service.service"; then fail "$service already running; stop the dedicated service first before replacing NumPy."; fi
done
flags=" $(awk -F: '/^flags[[:space:]]*:/ {print $2; exit}' /proc/cpuinfo) "
[[ "$flags" == *' sse '* && "$flags" == *' sse2 '* && ( "$flags" == *' pni '* || "$flags" == *' sse3 '* ) ]] || fail 'Target lacks SSE/SSE2/SSE3 needed by known NumPy 2.3.5 wheel. Do not mask CPU feature detection.'

step 'Verify original installer SHA256 and extract only audited final tail'
reviewed=${1:-/root/nir-pilot-native.sh}
if [[ ! -f "$reviewed" ]]; then
 [[ $# -eq 0 ]] || fail 'Explicit original installer path not found.'
 reviewed="$BASE/private/reviewed-native-v2.sh"
 if [[ ! -f "$reviewed" ]]; then
   curl --proto '=https' -fsSL --connect-timeout 15 --max-time 60 "https://raw.githubusercontent.com/annkamyanenko/mapsurvey/$COMMIT/ops/nir-pilot-native.sh" -o "$reviewed.partial"
   printf '%s  %s\n' "$ORIGINAL_SHA" "$reviewed.partial" | sha256sum -c - || fail 'Downloaded original installer checksum mismatch.'
   mv "$reviewed.partial" "$reviewed"; chmod 600 "$reviewed"
 fi
fi
printf '%s  %s\n' "$ORIGINAL_SHA" "$reviewed" | sha256sum -c - || fail 'Original installer checksum mismatch.'
marker="step 'Django migrations and static assets (dedicated user)'"
[[ "$(grep -Fxc "$marker" "$reviewed")" == 1 ]] || fail 'Audited resume marker missing or ambiguous.'
resume="$BASE/private/reviewed-native-v2-resume.sh"
awk -v marker="$marker" '$0==marker{emit=1} emit{print}' "$reviewed" > "$resume.tmp"
bash -n "$resume.tmp"
# Exact original tail starts AFTER all apt/Python/pip/database/Redis setup.
[[ "$(head -n1 "$resume.tmp")" == "$marker" ]] || fail 'Invalid extracted resume tail.'
if grep -Eq '^apt-get |pip .*install|^pg_createcluster |^git ' "$resume.tmp"; then fail 'Unexpected setup command in tail; inspect.'; fi
mv "$resume.tmp" "$resume"; chmod 600 "$resume"

step 'Install one PyPI NumPy 2.3.5 wheel with exact SHA256, no dependency changes'
# NumPy 2.4 release notes explicitly raised x86 baseline to X86_V2.
# The official CPython 3.12 x86_64 manylinux_2_27/2_28 NumPy 2.3.5 wheel
# has baseline SSE/SSE2/SSE3, verified by import on independent test environment.
# pandas 2.3.3 metadata for Python >=3.12: numpy>=1.26.0.
cat > "$BASE/private/numpy-compatibility.requirements.txt" <<REQ
numpy==2.3.5 --hash=sha256:$WHEEL_SHA
REQ
chmod 600 "$BASE/private/numpy-compatibility.requirements.txt"
current=$("$BASE/venv/bin/python" -c 'import importlib.metadata as m; print(m.version("numpy"))')
[[ "$current" == 2.5.4 || "$current" == 2.3.5 ]] || fail "Unexpected installed NumPy $current; no package changed."
orig_lock_sha=$(sha256sum "$SRC/Pipfile.lock" | awk '{print $1}')
[[ -s "$BASE/private/requirements-hashed.txt" ]] || fail 'Original generated requirements file missing.'
# Preserve original lock for reproducibility; make explicit effective deployment requirements separately.
"$BASE/venv/bin/python" - <<'PYTHON'
from pathlib import Path
root=Path('/opt/mapsurvey-native/private')
original=(root/'requirements-hashed.txt').read_text()
rows=original.splitlines()
indices=[i for i,line in enumerate(rows) if (line.startswith('numpy==2.5.4 ') or line.startswith('numpy==2.5.4;'))]
assert len(indices)==1, 'Expected exactly one original locked NumPy 2.5.4 requirement'
rows[indices[0]]='numpy==2.3.5 --hash=sha256:0d8163f43acde9a73c2a33605353a4f1bc4798745a8b1d73183b28e5b435ae28'
(root/'requirements-effective-x86-compat.txt').write_text('\n'.join(rows)+'\n')
PYTHON
(umask 022; "$BASE/venv/bin/python" -m pip --isolated install --disable-pip-version-check --no-cache-dir --require-hashes --only-binary=:all: --no-deps --force-reinstall --index-url https://pypi.org/simple -r "$BASE/private/numpy-compatibility.requirements.txt")
"$BASE/venv/bin/python" -m pip check
"$BASE/venv/bin/python" - <<'PYTHON'
import numpy as np,pandas as pd,io
from numpy._core._multiarray_umath import __cpu_baseline__
assert np.__version__=='2.3.5' and pd.__version__=='2.3.3'
assert set(__cpu_baseline__)=={'SSE','SSE2','SSE3'}, __cpu_baseline__
assert np.dot([1,2],[3,4])==11
csv=pd.DataFrame({'session_id':[1,1],'lon':[55.1,55.12],'lat':[51.75,51.76],'comment':['a','b']}).to_csv(index=False)
assert len(pd.read_csv(io.StringIO(csv)))==2
print('PASS: actual target CPU NumPy',np.__version__,'baseline',__cpu_baseline__,'+ pandas',pd.__version__,'arithmetic and CSV roundtrip.')
PYTHON
[[ "$(sha256sum "$SRC/Pipfile.lock" | awk '{print $1}')" == "$orig_lock_sha" ]] || fail 'Original source lockfile unexpectedly changed.'
cat > "$BASE/private/numpy-compatibility-exception.txt" <<RECORD
One-package controlled local deployment exception, recorded $(date -u +%FT%TZ).
Source: $COMMIT; original Pipfile.lock SHA256: $orig_lock_sha (unchanged).
Original lock NumPy 2.5.4 requires X86_V2, unavailable on this VPS.
Effective NumPy 2.3.5; official cp312-cp312-manylinux_2_27_x86_64.manylinux_2_28_x86_64 wheel.
SHA256 $WHEEL_SHA; installed --require-hashes --only-binary=:all: --no-deps.
Actual target import/arithmetic/pandas CSV and pip check passed.
Keep this one-package pin for this hardware. Do not rerun original full installer or regenerate and install original lock (would restore incompatible 2.5.4).
Effective requirements: $BASE/private/requirements-effective-x86-compat.txt
Reference: https://numpy.org/doc/stable/release/2.4.0-notes.html
Package metadata: https://pypi.org/pypi/numpy/2.3.5/json and https://pypi.org/pypi/pandas/2.3.3/json
RECORD
chmod 600 "$BASE/private/requirements-effective-x86-compat.txt" "$BASE/private/numpy-compatibility-exception.txt"

# Definitions copied verbatim from original reviewed v2 preamble (no secret output).
app_exec(){ (set -a; . "$ENVFILE"; set +a; export HOME="$BASE/state" PATH="$BASE/venv/bin:/usr/sbin:/usr/bin:/sbin:/bin" PYTHONDONTWRITEBYTECODE=1; cd "$SRC"; runuser -u "$APP_USER" --preserve-environment -- "$@"); }
write_once(){ local dest=$1 tmp; tmp=$(mktemp "$BASE/private/generated.XXXXXX");cat > "$tmp";if [[ -e "$dest" ]]; then cmp -s "$dest" "$tmp" || { rm -f "$tmp"; fail "$dest differs; no existing configuration overwritten."; }; rm -f "$tmp"; else mv "$tmp" "$dest"; fi; }
step 'Resume verified original final tail only; no reinstall or database reset'
# This executes bytes extracted solely from the locally SHA-verified immutable original.
# shellcheck disable=SC1090
source "$resume"
