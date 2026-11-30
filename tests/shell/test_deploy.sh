#!/usr/bin/env bash
#
# tests/shell/test_deploy.sh - Task #243 test suite for deploy.sh
#
# Evidence standard of this suite:
#   - parser lint: bash -n on the script under test
#   - dry-run pins: the plan (file set, defaults, TLS mode) without network I/O
#   - interactive pins: the prompt flow (repo, branch-or-hash, credentials)
#     driven over a real stdin, exactly as an operator would answer
#   - E2E pins: a REAL FTP server (pyftpdlib on 127.0.0.1) in plain and
#     TLS mode; the uploaded tree is byte-compared against the fixture repo
#   - negative pins: bad ref, bad repo, wrong password, unknown option,
#     closed stdin, and the password never appears in logs or on disk
#
# Usage:  tests/shell/test_deploy.sh
# Env:    PYTHON3 (default python3)  OPENSSL (default openssl)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
DEPLOY="$ROOT/deploy.sh"
PYTHON3=${PYTHON3:-python3}
OPENSSL=${OPENSSL:-openssl}

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/rws-deploy-tests.XXXXXX")
PASS=0
FAIL=0
FAILED_NAMES=""

cleanup() {
    [ -n "${FTPD_PID:-}" ] && kill "$FTPD_PID" 2>/dev/null
    rm -rf "$SANDBOX"
    return 0
}
trap cleanup EXIT

# --- tiny TAP-ish framework ----------------------------------------------

ok()   { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
notok(){ FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES
  - $1"; printf 'not ok - %s\n' "$1"; }

assert_eq()      { # NAME GOT WANT
    if [ "$2" = "$3" ]; then ok "$1"; else notok "$1 (got: '$2' want: '$3')"; fi
}
assert_contains()  { # NAME HAYSTACK NEEDLE
    case $2 in *"$3"*) ok "$1" ;; *) notok "$1 (missing: '$3')";; esac
}
assert_absent()    { # NAME HAYSTACK NEEDLE
    case $2 in *"$3"*) notok "$1 (unexpected: '$3')";; *) ok "$1";; esac
}
assert_file()      { # NAME PATH
    if [ -f "$2" ]; then ok "$1"; else notok "$1 (file missing: $2)"; fi
}
assert_no_file()   { # NAME PATH
    if [ -e "$2" ]; then notok "$1 (unexpectedly present: $2)"; else ok "$1"; fi
}

# --- fixture repository ---------------------------------------------------
# develop (default branch) at commit2; commit1 is kept for hash-mode tests.

build_fixture() {
    FIX="$SANDBOX/fixture-repo"
    git init --quiet "$FIX"
    git -C "$FIX" symbolic-ref HEAD refs/heads/develop
    git -C "$FIX" config user.email t@example.com
    git -C "$FIX" config user.name Tester
    printf 'server v1\n'  > "$FIX/index.php"
    printf 'agent\n'      > "$FIX/agent.php"
    mkdir -p "$FIX/data"
    printf 'deny all\n'   > "$FIX/data/.htaccess"
    printf 'space file\n' > "$FIX/with space.txt"
    printf 'readme\n'     > "$FIX/README.md"
    git -C "$FIX" add -A
    git -C "$FIX" commit --quiet -m "fixture commit1"
    HASH1=$(git -C "$FIX" rev-parse --short=7 HEAD)
    printf 'server v2\n' > "$FIX/index.php"
    git -C "$FIX" add -A
    git -C "$FIX" commit --quiet -m "fixture commit2"
    # untracked junk that must NEVER ride along on a deploy
    printf 'junk\n' > "$FIX/build.o"
    printf 'junk\n' > "$FIX/core"
    printf 'junk\n' > "$FIX/untracked-notes.txt"
}

# --- FTP harness (pyftpdlib, 127.0.0.1, OS-assigned port) ------------------

FTPD_PID=""

# the harness FTP server: args MODE HOME PORTFILE LOGFILE CERTFILE KEYFILE
cat > "$SANDBOX/ftp-server.py" <<'FTPEOF'
import logging, sys
logging.basicConfig(filename=sys.argv[4], level=logging.DEBUG,
                    format="%(asctime)s %(message)s")
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.servers import FTPServer
mode, home, portfile, logfile = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
auth = DummyAuthorizer()
auth.add_user("deployer", "s3cretpw", home, perm="elradfmwMT")
if mode == "tls":
    from pyftpdlib.handlers import TLS_FTPHandler as H
    H.certfile = sys.argv[5]
    H.keyfile = sys.argv[6]
    H.tls_control_channel = True
    H.tls_data_channel = True
