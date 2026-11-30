#!/usr/bin/env bash
#
# deploy.sh - Task #243 (Project #6 Remote web shell)
#
# Deploys this project's source code to the web host over FTP.
# The script ASKS for the GitHub repo, the branch (or a version/commit hash)
# and the FTP credentials, clones the requested revision and uploads every
# TRACKED source file to the site.
#
# Design notes (know-how doc #1 compliance):
#   - Secure by default: requires explicit FTPS (AUTH TLS) against the server.
#     Opt out only with --no-tls. Credentials are never written to disk and
#     never appear in logs or in the dry-run plan.
#   - Upload set = `git ls-files` of a FRESH clone: no .git/, no untracked or
#     build junk can ever ride along, and config.php (not tracked since
#     Task #121 v2) is never clobbered on the server.
#   - Early returns, one function per concern, bash 3.2 compatible.
#
# Usage:
#   ./deploy.sh [options]
#
# Options (any value given here is not asked again; missing ones are prompted):
#   --repo URL         Git repository to deploy (default: this project's repo)
#   --ref REF          Branch name or commit hash (default: develop)
#   --ftp-host HOST    FTP server hostname (default: ftpupload.net)
#   --ftp-port PORT    FTP server port (default: 21)
#   --ftp-user USER    FTP username
#   --ftp-pass PASS    FTP password (prefer the interactive hidden prompt)
#   --ftp-dir DIR      Remote target directory below the FTP login root
#                      (default: htdocs; "." means the login root itself)
#   --dry-run          Print the upload plan and exit without any network I/O
#                      (credentials are not asked for and not required; an
#                      unset --ftp-dir falls back to its default)
#   --no-tls           Plain FTP instead of FTPS (discouraged; FTP is plaintext)
#   --insecure-tls     Do not verify the server TLS certificate (self-signed hosts)
#   --yes              Skip the final confirmation prompt
#   --keep-workdir     Keep the temporary clone directory (for debugging)
#   --help             This text
#
# Every option also exists as an environment default: RWS_DEPLOY_REPO,
# RWS_DEPLOY_REF, RWS_DEPLOY_FTP_HOST, RWS_DEPLOY_FTP_PORT, RWS_DEPLOY_FTP_USER,
# RWS_DEPLOY_FTP_PASS, RWS_DEPLOY_FTP_DIR. The RWS_DEPLOY_ prefix keeps the
# names collision-free on hosts that already define generic FTP_* variables.
# Precedence: command line flag > environment variable > interactive prompt.
#
# Exit codes:
#   0 success; 64 bad usage; 65 required tool missing; 66 clone failed;
#   67 branch/hash not found; 68 upload failed; 69 aborted by the operator;
#   70 unexpected internal state.
#
# Caveat: curl takes the password on its command line, so it is briefly
# visible to processes of the SAME user (ps/proc). The transfer itself is
# TLS-encrypted by default; nothing crosses the network in plaintext unless
# --no-tls is given.

set -uo pipefail

# byte-safe string handling: filenames may contain any byte (spaces, UTF-8)
export LC_ALL=C

DEFAULT_REPO="https://github.com/gyulamad/remote-web-shell"
DEFAULT_REF="develop"
DEFAULT_FTP_HOST="ftpupload.net"
DEFAULT_FTP_PORT="21"
DEFAULT_FTP_DIR="shell.page.gd/htdocs"

EXIT_OK=0
EXIT_USAGE=64
EXIT_MISSING_TOOLS=65
EXIT_CLONE_FAILED=66
EXIT_REF_FAILED=67
EXIT_UPLOAD_FAILED=68
EXIT_ABORTED=69
EXIT_INTERNAL=70

