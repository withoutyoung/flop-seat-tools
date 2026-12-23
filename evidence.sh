#!/usr/bin/env bash
# evidence.sh: save a FLOP validator seat's logs, heights and memory before a restart destroys them.
# Read-only: it starts, stops, creates and executes nothing in any container.
#
#   evidence.sh [--dir <bundle dir>] [--out <dir>] [--since <duration, default 2h>]
#
# Not an official FLOP release. MIT, Hybiscus. See README.md for exactly what is redacted.
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "bash 4 or later is required" >&2; exit 2; }
set -euo pipefail
umask 077
export LC_ALL=C

LOG_CAP=52428800 # newest bytes kept per service, after redaction

usage() { sed -n '2,7s/^# \{0,1\}//p' "$0"; }
die() { echo "evidence.sh: $*" >&2; exit 1; }

dir=. out=${HOME:?}/flop-evidence since=2h
while [ $# -gt 0 ]; do
  case "$1" in
    --dir|--out|--since)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "$1 needs a value" >&2; exit 2; }
      case "$1" in --dir) dir=$2 ;; --out) out=$2 ;; --since) since=$2 ;; esac
      shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ "$since" =~ ^([0-9]+[smh])+$ ]] || { echo "--since takes a duration such as 30m, 2h or 1h30m" >&2; exit 2; }
for tool in docker jq curl tar awk; do command -v "$tool" >/dev/null || die "$tool is required"; done

mkdir -p "$out"; out=$(cd -P "$out" && pwd)
cd -P "$dir" 2>/dev/null || die "cannot enter bundle directory: $dir"
[ -e .env ] && [ -e docker-compose.validator-join.yml ] || die "$PWD is not a validator bundle directory (use --dir)"
if [ ! -O .env ]; then
  owner=$(ls -ld .env | awk '{print $3}')
  die "run this as the service user that owns the bundle: sudo -u $owner -H bash evidence.sh --dir $PWD"
