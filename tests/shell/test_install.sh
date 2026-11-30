#!/usr/bin/env bash
#
# tests/shell/test_install.sh - Task #249 test suite for install.php
#
# Evidence standard of this suite:
#   - parser lint: php -l on the installer
#   - bootstrap pin: a docroot holding ONLY install.php serves the step-1
#     source form (GitHub branch default + zip upload), CSRF-carrying
#   - E2E pins: the FULL flow over a real php -S server - zip upload
#     (offline), config.php written with a fresh high-entropy agent_token,
#     admin account created through the app's own SQLite schema, the done
#     page, and the installer GONE (self-delete)
#   - contract pins: only-works-on-first-run (404 after success; the lock
#     file + refuse gate when the unlink is refused), the partial-install
#     resume (config.php exists, admin missing - and config.php is never
#     rewritten), error pages carry details + the restart link, and the
#     zip-slip guard rejects an archive that escapes the web root
#   - the GitHub source route is pinned for the bad-reference error (and
#     skipped honestly when the sandbox has no outbound connectivity)
#
# Usage:  tests/shell/test_install.sh
# Env:    PHP (default php)  CURL (default curl)
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PHP=${PHP:-php}
CURL=${CURL:-curl}
# One PHP-side SQL runner (no sqlite3 CLI is assumed anywhere): PHPQ DB "SQL"
PHPQ() { "$PHP" -r '$p = new PDO("sqlite:" . $argv[1]); echo $p->query($argv[2])->fetchColumn();' "$1" "$2"; }
INSTALLER="$ROOT/install.php"

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/rws-install-tests.XXXXXX")
PASS=0
FAIL=0
FAILED_NAMES=""
SRV_PID=""