# Configuration; the RWS_DEPLOY_* environment variables (if exported) are
# already in place, command line flags (parse_args) overwrite them, prompts
# fill the rest. The prefixed names avoid collisions with unrelated FTP_*
# variables a host may already define.
REPO=${RWS_DEPLOY_REPO:-}
REF=${RWS_DEPLOY_REF:-}
FTP_HOST=${RWS_DEPLOY_FTP_HOST:-}
FTP_PORT=${RWS_DEPLOY_FTP_PORT:-}
FTP_USER=${RWS_DEPLOY_FTP_USER:-}
FTP_PASS=${RWS_DEPLOY_FTP_PASS:-}
FTP_DIR=${RWS_DEPLOY_FTP_DIR:-}
DRY_RUN=0
NO_TLS=0
INSECURE_TLS=0
ASSUME_YES=0
KEEP_WORKDIR=0

WORKDIR=""
SRC_DIR=""
FILE_LIST=""
RESOLVED=""
COUNT=0
UPLOADED=0

log() { printf '[deploy] %s\n' "$*" >&2; }
die() { code=$1; shift; log "ERROR: $*"; exit "$code"; }

usage() {
    awk 'NR > 1 && /^set -uo pipefail/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
    return 0
}

# --- interactive helpers -------------------------------------------------

ask_value() { # ask_value PROMPT DEFAULT -> answer in $ANSWER
    _prompt=$1
    _default=$2
    printf '[ask] %s [%s]: ' "$_prompt" "$_default" >&2
    ANSWER=""
    IFS= read -r ANSWER \
        || die "$EXIT_USAGE" "no interactive input available (stdin closed) while asking: $_prompt - pass the value with a flag or an RWS_DEPLOY_* environment variable"
    [ -z "$ANSWER" ] && ANSWER=$_default
    return 0
}

ask_secret() { # ask_secret PROMPT -> answer in $ANSWER (hidden input)
    _prompt=$1
    printf '[ask] %s (input hidden): ' "$_prompt" >&2
    ANSWER=""
    IFS= read -r -s ANSWER \
        || die "$EXIT_USAGE" "no interactive input available (stdin closed) while asking: $_prompt - pass the value with a flag or an RWS_DEPLOY_* environment variable"
    printf '\n' >&2
    [ -z "$ANSWER" ] && die "$EXIT_USAGE" "the FTP password cannot be empty"
    return 0
}

