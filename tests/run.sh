#!/usr/bin/env bash
# Runs evidence.sh against a fake docker, node RPC and host.
# It deletes nothing: every case gets its own new directory under $TMPDIR, which is left there.
# It stops at once if 'docker' or 'curl' would not resolve to the fakes in tests/fake.
# Usage: bash tests/run.sh   (bash 4 or later, jq)
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "bash 4 or later is required" >&2; exit 2; }
set -uo pipefail
tests=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$tests")
tmp=$(mktemp -d "${TMPDIR:-/tmp}/seat-tools.XXXXXX") && tmp=$(cd -P "$tmp" && pwd) || exit 2
echo "working in $tmp"
pass=0 fail=0 cases=0

mkdir "$tmp/bin"
cp "$tests/fake/docker" "$tests/fake/curl" "$tmp/bin/"
printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted"\necho "/dev/x 900000000 1 $(cat "$FAKE/disk") 1%% /"\n' >"$tmp/bin/df"
printf '#!/bin/sh\necho "              total used free shared buff/cache available"\necho "Mem: 32000 1 1 1 1 20000"\n' >"$tmp/bin/free"
printf '#!/bin/sh\necho "2026-12-22T01:00:00+00:00 kernel: Out of memory: Killed process 77 (zkv-relay)"\n' >"$tmp/bin/journalctl"
chmod +x "$tmp"/bin/*
testpath=$tmp/bin:$PATH
for tool in docker curl; do
  [ "$(PATH=$testpath command -v "$tool")" = "$tmp/bin/$tool" ] || { echo "$tool is not the fake one; stopping" >&2; exit 2; }
done

NODE_IMAGE=ghcr.io/flop-labs/flop-core/node-testnet:v1@sha256:$(printf '1%.0s' {1..64})
DA_IMAGE=ghcr.io/flop-labs/flop-core/da-validator:v1@sha256:$(printf '3%.0s' {1..64})
# Made-up values that only look like secrets.
FAKE_SEED=0x$(printf 'c0ffee12%.0s' {1..8})
FAKE_SEED2=0x$(printf 'deadbe34%.0s' {1..8})
HASH=0x$(printf 'b10cb10c%.0s' {1..8})
WORDS="abandon ability able about above absent absorb abstract absurd abuse access accident"

setup() { # a healthy seat in a new directory
  cases=$((cases + 1)); case_dir=$tmp/case$cases
  export FAKE=$case_dir/fake BUNDLE=$case_dir/seat
  home=$case_dir/home
  mkdir -p "$FAKE/opt" "$FAKE/c" "$FAKE/proc/4242" "$BUNDLE" "$home"
  : >"$FAKE/calls"; echo 1000 >"$FAKE/block"; echo 500000000 >"$FAKE/disk"
  local s n=1
  for s in validator da-validator da-ingress; do
    mkdir "$FAKE/c/$s"; printf '%064d\n' $n >"$FAKE/c/$s/id"; n=$((n + 1)); echo running >"$FAKE/c/$s/status"
  done
  echo "$NODE_IMAGE" >"$FAKE/c/validator/image"; echo "$DA_IMAGE" >"$FAKE/c/da-validator/image"; echo "nginx@sha256:$(printf '5%.0s' {1..64})" >"$FAKE/c/da-ingress/image"
  node_flags --validator --db-cache 4096
  echo "2026-12-23T10:00:00Z Imported #1000 ($HASH)" >"$FAKE/log.validator"
  : >"$FAKE/log.da-validator"; : >"$FAKE/log.da-ingress"
  echo '{"version":"test","network":{"chainId":"flop_testnet"}}' >"$BUNDLE/manifest.json"
  echo "services: {}" >"$BUNDLE/docker-compose.validator-join.yml"
  printf '%s\n' 'COMPOSE_PROJECT_NAME="proj"' "FLOP_NODE_IMAGE=\"$NODE_IMAGE\"" "FLOP_DA_VALIDATOR_IMAGE=\"$DA_IMAGE\"" \
    'NODE_ROLE="rpc"' 'HOST_IP="203.0.113.7"' 'DB_CACHE="4096"' "DA_VALIDATOR_SEED=\"$FAKE_SEED\"" 'EXTRA_THING=hunter2hunter2' >"$BUNDLE/.env"
}
node_flags() { printf '%s\0' zkv-relay "$@" >"$FAKE/proc/4242/cmdline"; }
# HOME and PATH are set for the script under test only.
run() {
  output=$(HOME="$home" PATH="$testpath" SEAT_TOOLS_PROC="$FAKE/proc" "$BASH" "${script:-$root/evidence.sh}" --dir "$BUNDLE" "$@" 2>&1 </dev/null)
  code=$?
}
collect() { # runs the script and reads everything it saved
  run --out "$case_dir/out"; exits 0
  everything='' summary=''; [ "$code" = 0 ] || return
  archive=$(ls "$case_dir"/out/*.tar.gz); mkdir "$case_dir/x"; tar -xzf "$archive" -C "$case_dir/x"
  everything=$(cat "$case_dir"/x/*/* "$case_dir"/out/*.txt); summary=$(cat "$case_dir"/out/*.summary.txt)
}
# Everything that is not a known read counts as a change.
changes() { grep -vE '^docker (inspect|ps|port|logs|stats)( |$)' "$FAKE/calls"; }

check() { # <description> <condition...>
  local text=$1; shift
  if "$@"; then pass=$((pass + 1)); echo "  ok   $text"
  else fail=$((fail + 1)); echo "  FAIL $text"; sed 's/^/       | /' <<<"$output"; fi
}
is() { [ "$1" = "$2" ]; }
says() { grep -qF -- "$1" <<<"$output"; }
exits() { check "exit code $1" is "$code" "$1"; }
gone() { ! grep -qiF -- "$1" <<<"$everything"; }
kept() { grep -qF -- "$1" <<<"$everything"; }
in_summary() { grep -qF -- "$1" <<<"$summary"; }
log() { printf '2026-12-23T10:00:01Z %s\n' "$1" >>"$FAKE/log.validator"; }

echo "a healthy seat"
setup
log "peer 12D3KooWEyoppNCUx8Yx66oV9fJnriXwCcXwDDUA2kj6vnc6iDEp"
log "env value with prefix $FAKE_SEED and without ${FAKE_SEED:2} upper $(tr a-f A-F <<<"${FAKE_SEED:2}")"
log "unknown variable hunter2hunter2"
log "{\"secretSeed\":\"$FAKE_SEED2\",\"blockHash\":\"$HASH\"}"
log "zkv-relay --node-key ${FAKE_SEED2:2} --node-key-file /data/node_key.dat"
log "GET https://user:passw0rd@example.org/x?token=tok3nvalue Authorization: Bearer b3arervalue"
log "a public sentence about how the node keeps its peers connected"
log "This node will exit after this block because there are many more peers waiting for their turn"
collect; check "0 state-changing docker commands" is "$(changes)" ""
check "never asks docker for the environment" test -z "$(grep -E 'Config\.Env|inspect [0-9a-f]+$' "$FAKE/calls")"
for v in "${FAKE_SEED:2}" "${FAKE_SEED2:2}" hunter2hunter2 passw0rd tok3nvalue b3arervalue; do check "removed: ${v:0:12}..." gone "$v"; done
for v in "($HASH)" "\"blockHash\":\"$HASH\"" 12D3KooWEyoppNCUx8Yx66oV9fJnriXwCcXwDDUA2kj6vnc6iDEp "--node-key-file /data/node_key.dat" "a public sentence about how the node keeps its peers" \
  "many more peers waiting" "$NODE_IMAGE" "zkv-relay --validator --db-cache 4096"; do check "kept: ${v:0:30}" kept "$v"; done
check "file mode 600" is "$(ls -l "$archive" | cut -c1-10)" "-rw-------"
check "summary is at most 20 lines" test "$(wc -l <<<"$summary")" -le 20
check "OOM kill counted" kept "readable log: 1"; check "no work files left" test -z "$(ls -A "$case_dir/out" | grep '^\.')"
echo "  --- summary.txt"; sed 's/^/  | /' <<<"$summary"
echo on >"$FAKE/opt/rpc_down"; run --out "$case_dir/out2"; exits 0; check "works while the RPC is dead" test -n "$(ls "$case_dir"/out2/*-noblock.tar.gz)"
run --out "$BUNDLE/ev"; exits 1; check "refuses to write into the bundle" says "outside the bundle"

echo "a mnemonic in every spelling"
setup; n=0
Title=$(sed 's/\([a-z]\)\([a-z]*\)/\1\2/g; s/^a/A/; s/ a/ A/g' <<<"$WORDS")
while IFS= read -r line; do n=$((n + 1)); log "#$n: ${line//@/$n}"; done <<EOF
phrase: "$WORDS" end
$WORDS
--suri "$WORDS///pw-tail" --kept-flag@
--suri "$WORDS//path-tail"
--suri '$WORDS//path-tail' --kept-flag@
--suri $WORDS//path-tail///pw-tail
--suri=$WORDS//path-tail
--seed "$WORDS\n" --kept-flag@
["--suri","$WORDS//path-tail"]
cmd: $WORDS//path-tail///pw-tail
cmd: "$WORDS///pw-tail"
cmd: $WORDS\n
cmd: ${WORDS// /$'\t'}
cmd: ${WORDS// /   }
cmd: ${WORDS// /, }
cmd: ["${WORDS// /\",\"}"]
cmd: ${WORDS// /\\n}
cmd: ${WORDS// /-}
cmd: 1. ${WORDS// / 2. }
cmd: $Title
cmd: ${WORDS^^}
{"mnemonic":"$WORDS//path-tail","kept":"json@"}
{\"seed\":\"$WORDS///pw-tail\",\"kept\":\"json@\"}
secret phrase \`$WORDS\` is account
Secret phrase:       $WORDS
mnemonic abandon ability able
seed: abandon ability able
Secret Key URI \`//short///pw-tail\` is account
suri=//short///pw-tail
seed: Some("abandon ability") kept-debug@
password "none" --password "pw-tail two words" --kept-flag@
passphrase: pw-tail two words
EOF
collect
check "all $n log lines are still there" is "$(grep -c '^2026-12-23T10:00:01Z #' "$case_dir"/x/*/validator.log)" $n
for v in " able" "ability" abandon abstract accident access pw-tail path-tail //short "two words"; do check "removed: $v" gone "$v"; done
for v in --kept-flag3 --kept-flag5 --kept-flag8 '"kept":"json22"' '\"kept\":\"json23\"' kept-debug30 --kept-flag31; do check "kept: $v" kept "$v"; done