cleanup() {
    [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
    rm -rf "$SANDBOX"
    return 0
}
trap cleanup EXIT

# --- tiny TAP-ish framework (same shape as test_deploy.sh) -------------------

ok()   { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
notok(){ FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES
  - $1"; printf 'not ok - %s\n' "$1"; }

assert_eq()        { if [ "$2" = "$3" ]; then ok "$1"; else notok "$1 (got: '$2' want: '$3')"; fi; }
assert_contains()  { if [[ "$2" == *"$3"* ]]; then ok "$1"; else notok "$1 (missing: '$3')"; fi; }
assert_absent()     { if [[ "$2" == *"$3"* ]]; then notok "$1 (unexpected: '$3')"; else ok "$1"; fi; }
assert_file()      { if [ -f "$2" ]; then ok "$1"; else notok "$1 (file missing: $2)"; fi; }
assert_no_file()   { if [ -e "$2" ]; then notok "$1 (unexpectedly present: $2)"; else ok "$1"; fi; }

# --- helpers ------------------------------------------------------------------

# One server, many install roots: the docroot is the sandbox parent and every
# test group lives in its own subdirectory (install.php resolves __DIR__, so
# each group installs into ITS directory).
PORT=""
BASE=""
start_server() {
    # A fresh port per run (a stale server from an earlier run must never
    # answer for THIS sandbox), and the readiness probe fetches a file the
    # sandbox actually holds - a bare / can 200 from anything.
    PORT=$((20000 + RANDOM % 20000))
    printf 'probe-%s\n' "$PORT" > "$SANDBOX/probe.txt"
    BASE_CHECK="http://127.0.0.1:$PORT/probe.txt"
    "$PHP" -S "127.0.0.1:$PORT" -t "$SANDBOX" >/dev/null 2>&1 &
    SRV_PID=$!
    for _ in $(seq 1 40); do
        if "$CURL" -s -f "$BASE_CHECK" 2>/dev/null | grep -q "probe-$PORT"; then break; fi
        sleep 0.25
    done
    if ! "$CURL" -s -f "$BASE_CHECK" 2>/dev/null | grep -q "probe-$PORT"; then
        echo "server did not start" >&2
        exit 1
    fi
    BASE="http://127.0.0.1:$PORT"
}

COOKIES="$SANDBOX/cookies.jar"

# GETs a group's installer page and echoes the body.
get_page() {  # GROUP
    "$CURL" -s -b "$COOKIES" -c "$COOKIES" -w '\n__HTTP__%{http_code}' "$BASE/$1/install.php"
}

# Extracts the CSRF token from a page body.
csrf_of() { printf '%s' "$1" | grep -o 'name="csrf" value="[^"]*"' | head -1 | sed 's/.*value="//;s/"//'; }

# Extracts the trailing HTTP status marker.
status_of() { printf '%s' "$1" | grep -o '__HTTP__[0-9]*$' | sed 's/__HTTP__//'; }

body_of() { printf '%s' "$1" | sed 's/__HTTP__[0-9]*$//'; }

# Builds the fixture package zip from the repository's tracked files.
build_fixture_zip() {  # TARGET.zip [PREFIX_DIR]
    local target=$1 prefix=$2
    local stage="$SANDBOX/stage.$$"
    rm -rf "$stage"; mkdir -p "$stage"
    (cd "$ROOT" && git archive --format=zip HEAD) > "$target.orig.zip"
    "$PHP" -r '
        $zip = new ZipArchive();
        $zip->open($argv[1]);
        $out = new ZipArchive();
        $out->open($argv[2], ZipArchive::CREATE | ZipArchive::OVERWRITE);
        $prefix = $argv[3];
        for ($i = 0; $i < $zip->numFiles; $i++) {
            $name = $zip->getNameIndex($i);
            $content = $zip->getFromIndex($i);
            if ($content === false) continue;
            $out->addFromString($prefix === "" ? $name : $prefix . "/" . $name, $content);
        }
        $out->close(); $zip->close();
    ' "$target.orig.zip" "$target" "$prefix"
    rm -f "$target.orig.zip"
    rm -rf "$stage"
}

# ==========================================================================
# S1. lint + bootstrap: only install.php on the host
# ==========================================================================

"$PHP" -l "$INSTALLER" >/dev/null 2>&1
assert_eq "S1 php -l install.php" "$?" "0"

G1="$SANDBOX/g1"; mkdir -p "$G1"
cp "$INSTALLER" "$G1/install.php"
start_server

PAGE=$(get_page g1)
assert_eq "S1 step1 renders with HTTP 200" "$(status_of "$PAGE")" "200"
BODY=$(body_of "$PAGE")
assert_contains "S1 step1 shows the source form" "$BODY" "step 1 of 3"
assert_contains "S1 github default branch is develop" "$BODY" 'id="ref" value="develop"'
assert_contains "S1 offers the zip upload" "$BODY" 'type="file" name="zip"'
assert_contains "S1 form carries a CSRF token" "$BODY" 'name="csrf" value="'

CSRF=$(csrf_of "$PAGE")

# ==========================================================================
# S2. the zip upload route, end to end (offline): source -> config -> admin
# ==========================================================================

FIXZIP="$SANDBOX/fixture-flat.zip"
build_fixture_zip "$FIXZIP" ""

PAGE=$(get_page g1)
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -F "csrf=$CSRF" -F "step=source" -F "mode=upload" -F "zip=@$FIXZIP" "$BASE/g1/install.php")
assert_contains "S2 upload lands on the config step" "$RESP" "Step 2 of 3 - configuration"
assert_contains "S2 the extraction report counts files" "$RESP" "Extracted"
assert_file "S2 index.php extracted" "$G1/index.php"
assert_file "S2 server.php extracted" "$G1/server.php"
assert_file "S2 agent.php extracted" "$G1/agent.php"
assert_file "S2 config.example.php extracted" "$G1/config.example.php"
assert_file "S2 .htaccess extracted" "$G1/.htaccess"
assert_file "S2 data/.htaccess extracted" "$G1/data/.htaccess"
assert_contains "S2 the config step carries the optional data dir" "$RESP" 'name="data_dir"'
assert_no_file "S2 no config.php yet" "$G1/config.php"
assert_file "S2 the installer is still there" "$G1/install.php"

PAGE=$(get_page g1)
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -d "csrf=$CSRF" -d "step=config" -d "data_dir=" "$BASE/g1/install.php")
assert_contains "S3 config step lands on the admin step" "$RESP" "Step 3 of 3 - admin account"
assert_contains "S3 the page shows the token once" "$RESP" "Save this token now"
assert_file "S3 config.php written" "$G1/config.php"
TOKEN=$("$PHP" -r '$c = include $argv[1]; echo (string)$c["agent_token"];' "$G1/config.php")
assert_absent "S3 the placeholder is gone" "$TOKEN" "CHANGE-ME"
LEN=${#TOKEN}
if [ "$LEN" -ge 32 ]; then ok "S3 the token is high entropy ($LEN chars)"; else notok "S3 the token is high entropy (got $LEN chars)"; fi

RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -d "csrf=$CSRF" -d "step=admin" -d "username=admin" -d "password=SuperSecret9" -d "password2=SuperSecret9" "$BASE/g1/install.php")
assert_contains "S4 the done page confirms the install" "$RESP" "Install complete"
assert_contains "S4 the done page names the admin" "$RESP" "admin"
assert_contains "S4 the agent start command carries the token" "$RESP" "--token=$TOKEN"
assert_no_file "S4 the installer deleted itself" "$G1/install.php"
HASH=$("$PHP" -r '$p = new PDO("sqlite:" . $argv[1]); echo $p->query("SELECT password_hash FROM users WHERE username=\"admin\"")->fetchColumn();' "$G1/data/app.db")
"$PHP" -r 'exit(password_verify("SuperSecret9", $argv[1]) ? 0 : 1);' "$HASH"
assert_eq "S4 the stored hash verifies the admin password" "$?" "0"

# ==========================================================================
# S5. only-works-on-first-run: 404 after the self-delete
# ==========================================================================

CODE=$("$CURL" -s -o /dev/null -w '%{http_code}' "$BASE/g1/install.php")
assert_eq "S5 install.php answers 404 after the install" "$CODE" "404"

# ==========================================================================
# S6. the refused-unlink contract: lock file + refuse gate
# ==========================================================================

G6="$SANDBOX/g6"; mkdir -p "$G6"
cp "$INSTALLER" "$G6/install.php"
cp "$G1/config.php" "$G6/config.php"
touch "$G6/install.lock"
CODE=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -o "$SANDBOX/g6.out" -w '%{http_code}' "$BASE/g6/install.php")
assert_eq "S6 the gate answers 200 with the refusal" "$CODE" "200"
assert_contains "S6 the gate says already installed" "$(cat "$SANDBOX/g6.out")" "Already installed"
assert_contains "S6 the gate asks for the leftover file to be deleted" "$(cat "$SANDBOX/g6.out")" "delete it"