fi
[ -r .env ] || die "cannot read .env, so its secret values could not be removed from the output"
case "$out/" in "$PWD"/*) die "--out must be outside the bundle directory" ;; esac
project=$(sed -n 's/^COMPOSE_PROJECT_NAME="\(.*\)"$/\1/p' .env)
[ -n "$project" ] || die "no COMPOSE_PROJECT_NAME in .env: not a validator bundle directory"
free_kb=$(df -Pk "$out" | awk 'NR==2{print $4}')
[ "${free_kb:-0}" -ge 409600 ] || die "less than 400 MiB free in $out (use --out)"

# ---- redaction -------------------------------------------------------------------------------
# .env values are read by the scripts themselves and compared inside them. They never appear in arguments,
# the environment or a file. Variables in PUBLIC keep their value in the output. Every other value of 8
# characters or more is a secret, except the ordinary ones: see ordinary() and the README.
PUBLIC="COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES FLOP_NODE_IMAGE FLOP_DA_VALIDATOR_IMAGE FLOP_DA_INGRESS_IMAGE CHAIN CHAIN_SPEC_FILE EXPECTED_GENESIS_HASH HOST_IP PUBLIC_ADDR P2P_PUBLIC_PORT DA_PUBLIC_PORT BOOTNODES RESERVED_NODES NODE_ROLE RPC_BIND_IP RPC_METHODS STATE_PRUNING BLOCKS_PRUNING POOL_TYPE TRIE_CACHE_SIZE DB_CACHE DA_PUBLIC_ENDPOINT VALIDATOR_RESTART_POLICY"
# Never removed, whatever the variable is called: without these words the output is useless.
COMMON="validator da-validator da-ingress zkv-relay testnet flop-testnet flop_testnet production development localhost disabled enabled unless-stopped on-failure json-file journald redacted"
# Flags whose value is removed, also with something in front: --node-key, --keystore-password-filename.
SECRET_FLAGS="suri|seed|mnemonic|phrase|passphrase|password|password-filename|passwd|pwd|secret|token|key|auth"
SENSITIVE="SECRET|SEED|MNEMONIC|PHRASE|SURI|KEY|TOKEN|PASS|PWD|AUTH|CRED|PRIVATE|WEBHOOK|DSN|COOKIE"

# shellcheck disable=SC2016
AWK_LOAD='
# Values that stay visible: common words, image names and, if the variable name does not sound secret, plain
# words of up to 12 letters, whole numbers and anything that is part of a public value.
function ordinary(name, v, loud,  l) {
  l = tolower(v)
  if (l in common) return 1
  if (l ~ /^[a-z0-9][a-z0-9._:\/-]*(@sha256:[0-9a-f]+)?$/ && (l ~ /@sha256:[0-9a-f]+$/ || (!loud && name ~ /_(IMAGE|VERSION|TAG)$/))) return 1
  if (loud) return 0
  return (length(v) <= 12 && v ~ /^([A-Za-z]?[a-z]+|[A-Z]+)$/) || v ~ /^[0-9]+$/ || index(public, l) > 0
}
function add(v) {
  v = tolower(v)
  if (length(v) >= 8 && !(v in seen) && !(v in common)) { seen[v] = 1; val[++nv] = v }
  if (substr(v, 1, 2) == "0x") add(substr(v, 3))
}
function trim(v) { sub(/^[ \t\r]+/, "", v); sub(/[ \t\r]+$/, "", v); return v }
# Undoes backslash escapes. all = 0: only escaped quotes and backslashes.
function unescape(v, all,  o, i, c, d) {
  if (!index(v, "\\")) return v
  o = ""
  for (i = 1; i <= length(v); i++) {
    c = substr(v, i, 1); d = substr(v, i + 1, 1)
    if (c != "\\" || d == "") { o = o c; continue }
    if (d == "\"" || d == "\047" || d == "\\") { o = o d; i++ }
    else if (!all) o = o c
    else { o = o (d == "n" ? "\n" : d == "r" ? "\r" : d == "t" ? "\t" : d); i++ }
  }
  return o
}
function dollars(v,  o, p) {
  o = ""
  while ((p = index(v, "$$")) > 0) { o = o substr(v, 1, p); v = substr(v, p + 2) }
  return o v
}
function escaped(v,  o, i, c) { # as it looks inside a JSON string
  o = ""
  for (i = 1; i <= length(v); i++) { c = substr(v, i, 1); o = o (c == "\"" || c == "\\" ? "\\" : "") c }
  return o
}
# One reading of a value: each of its lines, and the parts left when quotes or $VARIABLES are taken out.
function text(name, v, loud,  a, b, n, m, i, j, u) {
  n = split(v, a, /\n/)
  for (i = 1; i <= n; i++) {
    a[i] = trim(a[i])
    if (length(a[i]) < 8 || ordinary(name, a[i], loud)) continue
    add(a[i]); add(escaped(a[i]))
    if (match(a[i], /:\/\/[^\/ ]+@/)) { u = substr(a[i], RSTART + 3, RLENGTH - 4); if (j = index(u, ":")) add(substr(u, j + 1)) }
    m = split(a[i], b, /[ \t\r"\047`\\${}#]+/)
    for (j = 1; j <= m; j++) if (!ordinary(name, b[j], 0)) add(b[j])
    if (!loud) continue
    m = split(a[i], b, /[ \t\r"\047`\\${}#,;:=@&?|]+/)
    for (j = 1; j <= m; j++) if (!ordinary(name, b[j], 0)) add(b[j])
  }
}
function value(name, v, loud) { # every reading: programs disagree about escapes and $$
  text(name, v, loud); text(name, unescape(v, 0), loud); text(name, unescape(v, 1), loud)
  text(name, dollars(v), loud); text(name, dollars(unescape(v, 0)), loud); text(name, dollars(unescape(v, 1)), loud)
}
function closing(v, q,  i, c) { # position of the closing quote, 0 if there is none
  for (i = 1; i <= length(v); i++) { c = substr(v, i, 1); if (c == "\\") i++; else if (c == q) return i }
  return 0
}
function load(  line, lines, n, i, j, k, w, name, v, q, off, loud, t) {
  n = split(COMMON_WORDS, w, " "); for (i = 1; i <= n; i++) common[w[i]] = 1
  n = split(PUBLIC_NAMES, w, " "); for (i = 1; i <= n; i++) ispub[w[i]] = 1
  n = 0; public = "\n"
  while ((k = (getline line < ".env")) > 0) { sub(/\r$/, "", line); lines[++n] = line }
  if (k < 0 || n == 0) { print "cannot read .env" > "/dev/stderr"; exit 3 }
  for (i = 1; i <= n; i++) if (match(lines[i], ASSIGNMENT)) {
    name = substr(lines[i], 1, RLENGTH - 1); sub(/^[ \t]*(export[ \t]+)?/, "", name); sub(/[ \t]+$/, "", name)
    if (name in ispub) public = public tolower(substr(lines[i], RLENGTH + 1)) "\n"
  }
  for (i = 1; i <= n; i++) {
    line = lines[i]; off = 0
    if (line ~ /^[ \t]*#/) { off = 1; sub(/^[ \t#]+/, "", line) }
    if (!match(line, ASSIGNMENT)) { if (!off) value("", line, 1); continue } # the rest of a multi-line value
    v = trim(substr(line, RLENGTH + 1))
    name = substr(line, 1, RLENGTH - 1); sub(/^[ \t]*(export[ \t]+)?/, "", name); sub(/[ \t]+$/, "", name)
    if (name in ispub) continue
    loud = toupper(name) ~ SENSITIVE_NAMES
    if (off && !loud) continue # a comment, unless it is a secret that was commented out
    q = substr(v, 1, 1)
    if (q != "\"" && q != "\047") { value(name, v, loud); sub(/[ \t]+#.*$/, "", v); value(name, v, loud); continue }
    t = substr(v, 2); k = closing(t, q)
    if (!k && (j = index(t, q))) k = j
    if (k) {
      value(name, substr(t, 1, k - 1), loud); v = trim(substr(t, k + 1))
      if (v != "" && v !~ /^#/) { value(name, v, loud); value(name, substr(t, 1, k - 1) v, loud); value(name, q t, loud) }
      continue
    }
    value(name, t, loud)
    for (j = i + 1; j <= n && !k; j++) { t = t "\n" lines[j]; k = closing(t, q) }
    if (k) value(name, substr(t, 1, k - 1), loud)
  }
  for (i = 1; i < nv; i++) for (j = i + 1; j <= nv; j++) # longest first
    if (length(val[j]) > length(val[i])) { t = val[i]; val[i] = val[j]; val[j] = t }
}
BEGIN {
  COMMON_WORDS = "'"$COMMON"'"; PUBLIC_NAMES = "'"$PUBLIC"'"; SENSITIVE_NAMES = "'"$SENSITIVE"'"; SECRET_FLAGS = "'"$SECRET_FLAGS"'"
  ASSIGNMENT = "^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_.-]*[ \t]*[=:]"
  load()
}
'
# shellcheck disable=SC2016
AWK_REDACT='
function times(s, n,  o) { o = ""; while (n-- > 0) o = o s; return o }
function literal(s, v,  p, o) {
  o = ""
  while ((p = index(tolower(s), v)) > 0) { o = o substr(s, 1, p - 1) R; s = substr(s, p + length(v)) }
  return o s
}
# 12 or more words of 3 to 8 letters in a row are a mnemonic, in any case and however they are separated: by
# spaces, tabs, quotes, commas, dashes, brackets, numbering, terminal control sequences or escaped line breaks.
# Colons, slashes and dots count only if the same one stands between all of the words. A derivation path or
# password behind the last word goes too. Words that are in no BIP39 phrase end a run, so most sentences survive.
function phrase(s,  o, rest, run, from, to, pos, w, gap, kind, last, prev) {
  o = ""; rest = s; run = 0; from = 0; pos = 0; last = ""; prev = 0
  while (match(rest, /[A-Za-z]+/)) {
    w = tolower(substr(rest, RSTART, RLENGTH)); gap = substr(rest, 1, RSTART - 1)
    if (substr(gap, length(gap)) == "\\" && w ~ /^[nrt]./) { # \n in front of a word
      gap = gap substr(w, 1, 1); w = substr(w, 2); RSTART++; RLENGTH--
    }
    kind = gap ~ GAP ? "any" : gap ~ GAP_ONE ? (index(gap, ":") ? ":" : index(gap, "/") ? "/" : ".") : ""
    if (run && kind == "") { if (run >= 12) break; run = 0 }
    if (run > 1 && kind != last) { if (run >= 12) break; run = 1; from = prev } # the word before starts a new run
    last = kind
    if (length(w) >= 3 && length(w) <= 8 && !(w in never)) { prev = pos + RSTART; if (!run++) from = prev; to = prev + RLENGTH - 1 }
    else if (gap ~ /\\+$/ && w ~ /^[nrt]$/) { } # \n between two words
    else { if (run >= 12) break; run = 0 }
    pos += RSTART + RLENGTH - 1; rest = substr(rest, RSTART + RLENGTH)
  }
  if (run < 12) return s
  o = substr(s, 1, from - 1) R; rest = substr(s, to + 1)
  if (rest ~ /^\\*\//) { if (match(rest, /["\047`]/)) rest = substr(rest, RSTART); else rest = "" }
  return o phrase(rest)
}
# 64 or more hex digits that start within 34 characters after a secret-sounding word.
function hexkey(s,  o, e) {
  o = ""
  while (match(tolower(s), KW)) {
    e = RSTART + RLENGTH - 1; o = o substr(s, 1, e); s = substr(s, e + 1)
    if (match(tolower(s), HEX) && RSTART <= 34) { o = o substr(s, 1, RSTART - 1) R; s = substr(s, RSTART + RLENGTH) }
  }
  return o s
}
# Length of a quoted text that starts behind the opening quote q (which may carry backslashes), without its end.
function quoted(s, q,  c, k, i, n) {
  c = substr(q, length(q)); k = length(q) - 1; n = 0
  for (i = 1; i <= length(s); i++) {
    if (substr(s, i, 1) == "\\") { n++; continue }
    if (substr(s, i, 1) == c && n <= k) return i - 1 - n
    n = 0
  }
  return length(s)
}
# Removes what follows each match of re. A quoted value goes as a whole. An unquoted one goes to the end of the
# line (how = "line"), to the end of the text in quotes that it is in or else of the line ("header"), or to the
# next space or quote ("word"; behind a name in quotes, as in JSON, also to the next separator).
# need = 1: only after a colon or equals sign, or if the match is a --flag.
function after(s, re, how, need,  o, flag, key, sep, q, n, got, open) {
  o = ""
  while (match(tolower(s), re)) {
    if (how == "header") { open = o substr(s, 1, RSTART - 1); open = match(open, /\\*["\047`]$/) ? substr(open, RSTART) : ""; match(tolower(s), re) }
    flag = substr(s, 1, RSTART + RLENGTH - 1) ~ /(^|[^A-Za-z0-9-])--?[A-Za-z0-9_-]*$/
    o = o substr(s, 1, RSTART + RLENGTH - 1); s = substr(s, RSTART + RLENGTH)
    if (s ~ /^[A-Za-z0-9_-]/) continue # part of a longer word
    key = ""; sep = ""; q = ""; got = 0
    if (match(s, /^\\*["\047`]/)) key = substr(s, 1, RLENGTH)
    n = length(key)
    if (match(substr(s, n + 1), flag || how == "header" ? "^[ \t]*(=>|[:=,])*[ \t]*" : "^[ \t]*(=>|[:=])*[ \t]*")) sep = substr(s, n + 1, RLENGTH)
    if (sep == "" && (key == "" || substr(s, n + 1, 1) ~ /^[] \t,;:)}]?$/)) continue # only the word itself
    if (sep == "") { q = key; key = "" } # seed"value"
    if (need && !flag && sep !~ /[:=]/ && !(how == "header" && sep ~ /,/)) continue
    if (key != "" && sep ~ /^[ \t]*$/ && how != "line") continue
    if (q == "") { o = o key sep; s = substr(s, length(key sep) + 1) }
    if (match(s, /^[A-Za-z]+\(\\*["\047`]/)) { n = index(s, "("); o = o substr(s, 1, n); s = substr(s, n + 1) } # Some("value")
    if (match(s, /^\\*["\047`]/)) {
      q = substr(s, 1, RLENGTH); o = o q; s = substr(s, RLENGTH + 1); n = quoted(s, q)
      if (n) { o = o R; s = substr(s, n + 1) }
      if (substr(s, 1, length(q)) == q) { o = o q; s = substr(s, length(q) + 1) }
      if (match(s, /^[^] \t,;})&"\047`\\]+/)) { if (!n) o = o R; s = substr(s, RLENGTH + 1) } # "value"//path
      continue
    }
    if (index(s, R "&") == 1) { o = o R; s = substr(s, length(R) + 1); continue } # done by query()
    if (how == "word") got = flag ? match(s, /^[^ \t]+/) : key != "" ? match(s, /^[^] \t"\047`,}&)]+/) : match(s, /^[^ \t"\047`]+/)
    else if (how == "header") { RLENGTH = open == "" ? length(s) : quoted(s, open); got = RLENGTH > 0 }
    else if (key != "" && s ~ /^\[/) got = match(s, /^[^]]+/)
    else if (key != "") got = match(s, /^[^,}]+/)
    else got = match(s, /^.+/)
    if (got) { o = o R; s = substr(s, RLENGTH + 1) }
  }
  return o s
}
function path(s, re,  o) { # removes the rest of a URL behind re
  o = ""
  while (match(tolower(s), re)) {
    o = o substr(s, 1, RSTART + RLENGTH - 1); s = substr(s, RSTART + RLENGTH)
    if (match(s, /^[^ \t"\047`<>)]+/)) { o = o R; s = substr(s, RLENGTH + 1) }
  }
  return o s
}
function query(s,  o) { # ?key=value and &token=value in a URL, up to the next &
  o = ""
  while (match(tolower(s), QUERY)) {
    o = o substr(s, 1, RSTART + RLENGTH - 1); s = substr(s, RSTART + RLENGTH)
    if (match(s, /^[^& \t"\047`<>\\#]+/)) { o = o R; s = substr(s, RLENGTH + 1) }
  }
  return o s
}
function userinfo(s,  o) { # ://user:password@ and ://token@
  o = ""
  while (match(s, /:\\*\/\\*\/[^\/ \t"\047`\\]*@/)) {
    o = o substr(s, 1, RSTART - 1); s = substr(s, RSTART); match(s, /^:\\*\/\\*\//)
    o = o substr(s, 1, RLENGTH) R "@"; match(s, /^:\\*\/\\*\/[^\/ \t"\047`\\]*@/); s = substr(s, RLENGTH + 1)
  }
  return o s
}
function phrases(s,  t) { # the cheap test first: 12 words
  if (length(s) < 47) return s
  t = tolower(s)
  return gsub(/[a-z][a-z][a-z]+/, "", t) >= 12 ? phrase(s) : s
}
function known(s,  low, i) { # the values from .env
  low = tolower(s)
  for (i = 1; i <= nv; i++) if (index(low, val[i])) { s = literal(s, val[i]); low = tolower(s) }
  return s
}
function telegram(s,  o, t, e) { # 8 to 10 digits, a colon, 35 characters
  o = ""
  while (match(s, TELEGRAM)) {
    e = RSTART + RLENGTH; t = substr(s, e, 1)
    o = o substr(s, 1, RSTART - 1) (t ~ /[A-Za-z0-9_-]/ ? substr(s, RSTART, RLENGTH) : R); s = substr(s, e)
  }
  return o s
}
BEGIN {
  R = "<redacted>"
  HEX = "(0x)?" times("[0-9a-f]", 64) "[0-9a-f]*"
  TELEGRAM = times("[0-9]", 8) "[0-9]*:" times("[A-Za-z0-9_-]", 35)
  # \001 stands for a terminal control sequence, see below.
  GAP = "^(([] \t\r\001\"\047`,;|()[]|\\\\+[nrt]?|[0-9]+[.):]?|%20)+|[_+-]| - )$"
  GAP_ONE = "^[ \001\"\047`]*[:/.][ \001\"\047`]*$"
  n = split("the and for from was are not has been its with but were our peer node block suri mnemonic", w, " ")
  for (i = 1; i <= n; i++) never[w[i]] = 1
  KW = "(secret|seed|mnemonic|suri|private[ _-]?key|node[ _-]?key|password|passphrase)"
  PHRASE = "(suri|(secret|recovery|backup|seed|mnemonic)[ _-]?(phrase|words|seed)|seed|mnemonic|secret[ _-]?(key[ _-]?)?uri)"
  PASS = "(secret|private[ _-]?key|node[ _-]?key|password|passwd|pwd|token|api[ _-]?key|secret[ _-]?key|access[ _-]?key)"
  FLAG = "(^|[^a-z0-9-])--?([a-z0-9_-]*[_-])?(" SECRET_FLAGS ")"
  QUERY = "[?&;]([a-z0-9_.-]*[_.-])?(key|apikey|accesskey|token|secret|password|passwd|pwd|auth)="
}
# The cheap tests in front only skip work on lines that cannot match; busy nodes log a lot.
{
  # Spaces and URL characters that JSON writes as \u..., and no-break spaces.
  if (index($0, "\\u00")) { gsub(/\\+u00(20|[aA]0)/, " "); gsub(/\\+u0026/, "\\&"); gsub(/\\+u003[dD]/, "=") }
  if (index($0, "\302\240")) gsub(/\302\240/, " ")
  # Terminal control sequences go, also written as \x1b or \u001b. They can stand between two words or inside of
  # one, so the line is searched for both: first with a mark in their place, then without.
  if (index($0, "\033") || $0 ~ /\\(u001[bB]|x1[bB]|033)\[/) {
    gsub(/\001/, "")
    gsub(/(\033|\\+(u001[bB]|x1[bB]|033))\[[0-?]*[ -\/]*[@-~]/, "\001")
    gsub(/\033[]PX^_][^\007\033]*(\007|\033\\)?/, "\001"); gsub(/\033[ -\/]*[0-~]?/, "\001")
    $0 = phrases(known($0)); gsub(/\001/, "")
  }
  $0 = phrases(known($0))
  if (index($0, "@")) $0 = userinfo($0)
  if (index($0, "=")) $0 = query($0)
  low = tolower($0)
  if (low ~ /secret|seed|mnemonic|suri|key|pass|pwd|token|bearer|phrase|authorization|backup|recovery/) {
    $0 = hexkey($0); $0 = after($0, PHRASE, "line", 0); $0 = after($0, "phrase", "line", 1); $0 = after($0, "authorization", "header", 1)
    $0 = after($0, PASS, "word", 1); $0 = after($0, "bearer", "word", 0)
  }
  if (index(low, "cookie")) $0 = after($0, "cookie", "header", 1)
  if (low ~ /-[a-z0-9_-]*(suri|seed|mnemonic|phrase|pass|pwd|secret|token|key|auth)/) $0 = after($0, FLAG, "word", 1)
  if (low ~ /hook/) { $0 = path($0, "hooks?\\.[a-z0-9.-]+(:[0-9]+)?\\\\*/"); $0 = path($0, "webhooks?[a-z0-9.-]*(:[0-9]+)?\\\\*/") }
  if ($0 ~ /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]:[A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-]/) $0 = telegram($0)
  if (index($0, "eyJ")) gsub(/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]*)+/, R) # JSON web tokens
  if (index($0, "gh") || index($0, "github_pat_")) gsub(/(gh[pousr]_|github_pat_)[A-Za-z0-9_]+/, R)
  if (index($0, "xox")) gsub(/xox[a-z]-[A-Za-z0-9-]+/, R)
  print
}
'
redact() { awk "$AWK_LOAD$AWK_REDACT"; }