confirm() { # confirm QUESTION -> 0 when answered yes
    _question=$1
    printf '[ask] %s [y/N]: ' "$_question" >&2
    ANSWER=""
    IFS= read -r ANSWER || return 1
    case $ANSWER in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

# --- configuration -------------------------------------------------------

require_tools() {
    for _tool in git curl mktemp sed tr wc; do
        command -v "$_tool" >/dev/null 2>&1 || return 1
    done
    return 0
}

trim() { # trim STRING -> trimmed in $TRIMMED
    TRIMMED=$(printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    return 0
}

normalize_dir() { # normalize_dir DIR -> trimmed, edge slashes dropped, "." dropped
    trim "$1"
    TRIMMED=$(printf '%s' "$TRIMMED" | sed 's|^/*||; s|/*$||')
    [ "$TRIMMED" = "." ] && TRIMMED=""
    return 0
}

gather_config() { # flags > environment > prompts; dry-run skips credentials
    trim "$REPO";      REPO=$TRIMMED
    trim "$REF";       REF=$TRIMMED
    trim "$FTP_HOST";  FTP_HOST=$TRIMMED
    trim "$FTP_PORT";  FTP_PORT=$TRIMMED
    trim "$FTP_USER";  FTP_USER=$TRIMMED
    trim "$FTP_DIR";   FTP_DIR=$TRIMMED

    if [ -z "$REPO" ]; then
        ask_value "GitHub repository to deploy" "$DEFAULT_REPO"
        REPO=$ANSWER
    fi
    if [ -z "$REF" ]; then
        ask_value "Branch name or commit hash (version)" "$DEFAULT_REF"
        REF=$ANSWER
    fi
    if [ -z "$FTP_HOST" ]; then
        ask_value "FTP hostname" "$DEFAULT_FTP_HOST"
        FTP_HOST=$ANSWER
    fi
    if [ -z "$FTP_PORT" ]; then
        FTP_PORT=$DEFAULT_FTP_PORT
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        if [ -z "$FTP_USER" ]; then
            ask_value "FTP username" ""
            FTP_USER=$ANSWER
        fi
        if [ -z "$FTP_PASS" ]; then
            ask_secret "FTP password for $FTP_USER@$FTP_HOST"
            FTP_PASS=$ANSWER
        fi
        if [ -z "$FTP_DIR" ]; then
            ask_value "Remote directory below the FTP root" "$DEFAULT_FTP_DIR"
            FTP_DIR=$ANSWER
        fi
    else
        FTP_USER=${FTP_USER:-"(dry-run)"}
        FTP_PASS=${FTP_PASS:-"(dry-run)"}
        [ -n "$FTP_DIR" ] || FTP_DIR=$DEFAULT_FTP_DIR
    fi
    normalize_dir "$FTP_DIR"
    FTP_DIR=$TRIMMED

    [ -n "$REPO" ]     || return 1
    [ -n "$REF" ]      || return 1
    [ -n "$FTP_HOST" ] || return 1
    [ -n "$FTP_USER" ] || return 1
    [ -n "$FTP_PASS" ] || return 1
    return 0
}

# --- source preparation --------------------------------------------------

resolve_ref() { # resolve_ref SRC_DIR REF -> checked-out worktree; $RESOLVED set
    _src=$1
    _ref=$2
    if git -C "$_src" show-ref --verify --quiet "refs/remotes/origin/$_ref" 2>/dev/null \
        || git -C "$_src" show-ref --verify --quiet "refs/heads/$_ref" 2>/dev/null; then
        git -C "$_src" checkout --quiet -B "$_ref" "refs/remotes/origin/$_ref" 2>/dev/null \
            || git -C "$_src" checkout --quiet -B "$_ref" 2>/dev/null \
            || return 1
        RESOLVED=$_ref
        return 0
    fi
    if git -C "$_src" rev-parse --verify --quiet "$_ref^{commit}" >/dev/null 2>&1; then
        git -C "$_src" checkout --quiet --detach "$_ref" 2>/dev/null || return 1
        RESOLVED=$(git -C "$_src" rev-parse --short HEAD)
        return 0
    fi
    return 1
}

prepare_source() { # prepare_source -> $SRC_DIR ready, $FILE_LIST written
    WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/rws-deploy.XXXXXX") \
        || die "$EXIT_INTERNAL" "cannot create a temporary work directory"
    SRC_DIR=$WORKDIR/src
    log "Cloning $REPO (this may take a moment) ..."
    git clone --quiet "$REPO" "$SRC_DIR" 2>"$WORKDIR/clone.err" \
        || die "$EXIT_CLONE_FAILED" "cloning $REPO failed: $(sed -n '1p' "$WORKDIR/clone.err")"
    resolve_ref "$SRC_DIR" "$REF" \
        || die "$EXIT_REF_FAILED" "'$REF' is neither a branch nor a commit reachable in $REPO"
    git -C "$SRC_DIR" rev-parse --verify --quiet "HEAD^{commit}" >/dev/null 2>&1 \
        || die "$EXIT_INTERNAL" "no commit checked out after resolving '$REF'"
    FILE_LIST=$WORKDIR/files.txt
    ( cd "$SRC_DIR" && git ls-files -z ) > "$FILE_LIST" \
        || die "$EXIT_INTERNAL" "cannot list the tracked files"
    return 0
}

count_files() { # count_files -> $COUNT (tracked files, NUL-safe)
    COUNT=$(tr -dc '\0' < "$FILE_LIST" | wc -c | tr -d '[:space:]')
    [ -n "$COUNT" ] || COUNT=0
    return 0
}

cleanup() {
    if [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ] && [ "$KEEP_WORKDIR" -eq 0 ]; then
        rm -rf "$WORKDIR"
    fi
    return 0
}

# --- upload --------------------------------------------------------------

tls_flags() { # prints the curl TLS arguments for the chosen mode
    if [ "$NO_TLS" -eq 1 ]; then
        printf ''
    elif [ "$INSECURE_TLS" -eq 1 ]; then
        printf '%s' "--ssl-reqd --insecure"
    else
        printf '%s' "--ssl-reqd"
    fi
    return 0
}

url_encode() { # url_encode STRING -> RFC 3986 percent-encoding in $ENCODED ('/' kept)
    ENCODED=""
    _s=$1
    _i=0
    _len=${#_s}
    while [ "$_i" -lt "$_len" ]; do
        _c=${_s:$_i:1}
        case $_c in
            [a-zA-Z0-9._~-]|'/') ENCODED=$ENCODED$_c ;;
            *) ENCODED=$ENCODED$(printf '%%%02X' "'$_c") ;;
        esac
        _i=$((_i + 1))
    done
    return 0
}

remote_dir_url() { # remote_dir_url RELATIVE_PATH -> target DIRECTORY URL (trailing slash)
    # The file itself rides in curl's --upload-file argument, so the remote
    # name is the local basename - a filename with spaces or UTF-8 never
    # needs to survive a URL round-trip.
    _rel=$1
    _dir=${_rel%/*}
    [ "$_dir" = "$_rel" ] && _dir=""
    _full=$FTP_DIR
    if [ -n "$FTP_DIR" ] && [ -n "$_dir" ]; then
        _full=$FTP_DIR/$_dir
    elif [ -z "$FTP_DIR" ]; then
        _full=$_dir
    fi
    url_encode "$_full"
    if [ -z "$ENCODED" ]; then
        printf 'ftp://%s:%s/' "$FTP_HOST" "$FTP_PORT"
    else
        printf 'ftp://%s:%s/%s/' "$FTP_HOST" "$FTP_PORT" "$ENCODED"
    fi
    return 0
}

upload_one() { # upload_one RELATIVE_PATH -> 0 on success
    _rel=$1
    _url=$(remote_dir_url "$_rel")
    _tls=$(tls_flags)
    # shellcheck disable=SC2086
    curl -sS $_tls \
        --connect-timeout 15 \
        --retry 2 --retry-delay 2 \
        --ftp-create-dirs \
        --ftp-method singlecwd \
        --user "$FTP_USER:$FTP_PASS" \
        --upload-file "$SRC_DIR/$_rel" \
        "$_url" 2>"$WORKDIR/last-upload.err"
}

print_plan() { # one stable line per upload target, no secrets, to stdout
    printf 'PLAN repo=%s ref=%s host=%s port=%s dir=%s tls=%s files=%s\n' \
        "$REPO" "$REF" "$FTP_HOST" "$FTP_PORT" "$FTP_DIR" \
        "$([ "$NO_TLS" -eq 1 ] && printf no || printf yes)" "$COUNT"
    while IFS= read -r -d '' _f; do
        _rel=${_f#./}
        printf 'PUT %s -> %s\n' "$_rel" "$(remote_dir_url "$_rel")"
    done < "$FILE_LIST"
    return 0
}

upload_all() { # -> 0 when every file uploaded; $UPLOADED set, misses logged
    FAILED_COUNT=0
    UPLOADED=0
    : > "$WORKDIR/upload-errors.log"
    while IFS= read -r -d '' _f; do
        _rel=${_f#./}
        log "Uploading $_rel"
        if upload_one "$_rel"; then
            UPLOADED=$((UPLOADED + 1))
        else
            FAILED_COUNT=$((FAILED_COUNT + 1))
            {
                printf '=== %s ===\n' "$_rel"
                cat "$WORKDIR/last-upload.err"
            } >> "$WORKDIR/upload-errors.log"
        fi
    done < "$FILE_LIST"
    [ "$FAILED_COUNT" -eq 0 ]
}

# --- argument parsing ----------------------------------------------------

parse_args() {
    while [ $# -gt 0 ]; do
        case $1 in
            --repo)         [ $# -ge 2 ] || die "$EXIT_USAGE" "--repo needs a value";      REPO=$2;      shift 2 ;;
            --ref)          [ $# -ge 2 ] || die "$EXIT_USAGE" "--ref needs a value";       REF=$2;       shift 2 ;;
            --ftp-host)     [ $# -ge 2 ] || die "$EXIT_USAGE" "--ftp-host needs a value";  FTP_HOST=$2;  shift 2 ;;
            --ftp-port)     [ $# -ge 2 ] || die "$EXIT_USAGE" "--ftp-port needs a value";  FTP_PORT=$2;  shift 2 ;;
            --ftp-user)     [ $# -ge 2 ] || die "$EXIT_USAGE" "--ftp-user needs a value";  FTP_USER=$2;  shift 2 ;;
            --ftp-pass)     [ $# -ge 2 ] || die "$EXIT_USAGE" "--ftp-pass needs a value";  FTP_PASS=$2;  shift 2 ;;
            --ftp-dir)      [ $# -ge 2 ] || die "$EXIT_USAGE" "--ftp-dir needs a value";   FTP_DIR=$2;   shift 2 ;;
            --dry-run)      DRY_RUN=1; shift ;;
            --no-tls)       NO_TLS=1; shift ;;
            --insecure-tls) INSECURE_TLS=1; shift ;;
            --yes)          ASSUME_YES=1; shift ;;
            --keep-workdir) KEEP_WORKDIR=1; shift ;;
            --help|-h)      usage; exit "$EXIT_OK" ;;
            *)              die "$EXIT_USAGE" "unknown option: $1 (see --help)" ;;
        esac
    done
    return 0
}

# --- main ----------------------------------------------------------------

main() {
    parse_args "$@"

    require_tools \
        || die "$EXIT_MISSING_TOOLS" "required tools missing: git, curl, mktemp must be installed"

    gather_config \
        || die "$EXIT_USAGE" "configuration incomplete: repo, ref and FTP credentials are all required"

    trap cleanup EXIT

    prepare_source
    count_files
    [ "$COUNT" -gt 0 ] \
        || die "$EXIT_INTERNAL" "the requested revision contains no tracked files"

    if [ "$DRY_RUN" -eq 1 ]; then
        print_plan
        exit "$EXIT_OK"
    fi

    log "Deploying $REPO@$RESOLVED -> ftp://$FTP_HOST:$FTP_PORT/$FTP_DIR ($COUNT file(s), tls=$([ "$NO_TLS" -eq 1 ] && printf no || printf yes))"
    if [ "$ASSUME_YES" -eq 0 ]; then
        if ! confirm "Upload $COUNT file(s) now?"; then
            log "Aborted by the operator - nothing was uploaded."
            exit "$EXIT_ABORTED"
        fi
    fi

    if upload_all; then
        log "DONE: uploaded $UPLOADED file(s) to ftp://$FTP_HOST:$FTP_PORT/$FTP_DIR (tls=$([ "$NO_TLS" -eq 1 ] && printf no || printf yes))"
        exit "$EXIT_OK"
    fi

    KEEP_WORKDIR=1
    log "FAILED uploads:"
    sed -n 's/^=== \(.*\) ===$/  - \1/p' "$WORKDIR/upload-errors.log" | while IFS= read -r _f; do
        log "  - $_f"
    done
    log "Details: $WORKDIR/upload-errors.log (clone kept for diagnosis)"
    die "$EXIT_UPLOAD_FAILED" "$FAILED_COUNT file(s) failed to upload; the rest was not rolled back"
}

main "$@"