# ==========================================================================
# S7. partial install resumes at the admin step, config.php never rewritten
# ==========================================================================

G7="$SANDBOX/g7"; mkdir -p "$G7"
cp "$INSTALLER" "$G7/install.php"
cp "$G1/config.php" "$G7/config.php"
BEFORE=$("$PHP" -r 'echo sha1_file($argv[1]);' "$G7/config.php")
PAGE=$(get_page g7)
assert_eq "S7 partial install renders the admin step" "$(status_of "$PAGE")" "200"
assert_contains "S7 the resume page says config exists" "$(body_of "$PAGE")" "config.php already exists"
assert_absent "S7 no source form on the resume page" "$(body_of "$PAGE")" 'name="zip"'
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -d "csrf=$CSRF" -d "step=admin" -d "username=root7" -d "password=AnotherPass8" -d "password2=AnotherPass8" "$BASE/g7/install.php")
assert_contains "S7 the resumed install completes" "$RESP" "Install complete"
AFTER=$("$PHP" -r 'echo sha1_file($argv[1]);' "$G7/config.php")
assert_eq "S7 config.php untouched by the resume" "$AFTER" "$BEFORE"
USERS=$(PHPQ "$G7/data/app.db" "SELECT COUNT(*) FROM users;")
assert_eq "S7 exactly one user exists" "$USERS" "1"
assert_no_file "S7 the resumed installer deletes itself too" "$G7/install.php"

# ==========================================================================
# S8. the error contract: bad upload shows details + restart
# ==========================================================================

G8="$SANDBOX/g8"; mkdir -p "$G8"
cp "$INSTALLER" "$G8/install.php"
printf 'this is definitely not a zip archive\n' > "$SANDBOX/notazip.txt"
PAGE=$(get_page g8)
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -F "csrf=$CSRF" -F "step=source" -F "mode=upload" -F "zip=@$SANDBOX/notazip.txt" "$BASE/g8/install.php")
assert_contains "S8 the error page names the step" "$RESP" "Source - error"
assert_contains "S8 the error shows the details" "$RESP" "not a readable zip archive"
assert_contains "S8 the error offers the restart" "$RESP" "Restart the install process"
PAGE=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -d "csrf=$CSRF" -d "step=restart" "$BASE/g8/install.php")
assert_contains "S8 restarting reaches step 1 again" "$PAGE" "step 1 of 3"

# ==========================================================================
# S9. the zip-slip guard
# ==========================================================================