# Last check, on the finished files. It shares no code with the filter above: instead of parsing .env it cuts
# each line at every quote, backslash, dollar sign, brace, # and space, and looks for the pieces with grep.
# Prints the names of variables whose value is still there. Status 0 only if there are none.
# shellcheck disable=SC2206
leakcheck() {
  { set +x; } 2>/dev/null
  local line name value piece l word public=$'\n' loud st i
  local -a pieces=() names=() parts
  local IFS=$' \t"\x27`${}#'
  set -f # this function only runs in a subshell
  local assign='^[[:blank:]]*(export[[:blank:]]+)?([A-Za-z_][A-Za-z0-9_.-]*)[[:blank:]]*[=:](.*)$'
  local image='^[a-z0-9][a-z0-9._:/-]*(@sha256:[0-9a-f]+)?$' plain='^([A-Za-z]?[a-z]+|[A-Z]+)$'
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ $line =~ $assign && " $PUBLIC " == *" ${BASH_REMATCH[2]} "* ]]; then public+=${BASH_REMATCH[3],,}$'\n'; fi
  done <.env || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}; name="a multi-line value" value=$line loud=1
    [[ ! $line =~ ^[[:blank:]]*# ]] || continue
    if [[ $line =~ $assign ]]; then
      name=${BASH_REMATCH[2]} value=${BASH_REMATCH[3]} loud=0
      [[ " $PUBLIC " != *" $name "* ]] || continue
      [[ ! ${name^^} =~ $SENSITIVE ]] || loud=1
    fi
    word=${value//[\"\'[:blank:]]/}; l=${word,,}
    if [[ $l =~ $image ]] && [[ $l == *@sha256:* || ( $loud = 0 && $name =~ _(IMAGE|VERSION|TAG)$ ) ]]; then continue; fi
    # After a backslash the next letter may be part of the escape (\n), so try the piece without it too.
    value=${value//\\/ \\}
    parts=($value) # split at IFS
    for piece in ${parts[@]+"${parts[@]}"}; do
      if [[ $piece == \\* ]]; then piece=${piece:2}; fi
      l=${piece,,}
      if [ ${#piece} -lt 8 ] || [[ " $COMMON " == *" $l "* ]]; then continue; fi
      if [[ $piece =~ ^[0-9]+$ ]] || { [ ${#piece} -le 12 ] && [[ $piece =~ $plain ]]; }; then
        [ $loud = 1 ] && [ "$piece" = "$word" ] || continue # a word of a sentence or phrase, not the whole value
      fi
      if [[ $public == *"$l"* ]] && { [ $loud = 0 ] || [ "$piece" != "$word" ]; }; then continue; fi
      if [[ $l =~ $image && $l == *@sha256:* ]]; then continue; fi
      pieces+=("$l"); names+=("$name")
    done
  done <.env || return 1
  [ ${#pieces[@]} -gt 0 ] || return 0
  st=0; grep -qiaF -f <(printf '%s\n' "${pieces[@]}") -- "$@" || st=$?
  [ $st -ne 1 ] || return 0
  for i in "${!pieces[@]}"; do
    if grep -qiaF -f <(printf '%s\n' "${pieces[i]}") -- "$@"; then echo "${names[i]}"; fi
  done | sort -u
  return 1
}

# ---- collection: every step is best effort, because this runs when something is already wrong --
limit() { local s=$1; shift; if command -v timeout >/dev/null; then timeout "$s" "$@"; else "$@"; fi; }

stamp=$(date -u +%Y%m%dT%H%M%SZ)
work=$(mktemp -d "$out/.evidence.XXXXXX")
trap 'rm -rf "$work"' EXIT
data=$work/data; mkdir "$data"

save() { # save <file> <command...>
  local file=$1; shift
  { echo "\$ $*"; limit 30 "$@" 2>&1 </dev/null || echo "(command failed or is not available)"; } | redact >>"$data/$file"
}

# A NUL-separated command line on one line. Arguments that are not plain are quoted, and so is the one behind a
# flag that takes a secret, so that the filter can tell where each of them ends.
flags() {
  local a pre last='' secret="^--?(.*[_-])?($SECRET_FLAGS)\$"
  while IFS= read -r -d '' a || [ -n "$a" ]; do
    pre=''
    if [[ $a =~ ^(--?[A-Za-z0-9_-]+=)(.*)$ ]]; then pre=${BASH_REMATCH[1]} a=${a#"$pre"}; fi
    if [[ $a =~ [^][A-Za-z0-9._:/@,=+%{}*-] || $last =~ $secret || ${pre%=} =~ $secret ]]; then
      a=${a//\\/\\\\}; a=${a//\"/\\\"}; a=\"${a//$'\n'/\\n}\"
    fi
    printf '%s%s ' "$pre" "$a"; last=$a
  done
  echo
}

declare -A id
found=0
for s in validator da-validator da-ingress; do
  ids=$(limit 30 docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.service=$s" --filter label=com.docker.compose.oneoff=False) ||
    die "cannot talk to Docker as $(id -un)"
  n=$(grep -c . <<<"$ids" || true)
  [ "$n" -le 1 ] || die "found $n '$s' containers in this project, expected one"
  id[$s]=$ids; found=$((found + n))
done
[ "$found" -gt 0 ] || die "this bundle's project has no containers: wrong directory?"

rpc=
if [ -n "${id[validator]}" ]; then
  rpc=$(limit 30 docker port "${id[validator]}" 9944/tcp 2>/dev/null | grep -m 1 '^127\.0\.0\.1:' || true)
fi
call() { # prints compact JSON, or null
  local r=
  [ -z "$rpc" ] || r=$(curl -s --max-time 10 -H 'content-type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":${2:-[]}}" "http://$rpc" 2>/dev/null | jq -c .result 2>/dev/null) || r=
  printf '%s\n' "${r:-null}"
}
heights() { # one JSON object: time, best and finalized header, sync state, health
  local fin; fin=$(call chain_getFinalizedHead)
  local finhdr=null; [ "$fin" = null ] || finhdr=$(call chain_getHeader "[$fin]")
  jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson best "$(call chain_getHeader)" --argjson finhash "$fin" \
    --argjson fin "$finhdr" --argjson sync "$(call system_syncState)" --argjson health "$(call system_health)" \
    'def hex: if . == null then null else (ltrimstr("0x") | ascii_downcase | explode
       | reduce .[] as $c (0; . * 16 + (if $c > 96 then $c - 87 else $c - 48 end))) end;
     {time: $t, best: ($best.number? | hex), finalized: ($fin.number? | hex), finalized_hash: $finhash,
      peers: $health.peers?, health: $health, sync_state: $sync, best_header: $best, finalized_header: $fin}'
}

echo "Collecting from $PWD (read-only)..."
first=$(heights); version=$(call system_version)

# Only the listed fields leave docker inspect. Environment variables are never requested.
INSPECT='{"name":{{json .Name}},"id":{{json .Id}},"image":{{json .Config.Image}},"image_id":{{json .Image}},"created":{{json .Created}},"status":{{json .State.Status}},"started_at":{{json .State.StartedAt}},"finished_at":{{json .State.FinishedAt}},"exit_code":{{json .State.ExitCode}},"restart_count":{{json .RestartCount}},"oom_killed":{{json .State.OOMKilled}},"memory_limit_bytes":{{json .HostConfig.Memory}},"restart_policy":{{json .HostConfig.RestartPolicy.Name}},"log_driver":{{json .HostConfig.LogConfig.Type}}}'
running=()
for s in validator da-validator da-ingress; do
  [ -n "${id[$s]}" ] || { echo "no container" >"$data/$s.log"; continue; }
  { limit 30 docker inspect --format "$INSPECT" "${id[$s]}" 2>/dev/null || true; } | redact >"$data/$s.inspect.json"
  if [ "$(jq -r .status "$data/$s.inspect.json" 2>/dev/null)" = running ]; then running+=("${id[$s]}"); fi
  # Redact before cutting, so that a cut can never leave part of a secret behind.
  { limit 600 docker logs --timestamps --since "$since" "${id[$s]}" 2>&1 </dev/null || echo "(docker logs failed or was cut off)"; } |
    redact | tail -c "$LOG_CAP" >"$data/$s.log"
done
[ ${#running[@]} -eq 0 ] || save docker-stats.txt docker stats --no-stream "${running[@]}"
if [ -n "${id[validator]}" ]; then
  pid=$(limit 30 docker inspect --format '{{.State.Pid}}' "${id[validator]}" 2>/dev/null || echo 0)
  cmdline=${SEAT_TOOLS_PROC:-/proc}/$pid/cmdline # the variable is for the tests
  if [ "$pid" != 0 ] && [ -r "$cmdline" ]; then
    { flags <"$cmdline" 2>/dev/null || true; } | redact >"$data/node-flags.txt"
  fi
fi
for c in "date -u" uptime "uname -sr" "free -m" "df -h"; do
  read -ra words <<<"$c"; save host.txt "${words[@]}"
done
if command -v chronyc >/dev/null; then save clock.txt chronyc tracking
elif command -v timedatectl >/dev/null; then save clock.txt timedatectl; fi
klog=$(limit 30 journalctl -k -q --no-pager --no-hostname -o short-iso 2>/dev/null || true)
[ -n "$klog" ] || klog=$(limit 30 dmesg -T 2>/dev/null || true)
if [ -n "$klog" ]; then
  oomlines=$(grep -iE 'out of memory|oom-kill|oom_reaper' <<<"$klog" | tail -n 50 || true)
  oom=$(grep -ciE 'out of memory' <<<"$oomlines" || true)
  printf '%s\n' "${oomlines:-none}" | redact >"$data/kernel-oom.txt"
else
  oom="unknown (kernel log not readable by $(id -un))"
  echo "$oom" >"$data/kernel-oom.txt"
fi
last=$(heights)
jq -n --argjson version "$version" --argjson first "$first" --argjson last "$last" \
  '{system_version: $version, first: $first, last: $last}' | redact >"$data/rpc.json"

# ---- summary: 20 lines at most ----------------------------------------------------------------
h() { jq -r "$1 // \"no answer\"" "$data/rpc.json"; }
f() { jq -r "$2" "$data/$1.inspect.json" 2>/dev/null || echo "?"; }
covers() { awk '/^20[0-9][0-9]-/{if (a == "") a=$1; b=$1} END{print (a != "" ? a " to " b : "empty")}' "$data/$1.log"; }
{
  echo "FLOP seat evidence, collected $stamp (UTC)"
  echo "kit: $(jq -r '"\(.version) (\(.network.chainId))"' manifest.json 2>/dev/null || echo unknown)"
  echo "node version: $(h .system_version)"
  echo "best block: $(h .first.best) at $(h .first.time), $(h .last.best) at $(h .last.time)"
  echo "finalized: $(h .first.finalized), then $(h .last.finalized) ($(h .last.finalized_hash))"
  echo "peers: $(h .last.peers); syncing: $(jq -r '.last.health.isSyncing | if . == null then "no answer" else . end' "$data/rpc.json"); highest seen: $(h .last.sync_state.highestBlock)"
  for s in validator da-validator da-ingress; do
    [ -n "${id[$s]}" ] || { echo "$s: no container"; continue; }
    echo "$s: $(f "$s" '"\(.status), started \(.started_at), restarts \(.restart_count), oom_killed \(.oom_killed), memory limit \(if .memory_limit_bytes == 0 then "none" else .memory_limit_bytes end)"')"
    echo "  image $(f "$s" .image)"
  done
  if [ ${#running[@]} -gt 0 ]; then
    echo "memory: $(limit 30 docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "${running[@]}" 2>/dev/null | sed "s/^$project-//" | paste -sd ';' - || true)"
  fi
  echo "host memory (MiB): $(free -m 2>/dev/null | awk '/^Mem:/{print "total " $2 ", available " $7}' || true)"
  echo "kernel out-of-memory kills in the readable log: $oom"
  echo "clock: $(grep -E '^System time|synchronized' "$data/clock.txt" 2>/dev/null | head -n 1 | tr -s ' ' || true)"
  echo "node log covers: $(covers validator)"
} | redact >"$data/summary.txt"

mapfile -t files < <(find "$data" -type f)
left=$(leakcheck "${files[@]}") ||
  die "the value of a variable in .env survived redaction, so nothing was saved: ${left:-the check could not run}"

block=$(jq -r '.first.best // "noblock"' "$data/rpc.json")
name=flop-evidence-$stamp-$block
mv "$data" "$work/$name"
tar -C "$work" -czf "$work/$name.tar.gz" "$name"
chmod 600 "$work/$name.tar.gz" "$work/$name/summary.txt"
cp "$work/$name/summary.txt" "$out/$name.summary.txt"
mv "$work/$name.tar.gz" "$out/$name.tar.gz"

cat "$out/$name.summary.txt"
echo
echo "Saved: $out/$name.tar.gz"
echo "Summary: $out/$name.summary.txt"
echo "Keep the archive private. For a public issue use only the summary, and read through it yourself first."
echo "Redaction works by pattern and cannot recognise every secret."