else:
    from pyftpdlib.handlers import FTPHandler as H
H.authorizer = auth
H.passive_ports = range(41000, 41200)
srv = FTPServer(("127.0.0.1", 0), H)
with open(portfile, "w") as f:
    f.write(str(srv.socket.getsockname()[1]))
print("READY", flush=True)
srv.serve_forever(timeout=0.5)
FTPEOF

if [ "$($OPENSSL version 2>/dev/null | wc -l)" -ge 1 ]; then
    "$OPENSSL" req -x509 -newkey rsa:2048 -keyout "$SANDBOX/ftp-key.pem" \
        -out "$SANDBOX/ftp-cert.pem" -days 2 -nodes -subj '/CN=localhost' >/dev/null 2>&1 \
        && ok "S0 TLS certificate generated for the TLS scenarios" \
        || notok "S0 TLS certificate generation failed (TLS scenarios will fail)"
else
    notok "S0 openssl unavailable (TLS scenarios will fail)"
fi

start_ftp() { # start_ftp MODE(plain|tls) HOME LOGFILE -> $FTP_PORT set
    _mode=$1; _home=$2; _log=$3
    mkdir -p "$_home"
    "$PYTHON3" "$SANDBOX/ftp-server.py" "$_mode" "$_home" \
        "$SANDBOX/ftp.port" "$_log" "$SANDBOX/ftp-cert.pem" "$SANDBOX/ftp-key.pem" \
        > "$SANDBOX/ftp-server.out" 2>&1 &
    FTPD_PID=$!
    _tries=0
    while [ ! -s "$SANDBOX/ftp.port" ] && [ $_tries -lt 50 ]; do
        sleep 0.1
        _tries=$((_tries + 1))
    done
    FTP_PORT=$(cat "$SANDBOX/ftp.port" 2>/dev/null)
    rm -f "$SANDBOX/ftp.port"
    [ -n "$FTP_PORT" ]
}

kill_ftp() {
    [ -n "$FTPD_PID" ] && kill "$FTPD_PID" 2>/dev/null
    FTPD_PID=""
    return 0
}

server_log_has_auth() { # 0 when the log shows an explicit AUTH handshake
    grep -q 'AUTH TLS\|AUTH SSL' "$1" 2>/dev/null
}

# --- shared fixtures ------------------------------------------------------

EXPECT_LIST="README.md
agent.php
data/.htaccess
index.php
with space.txt"

count_plan_puts() { # count PUT lines in a plan text
    printf '%s\n' "$1" | grep -c '^PUT '
}

plan_has_all_files() { # plan_has_all_files PLAN -> 0 when every expected file has a PUT line
    _plan=$1
    printf '%s\n' "$EXPECT_LIST" | while IFS= read -r _f; do
        printf '%s\n' "$_plan" | grep -Fq "PUT $_f ->" || exit 1
    done
    [ $? -eq 0 ] && return 0 || return 1
}

