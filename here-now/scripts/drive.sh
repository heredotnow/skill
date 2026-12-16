#!/usr/bin/env bash
set -euo pipefail

# here.now Drives are being retired. This script only takes files out of a
# Drive that already exists: it lists and downloads, and writes nothing.

BASE_URL="https://here.now"
CREDENTIALS_FILE="$HOME/.herenow/credentials"
API_KEY="${HERENOW_API_KEY:-}"
DRIVE_TOKEN="${HERENOW_DRIVE_TOKEN:-}"
ALLOW_NON_HERENOW_BASE_URL=0
DOCS_URL="https://here.now/docs#drives"
RETIREMENT="here.now Drives are being retired: existing Drives become read-only on January 14, 2027, and their files are deleted on February 13, 2027."

usage() {
  cat <<'USAGE'
Usage: drive.sh [global options] <command> [args]

here.now Drives are being retired. Do not start using a Drive.
Existing Drives become read-only on January 14, 2027, and their files are
deleted on February 13, 2027. This script takes files out of a Drive that
already exists; it writes nothing.

Global options:
  --api-key <key>        Account API key (or $HERENOW_API_KEY / ~/.herenow/credentials)
  --token <drv_live_...> Drive token (or $HERENOW_DRIVE_TOKEN)
  --base-url <url>       API base (default: https://here.now)
  --allow-nonherenow-base-url

Commands:
  ls                                List the account's Drives
  ls <drive> [prefix]               List a Drive's files (one page of up to 200; nextCursor when there are more)
  cat <drive> <path>                Print one file
  export <drive> [folder] --to <local-folder> [--dry-run]
                                    Download every file in a Drive, or in one folder of it.
                                    Never writes over a file that is already there: one
                                    that matches the Drive's is left and not fetched again,
                                    so a run that was cut short can be run again. Ends with
                                    exported= already_there= skipped= failed= and exits 1
                                    when a file was skipped or failed; each is named.
                                    --dry-run writes nothing and ends with would_export=.

<drive> is a drv_ id, a Drive's name, or "default" for the account's default
Drive. With a Drive token, use the drv_ id.

What else still answers for a Drive that is in use: https://here.now/docs#drives
USAGE
  exit 1
}

die() { echo "error: $1" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUNDLED_JQ="${SKILL_DIR}/bin/jq"

if [[ -x "$BUNDLED_JQ" ]]; then
  JQ_BIN="$BUNDLED_JQ"
elif command -v jq >/dev/null 2>&1; then
  JQ_BIN="$(command -v jq)"
else
  die "requires jq"
fi

command -v curl >/dev/null 2>&1 || die "requires curl"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --api-key) API_KEY="$2"; shift 2 ;;
    --token) DRIVE_TOKEN="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --allow-nonherenow-base-url) ALLOW_NON_HERENOW_BASE_URL=1; shift ;;
    --help|-h) usage ;;
    --*) die "unknown global option: $1" ;;
    *) break ;;
  esac
done

CMD="${1:-}"
[[ -n "$CMD" ]] || usage
shift || true

# Said before credentials are looked for, so that the answer is the same
# with or without them.
case "$CMD" in
  create|default|put|import|rm|share|tokens|revoke|delete)
    die "drive.sh $CMD is no longer part of this script. $RETIREMENT The script now only lists and downloads files (ls, cat, export); $DOCS_URL says what else still answers for a Drive that is already in use."
    ;;
esac

if [[ -z "$API_KEY" && -z "$DRIVE_TOKEN" && -f "$CREDENTIALS_FILE" ]]; then
  API_KEY=$(tr -d '[:space:]' < "$CREDENTIALS_FILE")
fi

BASE_URL="${BASE_URL%/}"
# https://api.here.now is the same API reached through Cloudflare, for
# networks that cannot connect to https://here.now directly; it is the only
# other host credentials may go to without the override.
case "$BASE_URL" in
  https://here.now|https://api.here.now) ;;
  *)
    if [[ "$ALLOW_NON_HERENOW_BASE_URL" -ne 1 && ( -n "$API_KEY" || -n "$DRIVE_TOKEN" ) ]]; then
      die "refusing to send credentials to non-default base URL; pass --allow-nonherenow-base-url to override"
    fi
    ;;
esac

auth_header=()
if [[ -n "$DRIVE_TOKEN" ]]; then
  auth_header=(-H "authorization: Bearer $DRIVE_TOKEN")
elif [[ -n "$API_KEY" ]]; then
  auth_header=(-H "authorization: Bearer $API_KEY")