G9="$SANDBOX/g9"; mkdir -p "$G9"
cp "$INSTALLER" "$G9/install.php"
"$PHP" -r '
$zip = new ZipArchive();
$zip->open($argv[1], ZipArchive::CREATE | ZipArchive::OVERWRITE);
$zip->addFromString("app/index.php", "<?php // evil\n");
$zip->addFromString("app/../../escaped.txt", "pwned");
$zip->close();
' "$SANDBOX/slip.zip"
PAGE=$(get_page g9)
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -F "csrf=$CSRF" -F "step=source" -F "mode=upload" -F "zip=@$SANDBOX/slip.zip" "$BASE/g9/install.php")
assert_contains "S9 the zip-slip entry is refused" "$RESP" "escapes the web root"
assert_no_file "S9 nothing escaped the docroot" "$SANDBOX/escaped.txt"
assert_no_file "S9 the parent dir stayed clean" "$SANDBOX/escaped.txt"
assert_file "S9 the installer survived the abort" "$G9/install.php"

# ==========================================================================
# S10. the GitHub route: the bad-reference error (needs outbound network)
# ==========================================================================

NET=$("$CURL" -s --max-time 8 -o /dev/null -w '%{http_code}' "https://codeload.github.com/gyulamad/remote-web-shell/zip/refs/heads/develop" 2>/dev/null)
if [ "$NET" = "200" ]; then
    G10="$SANDBOX/g10"; mkdir -p "$G10"
    cp "$INSTALLER" "$G10/install.php"
    PAGE=$(get_page g10)
    CSRF=$(csrf_of "$PAGE")
    RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -d "csrf=$CSRF" -d "step=source" -d "mode=github" -d "ref=this-branch-does-not-exist-9x" --max-time 60 "$BASE/g10/install.php")
    assert_contains "S10 a bad GitHub ref shows the friendly error" "$RESP" "HTTP 404"
    assert_contains "S10 the bad-ref error offers the restart" "$RESP" "Restart the install process"
    assert_no_file "S10 no config.php on a failed fetch" "$G10/config.php"
else
    ok "S10 skipped: no outbound connectivity to codeload.github.com (HTTP $NET)"
fi

# ==========================================================================
# S11. the top-level-directory zip (the GitHub codeload shape) extracts flat
# ==========================================================================

G11="$SANDBOX/g11"; mkdir -p "$G11"
cp "$INSTALLER" "$G11/install.php"
build_fixture_zip "$SANDBOX/fixture-wrapped.zip" "remote-web-shell-develop"
PAGE=$(get_page g11)
CSRF=$(csrf_of "$PAGE")
RESP=$("$CURL" -s -b "$COOKIES" -c "$COOKIES" -F "csrf=$CSRF" -F "step=source" -F "mode=upload" -F "zip=@$SANDBOX/fixture-wrapped.zip" "$BASE/g11/install.php")
assert_contains "S11 the wrapped zip extracts" "$RESP" "Extracted"
assert_file "S11 index.php landed at the docroot, not under the wrapper" "$G11/index.php"
assert_no_file "S11 no wrapper directory left behind" "$G11/remote-web-shell-develop"

# ==========================================================================
# S12. the installed app actually works: the installer's output boots
# ==========================================================================

# g1 holds a COMPLETE install (the full upload-route flow: files extracted,
# config.php written, admin created). Boot it the way route B does and pin
# the sign-in form - the installer's output is not just a file pile, it is
# the working control plane. (g7 is the PARTIAL-resume install: config +
# admin only, no extracted files - it must NOT boot an app, and that is
# exactly what its own pins above already reflect.)
G1PORT=$((25000 + RANDOM % 20000))
"$PHP" -S "127.0.0.1:$G1PORT" -t "$G1" >/dev/null 2>&1 &
APP_PID=$!
APP=""
for _ in $(seq 1 40); do
    APP=$("$CURL" -s "http://127.0.0.1:$G1PORT/?page=login" 2>/dev/null)
    [[ "$APP" == *'name="password"'* ]] && break
    sleep 0.25
done
kill $APP_PID 2>/dev/null
assert_contains "S12 the installed app serves its sign-in form" "$APP" 'name="password"'
assert_absent "S12 no setup form (the admin exists already)" "$APP" "one-time setup"

# ==========================================================================
# Summary
# ==========================================================================

printf '\n# result: %d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    printf '# failed pins:%s\n' "$FAILED_NAMES"
    exit 1
fi
exit 0