verify_server_tree() { # verify_server_tree HOME COMMIT-ish -> 0 when byte-exact
    _home=$1
    _commit=$2
    mkdir -p "$SANDBOX/expected.$$"
    git -C "$FIX" archive "$_commit" | tar -x -C "$SANDBOX/expected.$$" 2>/dev/null
    find "$SANDBOX/expected.$$" -type f | while IFS= read -r _f; do
        _rel=${_f#"$SANDBOX/expected.$$/"}
        cmp -s "$_f" "$_home/htdocs/$_rel" || exit 1
    done
    if [ $? -ne 0 ]; then return 1; fi
    # no extras on the server: every uploaded file must exist in the expected set
    ( cd "$_home" && find . -type f ) | sed 's|^\./htdocs/||; s|^\./||' | while IFS= read -r _rel; do
        [ -z "$_rel" ] && continue
        [ -f "$SANDBOX/expected.$$/$_rel" ] || exit 1
    done
    [ $? -eq 0 ] || return 1
    rm -rf "$SANDBOX/expected.$$"
    return 0
}

# ==========================================================================
# S0. prerequisites: the harness pieces the suite itself depends on
# ==========================================================================

echo "# Task #243 deploy.sh test suite"

if ! "$PYTHON3" -c "from pyftpdlib.authorizers import DummyAuthorizer; from pyftpdlib.handlers import FTPHandler; from pyftpdlib.servers import FTPServer" 2>/dev/null; then
    printf 'BAIL: pyftpdlib is required for the E2E scenarios (pip install pyftpdlib)\n'
    exit 1
fi
ok "S0 pyftpdlib available for the local FTP server"

if "$PYTHON3" -c "from pyftpdlib.handlers import TLS_FTPHandler" 2>/dev/null; then
    ok "S0 pyftpdlib TLS handler available"
else
    notok "S0 pyftpdlib TLS handler available (TLS scenarios will fail)"
fi

# ==========================================================================
# S1. parser lint
# ==========================================================================

bash -n "$DEPLOY" && ok "S1 bash -n deploy.sh" || notok "S1 bash -n deploy.sh"

# ==========================================================================
# S2. help
# ==========================================================================

HELP_OUT=$(timeout 15 "$DEPLOY" --help </dev/null 2>&1); HELP_RC=$?
assert_eq "S2 --help exit code" "$HELP_RC" "0"
assert_contains "S2 --help documents the prompts" "$HELP_OUT" "credentials"
assert_contains "S2 --help documents FTPS default" "$HELP_OUT" "explicit FTPS"

# ==========================================================================
# S3. dry-run with full flags: plan shape, tracked set, TLS default
# ==========================================================================

build_fixture

PLAN=$(timeout 30 "$DEPLOY" --dry-run --repo "$FIX" --ref develop \
        --ftp-host ftp.example.net --ftp-dir /htdocs/ </dev/null 2>/dev/null)
assert_eq "S3 dry-run exit code" "$?" "0"
assert_contains "S3 PLAN header present" "$PLAN" "PLAN repo="
assert_contains "S3 PLAN carries the ref" "$PLAN" "ref=develop"
assert_contains "S3 PLAN carries the normalized dir" "$PLAN" "dir=htdocs"
assert_contains "S3 PLAN pins TLS on by default" "$PLAN" "tls=yes"
assert_eq "S3 PLAN PUT count equals tracked files" "$(count_plan_puts "$PLAN")" "5"
if plan_has_all_files "$PLAN"; then ok "S3 PLAN covers every tracked file"; else notok "S3 PLAN covers every tracked file"; fi
assert_absent "S3 PLAN excludes .git" "$PLAN" "PUT .git/"
assert_absent "S3 PLAN excludes untracked junk" "$PLAN" "build.o"
assert_absent "S3 PLAN excludes untracked notes" "$PLAN" "untracked-notes.txt"
assert_absent "S3 PLAN leaks no password" "$PLAN" "s3cretpw"

# ==========================================================================
# S4. dry-run via prompts: empty answers fall back to the documented defaults
# ==========================================================================

PLAN2=$(printf '%s\n\n\n\n' "$FIX" | timeout 30 "$DEPLOY" --dry-run 2>/dev/null)
assert_eq "S4 prompt-mode dry-run exit code" "$?" "0"
assert_contains "S4 default ref applied" "$PLAN2" "ref=develop"
assert_contains "S4 default host is ftpupload.net" "$PLAN2" "host=ftpupload.net"
assert_contains "S4 default remote dir is htdocs" "$PLAN2" "dir=htdocs"
assert_eq "S4 prompt-mode PUT count" "$(count_plan_puts "$PLAN2")" "5"

# ==========================================================================
# S5. dry-run hash mode: a commit hash selects that commit
# ==========================================================================

PLAN3=$(timeout 30 "$DEPLOY" --dry-run --repo "$FIX" --ref "$HASH1" \
        --ftp-host ftp.example.net --ftp-dir htdocs </dev/null 2>/dev/null)
assert_eq "S5 hash-mode dry-run exit code" "$?" "0"
assert_contains "S5 PLAN carries the hash ref" "$PLAN3" "ref=$HASH1"
assert_eq "S5 hash-mode PUT count" "$(count_plan_puts "$PLAN3")" "5"

# ==========================================================================
# S6. dry-run --no-tls pins the TLS switch
# ==========================================================================

PLAN4=$(timeout 30 "$DEPLOY" --dry-run --repo "$FIX" --ref develop --no-tls \
        --ftp-host ftp.example.net --ftp-dir htdocs </dev/null 2>/dev/null)
assert_contains "S6 --no-tls reflected in the plan" "$PLAN4" "tls=no"

# ==========================================================================
# S7. negative: usage errors
# ==========================================================================

OUT=$(timeout 15 "$DEPLOY" --frobnicate </dev/null 2>&1); assert_eq "S7 unknown option exit" "$?" "64"
assert_contains "S7 unknown option message" "$OUT" "unknown option"

OUT=$(timeout 15 "$DEPLOY" --dry-run --repo "$FIX" --ref develop </dev/null 2>&1)
assert_eq "S7 closed-stdin exit (host unanswerable)" "$?" "64"
assert_contains "S7 closed-stdin message names the ask" "$OUT" "no interactive input available"

OUT=$(printf '%s\n\n\n\n\n' "$FIX" | timeout 15 "$DEPLOY" 2>&1); RC=$?
# live mode needs credentials; empty password answer -> usage error
assert_eq "S7 empty password answer exit" "$RC" "64"
assert_contains "S7 empty password message" "$OUT" "password cannot be empty"

# ==========================================================================
# S8. negative: bad ref and bad repo (dies before any upload)
# ==========================================================================

OUT=$(timeout 30 "$DEPLOY" --dry-run --repo "$FIX" --ref no-such-branch \
        --ftp-host ftp.example.net </dev/null 2>&1); RC=$?
assert_eq "S8 bad ref exit" "$RC" "67"
assert_contains "S8 bad ref message" "$OUT" "neither a branch nor a commit"

OUT=$(timeout 30 "$DEPLOY" --dry-run --repo "$SANDBOX/no-such-repo" --ref develop \
        --ftp-host ftp.example.net </dev/null 2>&1); RC=$?
assert_eq "S8 bad repo exit" "$RC" "66"

# ==========================================================================
# S9. E2E over real FTP (plain server) with the interactive prompt flow
# ==========================================================================

mkdir -p "$SANDBOX/ftphome-plain"
if start_ftp plain "$SANDBOX/ftphome-plain" "$SANDBOX/ftp-plain.log"; then
    # full interactive flow: repo, ref(empty->default), host, user, pass, dir, confirm
    OUT=$(printf '%s\n\n%s\n%s\n%s\n%s\n%s\n' \
            "$FIX" "127.0.0.1" "deployer" "s3cretpw" "htdocs" "y" \
            | timeout 60 "$DEPLOY" --no-tls --ftp-port "$FTP_PORT" 2>&1); RC=$?
    assert_eq "S9 interactive E2E (plain FTP) exit" "$RC" "0"
    assert_contains "S9 DONE summary" "$OUT" "DONE: uploaded 5 file(s)"
    assert_contains "S9 default ref used in the deploy line" "$OUT" "@develop ->"
    assert_absent "S9 password never echoed" "$OUT" "s3cretpw"
    if verify_server_tree "$SANDBOX/ftphome-plain" develop; then
        ok "S9 server tree byte-identical to the fixture tip"
    else
        notok "S9 server tree byte-identical to the fixture tip"
    fi
    assert_no_file "S9 untracked junk never uploaded" "$SANDBOX/ftphome-plain/htdocs/build.o"
    assert_no_file "S9 no .git directory uploaded" "$SANDBOX/ftphome-plain/htdocs/.git"
    assert_absent "S9 password absent from the server log" "$(cat "$SANDBOX/ftp-plain.log" 2>/dev/null)" "s3cretpw"
else
    notok "S9 FTP server failed to start"
fi
kill_ftp

# ==========================================================================
# S10. E2E with flags over real FTPS (TLS server) - the secure default
# ==========================================================================

mkdir -p "$SANDBOX/ftphome-tls"
if start_ftp tls "$SANDBOX/ftphome-tls" "$SANDBOX/ftp-tls.log"; then
    OUT=$(timeout 60 "$DEPLOY" --repo "$FIX" --ref develop \
            --ftp-host 127.0.0.1 --ftp-port "$FTP_PORT" \
            --ftp-user deployer --ftp-pass s3cretpw --ftp-dir htdocs \
            --insecure-tls --keep-workdir --yes </dev/null 2>&1); RC=$?
    assert_eq "S10 E2E FTPS (TLS server) exit" "$RC" "0"
    assert_contains "S10 DONE summary" "$OUT" "DONE: uploaded 5 file(s)"
    if verify_server_tree "$SANDBOX/ftphome-tls" develop; then
        ok "S10 FTPS server tree byte-identical"
    else
        notok "S10 FTPS server tree byte-identical"
    fi
    if server_log_has_auth "$SANDBOX/ftp-tls.log"; then
        ok "S10 control channel used an explicit AUTH (TLS) handshake"
    else
        notok "S10 control channel used an explicit AUTH (TLS) handshake"
    fi
    KEPT=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | tail -1)
    if [ -n "$KEPT" ] && [ -d "$KEPT" ]; then
        assert_file "S10 --keep-workdir keeps the clone" "$KEPT/src/.git/HEAD"
        assert_absent "S10 password never on disk (kept workdir)" \
            "$(grep -r 's3cretpw' "$KEPT" 2>/dev/null)" "s3cretpw"
        rm -rf "$KEPT"
    else
        notok "S10 --keep-workdir keeps the clone (no workdir found)"
    fi