else
  die "missing credentials; set HERENOW_API_KEY, HERENOW_DRIVE_TOKEN, or ~/.herenow/credentials"
fi

# What a refused call said, from the file its body was saved to. The API's
# `message` is written for an agent to act on and repeat to its user, so it
# is printed with the short `error`. What both say is said once: a call the
# retirement has closed (410 drives_retired) carries the instruction at the
# end of each, because copies of this script from before 1.37.0 print
# `error` alone.
ERROR_TEXT='
[.error, .message] | map(select(type == "string" and length > 0)) as $t
| if ($t | length) < 2 then ($t[0] // "")
  elif ($t[1] | contains($t[0])) then $t[1]
  else
    ($t[0] | split(". ")) as $parts
    | first(
        range(1; $parts | length) as $k
        | ($parts[$k:] | join(". ")) as $tail
        | select(($tail | length) > 0 and ($t[1] | endswith($tail)))
        | ($parts[:$k] | join(". ")) + ". " + $t[1]
      ) // ($t | join(" "))
  end'
error_text() {
  local file="$1"
  local text
  text=$("$JQ_BIN" -r "$ERROR_TEXT" "$file" 2>/dev/null || true)
  [[ -n "$text" ]] || text="$(head -c 300 "$file" 2>/dev/null | tr -d '\000-\037' || true)"
  [[ -n "$text" ]] || text="no answer from $BASE_URL"
  printf '%s\n' "$text"
}

# Fetches one URL into a file. 0 when the file holds the body of a 2xx
# answer. Otherwise 1, the file is gone, and FETCH_ERROR says why. Storage
# that is busy answers 503, and a connection can drop: both are tried three
# times. A failure to write the file here (curl's exit 23) is not.
FETCH_ERROR=""
fetch() {
  local url="$1"
  local dest="$2"
  local code rc attempt
  for attempt in 1 2 3; do
    rc=0
    code=$(curl -sS -o "$dest" -w "%{http_code}" "$url" "${auth_header[@]}" 2>"$dest.err") || rc=$?
    [[ "$rc" -eq 0 ]] || code="000"
    [[ "$rc" -ne 23 ]] || break
    [[ "$code" == "503" || "$code" == "429" || "$code" == "000" ]] || break
    [[ "$attempt" -eq 3 ]] || sleep $((attempt * 2))
  done
  if [[ "$code" == "000" ]]; then
    FETCH_ERROR="the download did not complete: $(head -n 1 "$dest.err" 2>/dev/null | cut -c1-200)"
    [[ "$rc" -ne 23 ]] || FETCH_ERROR="it could not be written here (is the disk full?)"
    rm -f -- "$dest" "$dest.err"
    return 1
  fi
  if [[ "$code" -lt 200 || "$code" -ge 300 ]]; then
    FETCH_ERROR="HTTP $code: $(error_text "$dest")"
    rm -f -- "$dest" "$dest.err"
    return 1
  fi
  rm -f -- "$dest.err"
  return 0
}

api_json() {
  local url="$1"
  local tmp
  tmp=$(mktemp)
  fetch "$url" "$tmp" || die "$FETCH_ERROR"
  cat "$tmp"
  rm -f -- "$tmp"
}

urlenc() {
  "$JQ_BIN" -nr --arg v "$1" '$v|@uri'
}

# A Drive path as it goes in a URL: each part encoded, the slashes kept.
urlenc_path() {
  "$JQ_BIN" -nr --arg v "$1" '$v | split("/") | map(@uri) | join("/")'
}

# The id of the one Drive in a list the server sent. It goes into URLs, so
# it is passed on only when it is made of letters, digits, "_" and "-".
listed_id() {
  local found
  found=$(echo "$1" | "$JQ_BIN" -r '.[0].id | if type == "string" then . else "" end')
  case "$found" in
    "" | *[!A-Za-z0-9_-]*) die "the server listed a Drive with an id this script cannot use" ;;
  esac
  echo "$found"
}