echo ".env in every spelling"
setup
cat >>"$BUNDLE/.env" <<'EOF'
export EXPORTED_THING="exp0rted-value"
SINGLE_QUOTED='s1ngle-quoted value'
  SPACED = sp4ced-value # a comment
YAML_STYLE: y4ml-style-value
WITH_QUOTE="before\"aft3r-quote"
SINGLE_WITH_QUOTE='bef0re"after-s1ngle'
WITH_BACKSLASH="back\\sl4sh-value"
WITH_DOLLAR="d0llar$$sign-value"
WITH_VARIABLE="${HOST_IP}var14ble-rest"
WITH_NEWLINE="first-l1ne\nsecond-l1ne"
WITH_HASH=h4sh#inside-value
MULTI_LINE="-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASC
c2Vjb25kbGluZW9mdGhla2V5
-----END PRIVATE KEY-----"
DATABASE_URL=postgres://me:db-p4ssword@db/x
WALLET_PASSWORD=correcthorse
API_TOKENS=first-t0ken,second-t0ken
#OLD_API_TOKEN=0ld-token-value
SHORT=abc12
EOF
printf 'CRLF_THING="cr1f-value"\r\nLAST_WITHOUT_NEWLINE=l4st-value' >>"$BUNDLE/.env"
secrets=(exp0rted-value "s1ngle-quoted value" sp4ced-value y4ml-style-value 'before"aft3r-quote' 'before\"aft3r-quote' 'bef0re"after-s1ngle' 'bef0re\"after-s1ngle'
  'back\sl4sh-value' 'back\\sl4sh-value' 'd0llar$sign-value' 'd0llar$$sign-value' '203.0.113.7var14ble-rest' 'first-l1ne' 'second-l1ne' 'h4sh#inside-value'
  MIIEvQIBADANBgkqhkiG9w0BAQEFAASC c2Vjb25kbGluZW9mdGhla2V5 db-p4ssword correcthorse first-t0ken second-t0ken 0ld-token-value cr1f-value l4st-value)
