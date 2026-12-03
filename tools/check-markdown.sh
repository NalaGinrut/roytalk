#!/bin/bash
# roytalk -- check an essay as an agent receives it: the Markdown edition,
# the /posts/<slug>.md address, and the headers that send HTML to browsers.
#
# Run it after a deploy, on the server, so the database has the same essays
# the site serves:
#   tools/check-markdown.sh
# or against a local server, naming the essay:
#   tools/check-markdown.sh --base http://127.0.0.1:3000 first-test-piece
#
# Without SLUG it takes the newest published essay from the database in
# conf/artanis.conf. The draft check also needs that database; when it is not
# reachable (checking a remote site from elsewhere) that check is skipped.
#
# It only reads: GET and HEAD requests, plus SELECTs when a slug must be found.
# Exit status is 1 if any check fails.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$APP_DIR/conf/artanis.conf"
conf() { sed -n "s/^$1 = //p" "$CONF" | head -1; }

usage() {
  cat <<'EOF'
Usage: tools/check-markdown.sh [--base URL] [SLUG]

Checks content negotiation for one essay:
  * Accept: text/markdown gets Markdown, with Vary, Link canonical, private cache
  * /posts/<slug>.md returns the same bytes, ignores Accept, is public-cached
  * a browser's Accept (or none) gets HTML, still varying on Accept
  * the HTML <head> links the .md address
  * an unpublished essay is 404 either way

  --base URL   site root to check (default https://<host.name>)
  SLUG         essay to check; default: newest published in the local database

Examples:
  tools/check-markdown.sh
  tools/check-markdown.sh --base http://127.0.0.1:3000 first-test-piece
EOF
}

BASE="https://$(conf host.name)"
SLUG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --base)
      [ $# -ge 2 ] || { echo "--base needs a URL" >&2; exit 2; }
      BASE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) SLUG="$1"; shift ;;
  esac
done
BASE="${BASE%/}"

# ------------------------------------------------------------------ database