resolve_drive() {
  local name="$1"
  if [[ "$name" == drv_* ]]; then
    echo "$name"
    return
  fi
  if [[ -n "$DRIVE_TOKEN" ]]; then
    die "drive tokens must reference drives by drv_ id; use account credentials to resolve drive names"
  fi
  # Names are read from the list. GET /api/v1/drives/default is not used: it
  # makes a default Drive for an account that has none.
  local drives rows count
  drives=$(api_json "$BASE_URL/api/v1/drives")
  if [[ "$name" == "default" || "$name" == "my-drive" || "$name" == "My Drive" ]]; then
    rows=$(echo "$drives" | "$JQ_BIN" '[.drives[] | select(.isDefault == true)]')
    count=$(echo "$rows" | "$JQ_BIN" 'length')
    if [[ "$count" -eq 1 ]]; then
      listed_id "$rows"
      return
    fi
    [[ "$name" == "My Drive" ]] || die "this account has no default Drive; run 'drive.sh ls' to see its Drives"
  fi
  rows=$(echo "$drives" | "$JQ_BIN" --arg n "$name" '[.drives[] | select(.name == $n)]')
  count=$(echo "$rows" | "$JQ_BIN" 'length')
  [[ "$count" -eq 1 ]] || die "drive name '$name' matched $count drives; run 'drive.sh ls' and use a drv_ id"
  listed_id "$rows"
}

# ---- export ----------------------------------------------------------------
#
# What export holds to, whatever the server lists:
#   - it writes only inside --to, and never through a symbolic link;
#   - it never writes over a file that is already there;
#   - a file appears under its name only when all of it has arrived;
#   - one file that cannot be exported does not stop the others.

# One line for each entry of a listing page, fields separated by the unit
# separator (0x1f):
#   S <size or -> <sha256 or -> <path>    a name that can be written
#   U <the name, as JSON>                 a name that cannot
# The shell reads these lines, so nothing the server sent goes into one as
# it came: a field that held the separator or a line break would be read as
# another entry, one whose path was never looked at. Each field is rebuilt
# from what was checked. A size is a whole number or "-". A sha256 is 64
# hex digits or "-" (checked a character at a time: a pattern's "$" also
# matches before a line break). A name is passed only when it can be
# written: no part of it empty, "." or "..", which is also a leading or
# trailing slash, and no control character (a line break among them) or
# backslash in it. The API refuses every such name when a file is stored;
# this is for a server that lists one anyway.
LISTING_LINES='
def unwritable:
  (type != "string") or (length == 0)
  or (explode | any(.[]; . < 32 or . == 92))
  or (split("/") | any(.[]; . == "" or . == "." or . == ".."));
def whole_number:
  if type == "number" and . >= 0 and . == floor and . < 1e15 then (tostring | if (explode | all(.[]; . >= 48 and . <= 57)) then . else "-" end) else "-" end;
def sha256_hex:
  if type == "string" then
    (ltrimstr("sha256:") | ascii_downcase) as $h
    | if ($h | explode | (length == 64 and all(.[]; (. >= 48 and . <= 57) or (. >= 97 and . <= 102)))) then $h else "-" end
  else "-" end;
.files[]
| (.path? // null) as $p
| if ($p | unwritable) then "U\u001f\($p | tojson)"
  else "S\u001f\((.size? // null) | whole_number)\u001f\((.sha256? // null) | sha256_hex)\u001f\($p)"
  end'

HASH_TOOL=""
find_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1; then HASH_TOOL="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then HASH_TOOL="shasum"
  elif command -v openssl >/dev/null 2>&1; then HASH_TOOL="openssl"
  fi
}

# Read from stdin, so that no tool has the file's name to quote.
sha256_of() {
  case "$HASH_TOOL" in
    sha256sum) sha256sum < "$1" | cut -d' ' -f1 ;;
    shasum) shasum -a 256 < "$1" | cut -d' ' -f1 ;;
    openssl) openssl dgst -sha256 < "$1" | sed 's/^.*= *//' ;;
  esac
}

# Whether a local file is the one the listing describes: 0 it is, 1 it is
# not, 2 the listing gave nothing this machine can compare.
same_as_listed() {
  local file="$1"
  local want_size="$2"
  local want_sha="$3"
  local got compared=2
  if [[ "$want_size" != "-" ]]; then
    got=$(wc -c < "$file" | tr -d '[:space:]')
    [[ "$got" == "$want_size" ]] || return 1
    compared=0
  fi
  if [[ "$want_sha" != "-" && -n "$HASH_TOOL" ]]; then
    got=$(sha256_of "$file")
    [[ "$got" == "$want_sha" ]] || return 1
    compared=0
  fi
  return "$compared"
}