for v in "${secrets[@]}"; do log "x $v y"; log "z=$(tr a-z A-Z <<<"$v")"; done
collect
for v in "${secrets[@]}" aft3r-quote after-s1ngle sl4sh-value sign-value var14ble-rest inside-value; do check "removed: $v" gone "$v"; done
check "public values stay" kept "$NODE_IMAGE"

echo "the last check works without the filter"
script=$case_dir/no-filter.sh; sed 's/^redact() .*/redact() { cat; }/' "$root/evidence.sh" >"$script"
check "the filter is switched off in the copy" grep -qx 'redact() { cat; }' "$script"
run --out "$case_dir/nofilter"; exits 1
check "nothing is saved" test -z "$(ls -A "$case_dir/nofilter")"
for v in "${secrets[@]}"; do check "the value is not printed: $v" test -z "$(grep -F -- "$v" <<<"$output")"; done
# Every variable is found, and nothing else. OLD_API_TOKEN is a comment and SHORT is under 8 characters.
is_named() { grep -qx -- "$1" <<<"${output#*nothing was saved: }"; }
for v in EXPORTED_THING SINGLE_QUOTED SPACED YAML_STYLE WITH_QUOTE SINGLE_WITH_QUOTE WITH_BACKSLASH WITH_DOLLAR WITH_VARIABLE WITH_NEWLINE WITH_HASH \
  "a multi-line value" WALLET_PASSWORD CRLF_THING LAST_WITHOUT_NEWLINE; do check "found by the last check: $v" is_named "$v"; done