else
    notok "S10 TLS FTP server failed to start"
fi
kill_ftp

# ==========================================================================
# S11. E2E hash mode: deploying an OLDER commit ships the OLDER content
# ==========================================================================

mkdir -p "$SANDBOX/ftphome-hash"
if start_ftp plain "$SANDBOX/ftphome-hash" "$SANDBOX/ftp-hash.log"; then
    OUT=$(timeout 60 "$DEPLOY" --repo "$FIX" --ref "$HASH1" --no-tls \
            --ftp-host 127.0.0.1 --ftp-port "$FTP_PORT" \
            --ftp-user deployer --ftp-pass s3cretpw --ftp-dir htdocs \
            --yes </dev/null 2>&1); RC=$?
    assert_eq "S11 hash-mode E2E exit" "$RC" "0"
    if grep -q 'server v1' "$SANDBOX/ftphome-hash/htdocs/index.php" 2>/dev/null; then
        ok "S11 server got the OLD commit content (hash resolution)"
    else
        notok "S11 server got the OLD commit content (hash resolution)"
    fi
else
    notok "S11 FTP server failed to start"
fi
kill_ftp

# ==========================================================================
# S12. negative: wrong password fails the deploy, keeps evidence
# ==========================================================================

if start_ftp plain "$SANDBOX/ftphome-badpw" "$SANDBOX/ftp-badpw.log"; then
    DIRS_BEFORE=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | wc -l)
    OUT=$(timeout 60 "$DEPLOY" --repo "$FIX" --ref develop --no-tls \
            --ftp-host 127.0.0.1 --ftp-port "$FTP_PORT" \
            --ftp-user deployer --ftp-pass WRONG-PASSWORD --ftp-dir htdocs \
            --yes </dev/null 2>&1); RC=$?
    assert_eq "S12 wrong-password exit" "$RC" "68"
    assert_contains "S12 wrong-password reports failure" "$OUT" "failed to upload"
    assert_contains "S12 wrong-password keeps evidence dir" "$OUT" "clone kept for diagnosis"
    DIRS_AFTER=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | wc -l)
    assert_eq "S12 failure keeps exactly one workdir" "$DIRS_AFTER" "$((DIRS_BEFORE + 1))"
    BADPW_DIR=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | tail -1)
    assert_file "S12 upload error log kept" "$BADPW_DIR/upload-errors.log"
    assert_absent "S12 wrong password itself never logged" \
        "$(cat "$BADPW_DIR/upload-errors.log" 2>/dev/null)" "WRONG-PASSWORD"
    rm -rf "$BADPW_DIR"
else
    notok "S12 FTP server failed to start"
fi
kill_ftp

# ==========================================================================
# S13. cleanup: a normal run leaves no workdir behind
# ==========================================================================

DIRS_BEFORE=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | wc -l)
timeout 60 "$DEPLOY" --dry-run --repo "$FIX" --ref develop \
    --ftp-host ftp.example.net </dev/null >/dev/null 2>&1
DIRS_AFTER=$(ls -d "${TMPDIR:-/tmp}"/rws-deploy.* 2>/dev/null | wc -l)
assert_eq "S13 dry-run leaves no workdir" "$DIRS_AFTER" "$DIRS_BEFORE"

# ==========================================================================
# Summary
# ==========================================================================

printf '\n# result: %d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    printf '# failed pins:%s\n' "$FAILED_NAMES"
    exit 1
fi
exit 0