# Makes the folder a file goes in, a part at a time, under $to. 0 made or
# there; 1 could not be made; 2 a symbolic link is in the way (following it
# could write outside $to); 3 a file has the folder's name.
make_parent() {
  local rel="$1"
  local cur="$to"
  local part
  local parts
  [[ "$rel" == */* ]] || return 0
  IFS='/' read -r -a parts <<< "${rel%/*}"
  for part in "${parts[@]}"; do
    cur="$cur/$part"
    if [[ -L "$cur" ]]; then
      return 2
    elif [[ -d "$cur" ]]; then
      continue
    elif [[ -e "$cur" ]]; then
      return 3
    else
      mkdir -- "$cur" 2>/dev/null || return 1
    fi
  done
  return 0
}

exported=0
already=0
skipped=0
failed=0

skip() {
  skipped=$((skipped + 1))
  printf 'skipped: %s (%s)\n' "$1" "$2" >&2
}

fail() {
  failed=$((failed + 1))
  printf 'failed: %s (%s)\n' "$1" "$2" >&2
}

export_totals() {
  if [[ "$dry" -eq 1 ]]; then
    echo "would_export=$exported skipped=$skipped (dry run: nothing was written)"
  else
    echo "exported=$exported already_there=$already skipped=$skipped failed=$failed"
  fi
  if [[ $((skipped + failed)) -gt 0 ]]; then
    {
      echo "$((skipped + failed)) file(s) in the Drive were not exported; each is named above."
      [[ "$failed" -eq 0 ]] || echo "Run the same command again for the ones that failed: a file that is already here is not fetched again."
      [[ "$skipped" -eq 0 ]] || echo "A skipped file can be saved under a name of your choosing: drive.sh cat <drive> <path> > <file>"
    } >&2
    return 1
  fi
  return 0
}

# One listed file. $1 size, $2 sha256, $3 its path in the Drive.
export_one() {
  local size="$1"
  local sha="$2"
  local p="$3"
  local rel="$p"
  local out rc
  [[ "$size" =~ ^[0-9]+$ ]] || size="-"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || sha="-"

  # Asked again here, where the path is about to be used, so that what is
  # written does not rest on how the line was put together: no empty, "."
  # or ".." part. (Not a test for control characters: DEL is one, and the
  # API takes it in a name.)
  case "/$p/" in
    *//* | */./* | */../*)
      skip "$("$JQ_BIN" -n --arg v "$p" '$v | tojson')" "a name that cannot be written inside the folder"
      return 0
      ;;
  esac

  if [[ -n "$list_prefix" ]]; then
    if [[ "${p:0:${#list_prefix}}" != "$list_prefix" ]]; then
      skip "$p" "it is not under $list_prefix, the folder asked for"
      return 0
    fi
    rel="${p:${#list_prefix}}"
  fi
  case "/$rel/" in
    *//* | */./* | */../*)
      skip "$p" "it has no name that can be written under $list_prefix"
      return 0
      ;;
  esac
  if [[ -n "$part_dir_name" && ( "$rel" == "$part_dir_name" || "$rel" == "$part_dir_name"/* ) ]]; then
    skip "$p" "its name is one this export uses while it runs"
    return 0
  fi
  out="$to/$rel"

  if [[ "$dry" -eq 1 ]]; then
    printf 'download %s -> %s\n' "$p" "$out"
    exported=$((exported + 1))
    return 0
  fi

  rc=0
  make_parent "$rel" || rc=$?
  case "$rc" in
    0) ;;
    2) skip "$p" "a symbolic link is in the way in $to, and nothing is written through one"; return 0 ;;
    3) skip "$p" "a file is already there with the name of its folder, and one name cannot be both"; return 0 ;;
    *) fail "$p" "its folder could not be made in $to"; return 0 ;;
  esac

  if [[ -L "$out" || -e "$out" ]]; then
    if [[ -f "$out" && ! -L "$out" ]]; then
      rc=0
      same_as_listed "$out" "$size" "$sha" || rc=$?
      case "$rc" in
        0) already=$((already + 1)) ;;
        1) skip "$p" "a different file is already at $out, and it is not written over" ;;
        *) skip "$p" "a file is already at $out and could not be compared with the Drive's, and it is not written over" ;;
      esac
    else
      skip "$p" "a folder or a link is already at $out"
    fi
    return 0
  fi

  if ! fetch "$BASE_URL/api/v1/drives/$id/files/$(urlenc_path "$p")" "$part"; then
    fail "$p" "$FETCH_ERROR"
    return 0
  fi
  rc=0
  same_as_listed "$part" "$size" "$sha" || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    rm -f -- "$part"
    fail "$p" "what arrived is not the file the Drive lists: its size or sha256 differs"
    return 0
  fi
  # -n: if something took the name in the meantime it is left alone, and
  # the download is still at its temporary name.
  mv -n -- "$part" "$out" 2>/dev/null || true
  if [[ -e "$part" ]]; then
    rm -f -- "$part"
    fail "$p" "it could not be given its name in $to"
    return 0
  fi
  exported=$((exported + 1))
  return 0
}

case "$CMD" in
  ls)
    if [[ $# -eq 0 ]]; then
      [[ -z "$DRIVE_TOKEN" ]] || die "drive tokens cannot list drives; pass a drv_ id"
      api_json "$BASE_URL/api/v1/drives" | "$JQ_BIN" .
    else
      id=$(resolve_drive "$1")
      prefix="${2:-}"
      api_json "$BASE_URL/api/v1/drives/$id/files?prefix=$(urlenc "$prefix")&limit=200" | "$JQ_BIN" .
    fi
    ;;
  cat)
    [[ $# -eq 2 ]] || die "usage: drive.sh cat <drive> <path>"
    id=$(resolve_drive "$1")
    tmp=$(mktemp)
    fetch "$BASE_URL/api/v1/drives/$id/files/$(urlenc_path "$2")" "$tmp" || die "$FETCH_ERROR"
    cat "$tmp"
    rm -f -- "$tmp"
    ;;
  export)
    [[ $# -ge 1 ]] || die "usage: drive.sh export <drive> [folder] --to <local-folder> [--dry-run]"
    id=$(resolve_drive "$1"); shift
    prefix=""
    if [[ $# -gt 0 && "$1" != --* ]]; then
      prefix="$1"; shift
      while [[ "$prefix" == */ ]]; do prefix="${prefix%/}"; done
    fi
    to=""; dry=0
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --to) to="${2:-}"; shift; [[ $# -eq 0 ]] || shift ;;
        --dry-run) dry=1; shift ;;
        *) die "unexpected export argument: $1" ;;
      esac
    done
    [[ -n "$to" ]] || die "--to is required"

    # A folder is asked for with its slash: the API matches a prefix as
    # text, and "notes" would also bring "notes-old/".
    list_prefix=""
    [[ -z "$prefix" ]] || list_prefix="$prefix/"

    part_dir=""
    part_dir_name=""
    part=""
    page=$(mktemp)
    cleanup() {
      rm -f -- "$page" "$page.err"
      [[ -z "$part_dir" ]] || rm -rf -- "$part_dir"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ "$dry" -ne 1 ]]; then
      mkdir -p -- "$to" || die "could not make $to"
      to=$(CDPATH='' cd -- "$to" && pwd -P)
      # Downloads arrive here, under a short name, and are renamed when
      # they are whole. A name beside the file (name.part) would be too
      # long for a file whose own name is near the 255-byte limit.
      part_dir=$(mktemp -d "$to/.drive-export.XXXXXX") || die "could not write in $to"
      part_dir_name="${part_dir##*/}"
      part="$part_dir/part"
      find_hash_tool
    fi

    cursor=""
    pages=0
    while true; do
      url="$BASE_URL/api/v1/drives/$id/files?prefix=$(urlenc "$list_prefix")&limit=200"
      [[ -z "$cursor" ]] || url="$url&cursor=$(urlenc "$cursor")"
      if ! fetch "$url" "$page"; then
        [[ "$pages" -gt 0 ]] || die "$FETCH_ERROR"
        echo "error: the Drive's file list could not be read: $FETCH_ERROR" >&2
        echo "The export is not complete: files after this point were not looked at." >&2
        export_totals || true
        exit 1
      fi
      if ! "$JQ_BIN" -e '(.files | type) == "array"' "$page" >/dev/null 2>&1; then
        echo "error: the Drive's file list was not what the API returns; nothing more was exported" >&2
        export_totals || true
        exit 1
      fi
      pages=$((pages + 1))
      while IFS=$'\037' read -r kind f1 f2 f3; do
        case "$kind" in
          S) export_one "$f1" "$f2" "$f3" ;;
          U) skip "$f1" "a name that cannot be written inside the folder: an empty, \".\" or \"..\" part, a leading slash, a control character or a backslash" ;;
        esac
      done < <("$JQ_BIN" -r "$LISTING_LINES" "$page")
      next=$("$JQ_BIN" -r '.nextCursor | if type == "string" then . else "" end' "$page")
      [[ -n "$next" ]] || break
      if [[ "$next" == "$cursor" ]]; then
        echo "error: the Drive's file list did not move on to its next page; nothing more was exported" >&2
        export_totals || true
        exit 1
      fi
      cursor="$next"
    done

    if [[ -n "$list_prefix" && $((exported + already + skipped + failed)) -eq 0 ]]; then
      echo "no files under $list_prefix (the second argument is a folder; 'drive.sh cat' prints one file)" >&2
    fi
    export_totals || exit 1
    ;;
  *)
    die "unknown command: $CMD"
    ;;
esac