check "not named: a public variable" test -z "$(grep -x FLOP_NODE_IMAGE <<<"$output")"
: >"$FAKE/log.validator"; log "nothing secret here"; run --out "$case_dir/nofilter"; exits 0
script=

echo "tokens"
setup
TG=123456789:$(printf 'AbCd_-7%.0s' {1..5})
log "GET https://api.telegram.org/bot$TG/sendMessage failed"
log "bot token is $TG."
log "posting to https://hooks.slack.com/services/T000/B000/sl4ckpart kept-slack"
log 'json {"u":"https:\/\/hooks.slack.com\/services\/T000\/B000\/sl4ckpart","kept":"after-hook"}'
log "posting to https://discord.com/api/webhooks/1234/d1scordpart?wait=true"
log "posting to https://example.webhook.office.com/webhookb2/0fficepart"
log "curl -H 'Authorization: Basic dXNlcjpwYXNz' https://kept.example/x"
log '{"authorization":"Basic dXNlcjpwYXNz","kept":"after-auth"}'
log 'headers: ("authorization", "Basic dXNlcjpwYXNz")'
log "{\\\"api_key\\\":\\\"ap1keypart\\\"} --api-key=ap1keypart,more x-api-key: ap1keypart"
log "slack xoxb-1234-sl4ckpart ghp_g1thubpart"
collect
for v in "$TG" AbCd_-7 sl4ckpart d1scordpart 0fficepart dXNlcjpwYXNz ap1keypart g1thubpart; do check "removed: $v" gone "$v"; done
for v in api.telegram.org kept-slack hooks.slack.com '"kept":"after-hook"' https://kept.example/x '"kept":"after-auth"'; do check "kept: $v" kept "$v"; done

