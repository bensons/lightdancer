#!/bin/sh
# Performs a Claude Code session as light: follows its transcript and sends Lightdancer one small event
# per step. Timing and structure only (kinds, counts, sizes, durations): no text leaves this script.
#
#   ./mind-tap.sh [FILE] [-- APP FLAGS]          follow a live session (default: the most recently modified one)
#   ./mind-tap.sh --replay FILE [-- APP FLAGS]   perform a finished session at its own pace
#   ./mind-tap.sh --check [FILE]                 compare the filter's events with raw counts (no FILE: a built-in sample)
#
# APP FLAGS go to Lightdancer, for example:  ./mind-tap.sh -- --windowed --dance film
# MIND_GAP=20   in a replay, a wait longer than this many seconds is shortened to it
set -eu

die() { echo "mind-tap: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 ||
    die "jq not found. macOS 15 and later ship it; on macOS 14 install it, for example: brew install jq"

HERE=$(cd "$(dirname "$0")" && pwd)
APP="$HERE/build/Lightdancer.app/Contents/MacOS/Lightdancer"
GAP=${MIND_GAP:-20}
case $GAP in ''|*[!0-9.]*) die "MIND_GAP must be a number of seconds, not '$GAP'" ;; esac

# The filter is the only place that knows the transcript format. That format is internal to Claude Code and
# changes between versions; these rules were read off transcripts written in December 2026.
# shellcheck disable=SC2016
FILTER='
def kind:
  if . == "Edit" or . == "Write" or . == "NotebookEdit" then "write"
  elif . == "Bash" then "run"
  elif . == "Grep" or . == "Glob" or . == "WebSearch" or . == "WebFetch" or . == "ToolSearch" then "search"
  elif . == "Read" then "read"
  else "other" end;

# Only numbers go out as counts: if a field that should hold one ever holds text, it counts nothing.
def num: if type == "number" then . else 0 end;