DB_NAME=$(conf db.name)
DB_USER=$(conf db.username)
DB_ADDR=$(conf db.addr)
DB_HOST=${DB_ADDR%:*}
DB_PORT=${DB_ADDR##*:}
export PGPASSWORD="$(conf db.passwd)"

db_query() {
  psql --host="$DB_HOST" --port="$DB_PORT" --username="$DB_USER" \
       --dbname="$DB_NAME" -Atc "$1" 2>/dev/null
}

DB_READY=0
if command -v psql >/dev/null 2>&1 && [ -n "$DB_NAME" ] && [ -n "$DB_ADDR" ] \
   && [ "$(db_query 'select 1' || true)" = "1" ]; then
  DB_READY=1
fi

if [ -z "$SLUG" ]; then
  if [ "$DB_READY" != 1 ]; then
    echo "No SLUG given and the local database is not reachable." >&2
    usage >&2
    exit 2
  fi
  SLUG=$(db_query "select slug from posts where status = 'published'
                   order by published_at desc nulls last limit 1" || true)
  if [ -z "$SLUG" ]; then
    echo "No published essay found in the database." >&2
    exit 2
  fi
fi

URL="$BASE/posts/$SLUG"
MD_URL="$URL.md"

# ------------------------------------------------------------------ reporting

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/roytalk-md-check.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

fails=0
ok()   { printf 'ok    %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; fails=$((fails+1)); }
skip() { printf 'skip  %s\n' "$*"; }

# The value of header NAME, case-insensitive, from a saved header file.
header() {
  tr -d '\r' < "$1" | grep -i "^$2:" | head -1 \
    | sed 's/^[^:]*:[[:space:]]*//' || true
}

has() { printf '%s' "$1" | grep -qi -- "$2"; }

lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

code_ok() { # want got label
  if [ "$2" = "$1" ]; then
    ok "$3 ($1)"
  else
    bad "$3: expected $1, got ${2:-no response}"
  fi
}

type_ok() { # saved header file want label
  local ct
  ct=$(header "$1" Content-Type)
  case "$(lower "$ct")" in
    "$2"*) ok "$3: Content-Type $(printf '%s' "$ct" | cut -d';' -f1)" ;;
    *)     bad "$3: Content-Type ${ct:-missing} (want $2)" ;;
  esac
}

echo "checking $URL"
echo

# ------------------------------------------------------------------ negotiated Markdown

code=$(curl -sS --max-time 20 -I -H "Accept: text/markdown" \
            -o "$WORK/md.head" -w '%{http_code}' "$URL" || true)
code_ok 200 "$code" "HEAD with Accept: text/markdown"
type_ok "$WORK/md.head" text/markdown "negotiated Markdown"

vary=$(header "$WORK/md.head" Vary)
if has "$vary" accept; then
  ok "negotiated Markdown says Vary: $(printf '%s' "$vary" | tr -d '[:space:]')"
else
  bad "negotiated Markdown Vary: ${vary:-missing} (want Accept)"
fi

link=$(header "$WORK/md.head" Link)
if has "$link" "<$URL>" && has "$link" 'rel="canonical"'; then
  ok "negotiated Markdown links the canonical HTML URL"
else
  bad "negotiated Markdown Link: ${link:-missing} (want <$URL>; rel=\"canonical\")"
fi

cc=$(header "$WORK/md.head" Cache-Control)
if has "$cc" private; then
  ok "negotiated Markdown is privately cached"
else
  bad "negotiated Markdown Cache-Control: ${cc:-missing} (want private)"
fi

code=$(curl -sS --max-time 20 -H "Accept: text/markdown" \
            -o "$WORK/negotiated.md" -w '%{http_code}' "$URL" || true)
code_ok 200 "$code" "GET with Accept: text/markdown"

if [ "$(head -n 1 "$WORK/negotiated.md")" = "---" ]; then
  ok "body starts with YAML front matter"
else
  bad "body does not start with YAML front matter"
fi

if grep -qxF "canonical: $URL" "$WORK/negotiated.md"; then
  ok "front matter canonical is the HTML URL"
else
  bad "front matter canonical: expected canonical: $URL"
fi

if python3 -c 'import yaml' >/dev/null 2>&1; then
  if python3 - "$WORK/negotiated.md" "$URL" <<'PY'
import sys
import yaml

path, want = sys.argv[1], sys.argv[2]
text = open(path, encoding='utf-8').read()
if not text.startswith('---\n'):
    sys.exit('no front matter')
end = text.find('\n---\n', 4)
if end < 0:
    sys.exit('front matter is not closed')
meta = yaml.safe_load(text[4:end])
if not isinstance(meta, dict):
    sys.exit('front matter is not a mapping')
for key in ('title', 'description', 'author', 'lang', 'canonical'):
    if key not in meta:
        sys.exit('missing ' + key)
if meta['canonical'] != want:
    sys.exit('canonical is %r, want %r' % (meta['canonical'], want))
if not isinstance(meta.get('tags', []), list):
    sys.exit('tags is not a list')
print('      title: %s' % meta['title'])
PY
  then
    ok "front matter parses as YAML"
  else
    bad "front matter is not valid YAML"
  fi
else
  skip "python3 with PyYAML not installed; front matter not parsed"
fi

# A relative link still works on the site but means nothing offline. Code
# blocks are the author's text and may legitimately show such paths, hence a
# warning rather than a failure.
{
  grep -n '](/' "$WORK/negotiated.md" | grep -v '](//' || true
  grep -nE '(src|href)="/[^/]' "$WORK/negotiated.md" || true
  grep -nE "(src|href)='/[^/]" "$WORK/negotiated.md" || true
} > "$WORK/relative.txt"
if [ -s "$WORK/relative.txt" ]; then
  printf 'warn  site-relative link(s) left in the body (fine inside code blocks):\n'
  sed 's/^/      /' "$WORK/relative.txt"
fi

# ------------------------------------------------------------------ the .md address

code=$(curl -sS --max-time 20 -D "$WORK/dotmd.head" -o "$WORK/dotmd.md" \
            -w '%{http_code}' "$MD_URL" || true)
code_ok 200 "$code" "GET $MD_URL"
type_ok "$WORK/dotmd.head" text/markdown ".md address"

cc=$(header "$WORK/dotmd.head" Cache-Control)
if has "$cc" public; then
  ok ".md address is publicly cached"
else
  bad ".md address Cache-Control: ${cc:-missing} (want public)"
fi

if cmp -s "$WORK/negotiated.md" "$WORK/dotmd.md"; then
  ok ".md body is identical to the negotiated body"
else
  bad ".md body differs from the negotiated body"
fi

curl -sS --max-time 20 -H "Accept: text/html" -o "$WORK/dotmd-html.md" "$MD_URL"
if cmp -s "$WORK/negotiated.md" "$WORK/dotmd-html.md"; then
  ok ".md addresses ignore Accept: text/html"
else
  bad ".md with Accept: text/html is not the Markdown body"
fi

# ------------------------------------------------------------------ HTML

BROWSER='text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8'

code=$(curl -sS --max-time 20 -I -H "Accept: text/html" \
            -o "$WORK/html.head" -w '%{http_code}' "$URL" || true)
code_ok 200 "$code" "HEAD with Accept: text/html"
type_ok "$WORK/html.head" text/html "HTML"

vary=$(header "$WORK/html.head" Vary)
if has "$vary" accept; then
  ok "HTML says Vary: $(printf '%s' "$vary" | tr -d '[:space:]')"
else
  bad "HTML Vary: ${vary:-missing} (want Accept)"
fi

cc=$(header "$WORK/html.head" Cache-Control)
if has "$cc" public; then
  ok "HTML keeps its public cache"
else
  bad "HTML Cache-Control: ${cc:-missing} (want public)"
fi

code=$(curl -sS --max-time 20 -I -H "Accept: $BROWSER" \
            -o "$WORK/browser.head" -w '%{http_code}' "$URL" || true)
type_ok "$WORK/browser.head" text/html "a browser's Accept"

code=$(curl -sS --max-time 20 -I -H "Accept: */*" \
            -o "$WORK/star.head" -w '%{http_code}' "$URL" || true)
type_ok "$WORK/star.head" text/html "Accept: */*"

code=$(curl -sS --max-time 20 -I -H "Accept:" \
            -o "$WORK/none.head" -w '%{http_code}' "$URL" || true)
type_ok "$WORK/none.head" text/html "no Accept header"

curl -sS --max-time 20 -H "Accept: $BROWSER" -o "$WORK/html.body" "$URL"
needle="rel=\"alternate\" type=\"text/markdown\" href=\"$MD_URL\""
if grep -qF "$needle" "$WORK/html.body"; then
  ok "HTML <head> advertises $MD_URL"
else
  bad "HTML <head> lacks <link $needle>"
fi

# ------------------------------------------------------------------ drafts

if [ "$DB_READY" = 1 ]; then
  draft=$(db_query "select slug from posts where status <> 'published'
                    order by updated_at desc limit 1" || true)
  if [ -n "$draft" ]; then
    code=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' \
                -H "Accept: text/markdown" "$BASE/posts/$draft" || true)
    code_ok 404 "$code" "unpublished essay as Markdown ($draft)"
    code=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' \
                "$BASE/posts/$draft.md" || true)
    code_ok 404 "$code" "unpublished essay by .md ($draft)"
  else
    skip "no unpublished essay in the database; draft check not run"
  fi
else
  skip "database not reachable; draft check not run"
fi

# ------------------------------------------------------------------ summary

echo
if [ "$fails" -eq 0 ]; then
  echo "all checks passed"
else
  echo "$fails check(s) failed"
  exit 1
fi