echo "URLs, queries, flags, cookies and web tokens"
setup; n=0
while IFS= read -r line; do n=$((n + 1)); log "#$n: ${line//%%/s3cr3t-$n-}"; done <<'EOF' # %% becomes a value that must go
wss://%%@host.example/x keeps-host1
https://me:%%@host.example/x
https://me:part@%%@host.example/x
{"u":"https:\/\/%%@host.example\/x","kept":"json4"}
GET /?key=%%&x=keep5
GET /?apikey=%%&x=keep6
GET /?a=1&api_key=%%&x=keep7
GET /?token=%%&x=keep8
GET /?access_token=%%&x=keep9
GET /?secret=%%&x=keep10
GET /?password=(%%),%%&x=keep11
GET /?auth=%%&x=keep12
{"u":"wss://host.example/?a=1\u0026key=%%\u0026x=keep13"}
--rpc-auth me:%% --keep14
--rpc-auth=me:%% --keep15
--key //Alice%% --keep16
--key=%% --keep17
--password %% --keep18
--password=%% --keep19
--password-filename /x/%% --keep20
--keystore-password-filename=/x/%% --keep21
["--rpc-auth","me:%%","--keep22"]
--key "two words %%" --keep23
Cookie: a=1; session=%%; b=%%
Set-Cookie: session="%%"; Path=/%%
curl -H 'Cookie: a="%%"; b=%%' https://keep26.example/
{"cookie":"a=\"%%\"; b=%%","kept":"json27"}
headers: ("set-cookie", "a=%%")
jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.%% keep29
jwt eyJhbGciOiJub25lIn0.%%.
password=a,b-%% keep31
password=a)b}c]d&e-%% keep32
token: a,b-%% keep33
Authorization: Digest username="me", response="%%"
EOF
collect
check "all $n log lines are still there" is "$(grep -c '^2026-12-23T10:00:01Z #' "$case_dir"/x/*/validator.log)" $n
for i in $(seq 1 $n); do check "removed: value $i" gone "s3cr3t-$i-"; done
for v in "@host.example/x keeps-host1" '"kept":"json4"' '"kept":"json27"' https://keep26.example/ "GET /?key=" "GET /?a=1&api_key="; do check "kept: $v" kept "$v"; done
for i in 5 6 7 8 9 10 11 12 13; do check "kept: the query behind value $i" kept "&x=keep$i"; done
for i in 14 15 16 17 18 19 20 21 23; do check "kept: the flag behind value $i" kept " --keep$i"; done
for i in 22 29 31 32 33; do check "kept: the text behind value $i" kept "keep$i"; done
setup; node_flags --validator --rpc-auth me:s3cr3t --key "//Alice s3cr3t" --password-filename=/x/s3cr3t --keystore-password-filename /x/s3cr3t --node-key-file /data/node_key.dat
collect
check "node flags" is "$(cat "$case_dir"/x/*/node-flags.txt)" 'zkv-relay --validator --rpc-auth "<redacted>" --key "<redacted>" --password-filename="<redacted>" --keystore-password-filename "<redacted>" --node-key-file /data/node_key.dat '

echo "a mnemonic with unusual separators"
setup; n=0; esc=$'\033'
separators=(: / . , ': ' ' / ' '. ' '":"' $'\302\240' '\u0020' '\\u0020' '\u00a0' "$esc[0m" "$esc[0m $esc[1;32m" "$esc[K $esc[38:5:12m" "$esc[1C" "$esc[?25l" "$esc]0;title"$'\007' "$esc(B" "${esc}7" '\u001b[32m' '\x1b[1C')
for sep in "${separators[@]}"; do
  for words in "$WORDS" "$WORDS $WORDS"; do n=$((n + 1)); log "#$n: cmd ${words// /$sep} end"; log "#$n: path/x: ${words// /$sep}//path-tail"; done