# Seconds since 1970 with the fraction, or null if the record carries no usable timestamp.
def secs:
  ([(.timestamp | if type == "string" then . else "" end)
    | capture("^(?<d>[0-9-]+T[0-9:]+)(\\.(?<f>[0-9]+))?Z$")] | .[0]) as $m
  | if $m == null then null
    else try ((($m.d + "Z") | fromdate) + (("0." + ($m.f // "0")) | tonumber)) catch null end;

def blocks: .message.content | if type == "array" then . else [] end;
def kindof: (.type? // "") | if type == "string" then . else "" end;

# Text is looked at in one place only, to recognise the marker Claude Code writes when a turn is interrupted:
# as the record itself, as a text block, or as the result of the tool that was cut off.
def interrupted:
  [.message.content
   | if type == "string" then .
     elif type == "array" then (.[] | (.text?, (select(kindof == "tool_result") | .content)))
     else empty end
   | select(type == "string")]
  | any(startswith("[Request interrupted"));

# How much came back: characters of text. Images and other blocks count nothing.
def size:
  if type == "string" then length
  elif type == "array" then (map((.text? // "") | if type == "string" then length else 0 end) | add // 0)
  else 0 end;

# The state is the input of these two. A turn event is only sent when the turn really changes.
def open: if .open then . else .open = true | .out += [{ev: "turn", on: true}] end;
def close: if .open then .open = false | .out += [{ev: "turn", on: false}] else . end;

foreach (inputs | fromjson? | select(type == "object" and .isSidechain != true)) as $r
  ({open: false, think: null, rest: null, clock: 1, last: null, out: []};

   .out = [] | . as $before
   # The format changes between versions. A record this filter cannot read is skipped, not fatal:
   # one odd line must not end the performance.
   | try (
       # The replay clock: it follows the timestamps, never runs backwards, and shortens long waits.
       ($r | secs) as $ts
       | if $ts == null then .
         else (if .last == null then . else .clock += ([([$ts - .last, 0] | max), $gap] | min) end)
              | .last = ([(.last // $ts), $ts] | max)
         end

       | if $r.type == "user" then
           ($r | blocks | map(select(kindof == "tool_result"))) as $results
           | .out += ($results | map({ev: "obs", ok: (.is_error != true), size: (.content | size)}))
           | if ($r | interrupted) then close
             # A result never opens a turn, and neither does a record that is not a person asking.
             elif ($results | length) > 0 or $r.isMeta == true or $r.isCompactSummary == true then .
             # A person asking. Closing first ends whatever the last turn left hanging, such as a tool
             # call whose result never came.
             else close | open end

         elif $r.type == "api-request" then
           # A request to the model has just left. This lands within a tenth of a second, so the light knows
           # the work has begun long before anything comes back.
           if (($r.querySource // "repl_main_thread") | tostring | startswith("repl_main_thread")) then open else . end

         elif $r.type == "system" and $r.subtype == "turn_duration" then close

         elif $r.type == "assistant" then
           ($r.message.id // "") as $id
           | ($r.message.usage | if type == "object" then . else {} end) as $usage
           | ($usage.output_tokens | num) as $all
           | ($usage.output_tokens_details | if type == "object" then .thinking_tokens else null end | num) as $thought
           | ($r.message.stop_reason | if type == "string" then . else "tool_use" end) as $stop
           | [$r | blocks[] | kindof] as $kinds
           # One response is several records, one per block, each repeating the totals: count them once.
           | reduce ($r | blocks[]) as $b (.;
               ($b | kindof) as $k
               | if $k == "thinking" then
                   open
                   | .out += [{ev: "step", kind: "think", tokens: (if .think == $id then 0 else $thought end),
                               ms: ($r.thinkingDurationMs | num)}]
                   | .think = $id
                 elif $k == "text" or $k == "tool_use" then
                   open
                   | .out += [{ev: "step", kind: (if $k == "text" then "say" else ($b.name | kind) end)}
                              + (if .rest == $id then {} else {tokens: ([$all - $thought, 0] | max)} end)]
                   | .rest = $id
                 else . end)   # server-side tools (the advisor) resolve inside the response: no step, no result
           # The response is over and no tool is running. A record holding only thinking says so too, but it
           # is written before the words of the same response, so it does not close the turn.
           | if $stop != "tool_use" and $stop != "pause_turn" and (($kinds | length > 0 and all(. == "thinking")) | not)
             then close else . end

         else . end

       | if $replay then .clock as $c | .out |= map(. + {at: (($c * 1000 | round) / 1000)}) else . end
     ) catch $before;

   .out[])
'

# Runs the filter over stdin. $1: true to stamp each event with its place on the replay clock.
# --unbuffered matters: into a pipe jq otherwise holds events back and delivers them in clumps.
events() { jq --unbuffered -cRn --argjson replay "$1" --argjson gap "$GAP" "$FILTER"; }

# Follows file $1 and feeds its events to the command in the remaining arguments.
# When that command exits, tail is stopped by its own process id: left alone it would wait for the next
# line before noticing. `exec` keeps the id, so the number written to the file is tail's.
follow() {
    followed=$1; shift
    pidfile=$(mktemp "${TMPDIR:-/tmp}/mind-tap.XXXXXX")
    sh -c 'echo $$ > "$1"; exec tail -n 0 -F "$2" 2>/dev/null' sh "$pidfile" "$followed" |
        events false |
        { "$@" || true; kill "$(cat "$pidfile")" 2>/dev/null || true; rm -f "$pidfile"; }
}

# Hand-written lines in the transcript's shape, one per case the filter must get right. Not from a real session.
# The first 28 are a plain session. The rest are the awkward cases: a meta record and a late result while nobody
# is working, records of the wrong shape, a pause, a turn that ends without words, a result that never comes,
# one record holding two blocks, and both forms of the interruption marker.
sample() { cat <<'SAMPLE'
{"type":"user","timestamp":"2026-01-01T00:00:00.000Z","message":{"role":"user","content":"hello"}}
{"type":"api-request","timestamp":"2026-01-01T00:00:00.400Z","querySource":"repl_main_thread:x"}
{"type":"assistant","timestamp":"2026-01-01T00:00:05.000Z","thinkingDurationMs":4000,"message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"thinking"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:05.000Z","thinkingDurationMs":600,"message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"thinking"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:05.500Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:06.000Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Read"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:05.900Z","message":{"id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Grep"}],"usage":{"output_tokens":500,"output_tokens_details":{"thinking_tokens":300}}}}
{"type":"user","timestamp":"2026-01-01T00:00:06.200Z","message":{"role":"user","content":[{"type":"tool_result","content":"0123456789"}]}}
{"type":"user","timestamp":"2026-01-01T00:00:06.500Z","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"content":[{"type":"text","text":"abcde"},{"type":"image"}]}]}}
{"type":"user","isMeta":true,"timestamp":"2026-01-01T00:00:06.500Z","message":{"role":"user","content":[{"type":"text","text":"x"}]}}
{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}],"usage":{"output_tokens":80}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"server_tool_use","name":"advisor"}],"usage":{"output_tokens":80}}}
{"type":"assistant","timestamp":"2026-01-01T00:00:08.000Z","message":{"id":"m2","stop_reason":"tool_use","content":[{"type":"advisor_tool_result"}],"usage":{"output_tokens":80}}}
{"type":"user","timestamp":"2026-01-01T00:00:08.300Z","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}
{"type":"assistant","timestamp":"2026-01-01T00:01:40.000Z","thinkingDurationMs":91000,"message":{"id":"m3","stop_reason":"end_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":900,"output_tokens_details":{"thinking_tokens":700}}}}
{"type":"assistant","timestamp":"2026-01-01T00:01:40.500Z","message":{"id":"m3","stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":900,"output_tokens_details":{"thinking_tokens":700}}}}
{"type":"system","subtype":"turn_duration","timestamp":"2026-01-01T00:01:40.500Z"}
{"type":"user","isCompactSummary":true,"timestamp":"2026-01-01T00:03:20.000Z","message":{"role":"user","content":"x"}}
{"type":"user","isSidechain":true,"timestamp":"2026-01-01T00:03:20.500Z","message":{"role":"user","content":"x"}}
{"type":"assistant","isSidechain":true,"timestamp":"2026-01-01T00:03:20.600Z","message":{"id":"s1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}
this line is not JSON
{"type":"api-request","timestamp":"2026-01-01T00:03:21.000Z","querySource":"compact"}
{"type":"user","timestamp":"2026-01-01T00:05:00.000Z","message":{"role":"user","content":[{"type":"text","text":"again"}]}}
{"type":"assistant","timestamp":"2026-01-01T00:05:01.000Z","message":{"id":"m4","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Write"}],"usage":{"output_tokens":1200}}}
{"type":"assistant","timestamp":"2026-01-01T00:05:01.000Z","message":{"id":"m4","stop_reason":"tool_use","content":[{"type":"tool_use","name":"SomethingNew"}],"usage":{"output_tokens":1200}}}
{"type":"user","timestamp":"2026-01-01T00:05:02.000Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}
{"type":"api-request","timestamp":"2026-01-01T00:05:02.500Z","querySource":"repl_main_thread"}
{"type":"assistant","timestamp":"2026-01-01T00:05:03.000Z","message":{"id":"m5","stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":40}}}
{"type":"user","isMeta":true,"timestamp":"2026-01-01T00:05:04.000Z","message":{"role":"user","content":[{"type":"text","text":"x"}]}}
{"type":"user","timestamp":"2026-01-01T00:05:05.000Z","message":{"role":"user","content":[{"type":"tool_result","content":"late"}]}}
{"type":"user","timestamp":"2026-01-01T00:05:05.100Z","message":"hi"}
{"type":"assistant","timestamp":1767225905,"message":{"id":"m6","stop_reason":"tool_use","content":["bare",7,{"type":"tool_use","name":"Read"}],"usage":"none"}}
{"type":"user","timestamp":"2026-01-01T00:05:06.000Z","message":{"role":"user","content":["bare",{"type":"tool_result","content":[{"type":"text","text":["a","b"]},{"type":"text","text":"abc"}]}]}}
{"type":"assistant","timestamp":"2026-99-99T99:99:99Z","thinkingDurationMs":"SECRET TEXT","message":{"id":"m7","stop_reason":"pause_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":"x","output_tokens_details":{"thinking_tokens":"LEAKED WORDS"}}}}
{"type":"assistant","timestamp":"2026-01-01T00:05:07.000Z","message":{"id":"m7","stop_reason":"pause_turn","content":[{"type":"text","text":"x"}],"usage":{"output_tokens":30}}}
{"type":"assistant","timestamp":"2026-01-01T00:05:08.000Z","thinkingDurationMs":500,"message":{"id":"m8","stop_reason":"end_turn","content":[{"type":"thinking"}],"usage":{"output_tokens":50,"output_tokens_details":{"thinking_tokens":50}}}}
{"type":"system","subtype":"turn_duration","timestamp":"2026-01-01T00:05:08.200Z"}
{"type":"user","timestamp":"2026-01-01T00:05:10.000Z","message":{"role":"user","content":"three"}}
{"type":"assistant","timestamp":"2026-01-01T00:05:11.000Z","message":{"id":"m9","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}],"usage":{"output_tokens":20}}}
{"type":"user","timestamp":"2026-01-01T00:05:12.000Z","message":{"role":"user","content":"four"}}
{"type":"assistant","timestamp":"2026-01-01T00:05:13.000Z","thinkingDurationMs":100,"message":{"id":"m10","stop_reason":"end_turn","content":[{"type":"thinking"},{"type":"text","text":"x"}],"usage":{"output_tokens":70,"output_tokens_details":{"thinking_tokens":10}}}}
{"type":"user","timestamp":"2026-01-01T00:05:14.000Z","message":{"role":"user","content":"five"}}
{"type":"user","timestamp":"2026-01-01T00:05:15.000Z","message":{"role":"user","content":"[Request interrupted by user]"}}
{"type":"user","timestamp":"2026-01-01T00:05:16.000Z","message":{"role":"user","content":"six"}}
{"type":"assistant","timestamp":"2026-01-01T00:05:17.000Z","message":{"id":"m11","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Edit"}],"usage":{"output_tokens":15}}}
{"type":"user","timestamp":"2026-01-01T00:05:18.000Z","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"content":"[Request interrupted by user for tool use]"}]}}
SAMPLE
}

# What the filter must print for the sample, and where each event falls on the replay clock with a 20 s gap.
expected() { cat <<'EXPECTED'
{"ev":"turn","on":true}
{"ev":"step","kind":"think","tokens":300,"ms":4000}
{"ev":"step","kind":"think","tokens":0,"ms":600}
{"ev":"step","kind":"say","tokens":200}
{"ev":"step","kind":"read"}
{"ev":"step","kind":"search"}
{"ev":"obs","ok":true,"size":10}
{"ev":"obs","ok":false,"size":5}
{"ev":"step","kind":"run","tokens":80}
{"ev":"obs","ok":true,"size":2}
{"ev":"step","kind":"think","tokens":700,"ms":91000}
{"ev":"step","kind":"say","tokens":200}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"step","kind":"write","tokens":1200}
{"ev":"step","kind":"other"}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"step","kind":"say","tokens":40}
{"ev":"turn","on":false}
{"ev":"obs","ok":true,"size":4}
{"ev":"turn","on":true}
{"ev":"step","kind":"read","tokens":0}
{"ev":"obs","ok":true,"size":3}
{"ev":"step","kind":"think","tokens":0,"ms":0}
{"ev":"step","kind":"say","tokens":30}
{"ev":"step","kind":"think","tokens":50,"ms":500}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"step","kind":"run","tokens":20}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"step","kind":"think","tokens":10,"ms":100}
{"ev":"step","kind":"say","tokens":60}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"turn","on":false}
{"ev":"turn","on":true}
{"ev":"step","kind":"write","tokens":15}
{"ev":"obs","ok":false,"size":42}
{"ev":"turn","on":false}
EXPECTED
}
EXPECTED_AT="1 6 6 6.5 7 7 7.2 7.5 9 9.3 29.3 29.8 29.8 70.8 71.8 71.8 72.8 73.3 73.8 73.8 75.8 75.8 75.8 76.8 76.8 77.8 78.8 79 80.8 81.8 82.8 82.8 83.8 83.8 83.8 84.8 85.8 86.8 87.8 88.8 88.8"

# Compares the events the filter makes from file $1 with counts taken straight from its records.
check() {
    bad=0
    ev=$(events false < "$1") || { echo "  filter     jq stopped before the end of the file  MISMATCH"; bad=1; }
    raw=$(jq -rRn 'reduce (inputs | fromjson? | select(type == "object" and .isSidechain != true)
                          | .type as $t | select($t == "assistant" or $t == "user")
                          | (.message.content? | if type == "array" then .[] else empty end) | [$t, (.type? // "")]) as $p
                     ({c: 0, r: 0, t: 0};
                      if $p == ["assistant", "tool_use"] then .c += 1 elif $p == ["user", "tool_result"] then .r += 1
                      elif $p == ["assistant", "thinking"] then .t += 1 else . end)
                   | "\(.c) \(.r) \(.t)"' < "$1") || { echo "  records    could not be counted  MISMATCH"; return 1; }
    got=$(printf '%s\n' "$ev" | jq -rn '[inputs] as $e
        | def n(f): $e | map(select(f)) | length;
          ["turn", "step", "obs"] as $evs | ["think", "say", "write", "run", "search", "read", "other"] as $kinds
        | "\(n(.ev == "step" and .kind != "think" and .kind != "say")) \(n(.ev == "obs")) \(n(.ev == "step" and .kind == "think")) \(n(.ev == "turn" and .on)) \(n(.ev == "turn" and (.on | not))) \(n(
              (keys - ["ev", "on", "kind", "tokens", "ms", "ok", "size", "at"] != [])
              or ([to_entries[] | select((.value | type) == "string") | .key] - ["ev", "kind"] != [])
              or ([.[] | type] - ["string", "number", "boolean"] != [])
              or (.ev as $x | $evs | index($x) == null)
              or ((.kind // "say") as $x | $kinds | index($x) == null)))"') ||
        { echo "  events     could not be read back  MISMATCH"; return 1; }
    # shellcheck disable=SC2086
    set -- $raw $got
    row() { if [ "$4" = ok ]; then printf '  %-10s %s  ok\n' "$1" "$2"; else printf '  %-10s %s  MISMATCH\n' "$1" "$2"; bad=1; fi; }
    same() { if [ "$1" = "$2" ]; then echo ok; else echo no; fi; }
    row "tool calls" "$4 steps, $1 tool_use blocks" - "$(same "$4" "$1")"
    row "results" "$5 obs, $2 tool_result blocks" - "$(same "$5" "$2")"
    row "thinking" "$6 think steps, $3 thinking blocks" - "$(same "$6" "$3")"
    open=$(( $7 - $8 ))
    row "turns" "$7 opened, $8 closed (a session still running leaves one open)" - "$( [ "$open" = 0 ] || [ "$open" = 1 ] && echo ok || echo no)"
    row "shape" "$9 events hold anything but kinds, counts, sizes, durations and booleans" - "$(same "$9" 0)"
    return $bad
}

MODE=follow FILE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --replay|--check) MODE=${1#--}; shift ;;
        --) shift; break ;;
        -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option $1 (flags for the app go after --)" ;;
        *) FILE=$1; shift ;;
    esac
done

if [ "$MODE" = check ]; then
    ok=0
    if [ -z "$FILE" ]; then
        FILE=$(mktemp "${TMPDIR:-/tmp}/mind-tap.XXXXXX")
        trap 'rm -f "$FILE" "$FILE.want" "$FILE.got" "$FILE.live" "$FILE.first"' EXIT
        sample > "$FILE"
        expected > "$FILE.want"
        events false < "$FILE" > "$FILE.got" || true      # check() below reports a filter that stops early
        echo "built-in sample:"
        if cmp -s "$FILE.want" "$FILE.got"; then echo "  events     as expected  ok"
        else echo "  events     MISMATCH (< expected, > got)"; diff "$FILE.want" "$FILE.got" || true; ok=1; fi
        at=$(GAP=20; events true < "$FILE" | jq -r .at | tr '\n' ' ' | sed 's/ $//')
        if [ "$at" = "$EXPECTED_AT" ]; then echo "  clock      as expected  ok"
        else echo "  clock      MISMATCH: $at"; ok=1; fi
        # The live path, with `head` standing in for the app: a record appended after a second must come out
        # as an event at once, and following must end when the stand-in exits. If something in the pipe is
        # holding events back, the flood six seconds in pushes the first one through, late, and the check says so.
        : > "$FILE.live"
        ( sleep 1; sample | head -n 1 >> "$FILE.live"
          sleep 5; yes "$(sample | sed -n 8p)" | head -n 5000 >> "$FILE.live" ) 2>/dev/null &
        writer=$!
        began=$(date +%s)
        follow "$FILE.live" head -n 1 > "$FILE.first"
        took=$(( $(date +%s) - began ))
        kill $writer 2>/dev/null || true
        wait $writer 2>/dev/null || true
        if [ "$(cat "$FILE.first")" = '{"ev":"turn","on":true}' ] && [ $took -lt 5 ]; then echo "  live       an appended record arrived in $took s and following ended  ok"
        else echo "  live       MISMATCH: got '$(cat "$FILE.first")' after $took s (late means something is buffering)"; ok=1; fi
    else
        [ -f "$FILE" ] || die "no such file: $FILE"
        echo "$FILE:"
    fi
    check "$FILE" || ok=1
    [ $ok = 0 ] && echo "check: all passed" || { echo "check: FAILED"; exit 1; }
    exit 0
fi

[ -x "$APP" ] || die "the app is not built. Run ./build.sh first"
if [ "$MODE" = replay ]; then
    [ -n "$FILE" ] || die "--replay needs a session file"
    [ -f "$FILE" ] || die "no such file: $FILE"
    echo "mind-tap: replaying $FILE (waits over $GAP s shortened). Q quits." >&2
    events true < "$FILE" | "$APP" --mind "$@"
    exit 0
fi

# The most recently modified session file directly inside any project folder.
# Subagents' own files (agent-*.jsonl, kept beside the sessions by some versions) are not sessions.
[ -n "$FILE" ] || FILE=$(find "$HOME/.claude/projects" -mindepth 2 -maxdepth 2 -type f -name '*.jsonl' ! -name 'agent-*' \
                              -exec stat -f '%m %N' {} + 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)
[ -n "$FILE" ] && [ -f "$FILE" ] || die "no session file found under $HOME/.claude/projects; pass one as the first argument"
echo "mind-tap: following $FILE. It does not switch if another session starts. Q quits." >&2
follow "$FILE" "$APP" --mind "$@"