done
log "a coloured ${esc}[32mvalue ${esc}[1mhunter2${esc}[0mhunter2 and hunt${esc}[Ker2hunter2${esc}[0m keep-colour"
collect
check "all $((2 * n)) log lines are still there" is "$(grep -c '^2026-12-23T10:00:01Z #' "$case_dir"/x/*/validator.log)" $((2 * n))
everything=$(cat "$case_dir"/x/*/validator.log) # "able" is also in "not available"
for v in $WORDS path-tail hunter2 hunt; do check "removed: $v" gone "$v"; done
check "kept: the text around a coloured value" kept "a coloured value <redacted> and <redacted> keep-colour"

echo "ordinary log lines stay as they are"
setup
while IFS= read -r line; do log "$line"; done <<EOF
2026-12-23 10:00:00 Imported #1869147 ($HASH) in session 2077
Local node identity is: 12D3KooWEyoppNCUx8Yx66oV9fJnriXwCcXwDDUA2kj6vnc6iDEp
discovered /ip4/203.0.113.9/tcp/30333/p2p/12D3KooWEyoppNCUx8Yx66oV9fJnriXwCcXwDDUA2kj6vnc6iDEp
peer 203.0.113.9:30333 connected, 22 peers, best: #1869147, finalized #1869140
image ghcr.io/flop-labs/flop-core/node-testnet@sha256:$(printf '7%.0s' {1..64})
rpc ws://127.0.0.1:9944 and wss://testnet.flop.network and http://203.0.113.7:8080/health?full=1&since=2077
WARN aleph: session keys not found for session 2077, block $HASH
Running session 2077 with authority 5GrwvaEF5zXb26Fz9rcQpDWS57CtERHpNehXCPcNoHGKutQY at $HASH
thread 'tokio-runtime-worker' panicked at client/consensus/aleph/src/party/manager/task/common/lib.rs:123:45
da_validator::blob::store: fetch failed: timeout: retry: backoff 3 error=RPC error: {"code":-32008,"message":"Response is too big"}
the key-value store re-authenticated: pre-key exchange with monkey=1 done
session: 2077 keys: 4 author_rotateKeys ok
EOF
collect
while IFS= read -r line; do check "unchanged: ${line:21:50}" kept "$line"; done <"$FAKE/log.validator"

echo "ordinary words in .env do not empty the output"
setup
printf '%s\n' 'X=validator' 'EXTRA_MODE=validator' 'API_KEY=da-validator' 'SOME_WORD="finalized"' 'NODE_KIND=testnet' 'LOG_LEVEL_X=info,aleph=debug' 'BYTES=1073741824' \
  "OTHER_IMAGE=$NODE_IMAGE" "SECRET_STORE_IMAGE=$DA_IMAGE" 'PROXY_IMAGE=nginx:1.27-alpine' 'SAME_IP=203.0.113.7' 'NOTE="a validator seat, started in december"' >>"$BUNDLE/.env"
echo nginx:1.27-alpine >"$FAKE/c/da-ingress/image"
log "listening on 203.0.113.7, cache 1073741824 bytes"
collect
for v in "validator: running, started" "da-validator: running, started" "da-ingress: running, started" "image $NODE_IMAGE" "image $DA_IMAGE" "image nginx:1.27-alpine" "finalized: 10" "(flop_testnet)"; do
  check "in the summary: ${v:0:40}" in_summary "$v"; done
check "nothing redacted in the summary" test -z "$(grep redacted <<<"$summary")"
check "kept: address and number" kept "listening on 203.0.113.7, cache 1073741824 bytes"

echo "secrets among the node's flags"
setup
node_flags --validator --suri "$WORDS//path-tail" --db-cache 4096 --node-key "${FAKE_SEED2:2}" --password=pw-tail --name 'my "own" node' --seed //short --port 30333
collect
flagline=$(cat "$case_dir"/x/*/node-flags.txt)
check "node flags" is "$flagline" 'zkv-relay --validator --suri "<redacted>" --db-cache 4096 --node-key "<redacted>" --password="<redacted>" --name "my \"own\" node" --seed "<redacted>" --port 30333 '

echo "a stopped container"
setup; echo exited >"$FAKE/c/validator/status"; echo 0 >"$FAKE/c/validator/pid"; echo on >"$FAKE/opt/rpc_down"
log "last words before the stop"
collect
check "its state is in the summary" in_summary "validator: exited, started"
check "its log is saved" kept "last words before the stop"
check "no flags are invented" test ! -e "$(echo "$case_dir"/x/*)/node-flags.txt"
check "docker stats only asks for running ones" test -z "$(grep '^docker stats' "$FAKE/calls" | grep "$(cat "$FAKE/c/validator/id")")"

echo; echo "$pass passed, $fail failed"
[ $fail = 0 ]
