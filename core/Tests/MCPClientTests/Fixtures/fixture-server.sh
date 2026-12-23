#!/bin/sh
# A small MCP server for the tests that start a real child process.
#
# It has no JSON parser. It relies on the app's client writing each message as one line
# with its keys in sorted order, so that "id" comes first, and it looks for the method and
# the tool name as text. That is enough to list two tools and answer calls.
#
# Usage: fixture-server.sh <mode> [argument ...]
#
#   legacy     Speaks 2025-11-25: refuses server/discover, answers initialize.
#   modern     Speaks 2026-07-28: answers server/discover, refuses initialize.
#   lingering  legacy, but keeps running after its input is closed. SIGTERM ends it.
#   stubborn   legacy, but keeps running after its input is closed and ignores SIGTERM.
#   litter     legacy, and starts a child process that it leaves behind.
#   witness    Like stubborn, but SIGTERM makes the file $FIXTURE_WITNESS names; SIGPIPE is ignored.
#   deaf       Closes its own input at once and keeps running. SIGTERM ends it.
#   unreading  Never reads its input, which stays open, and keeps running. SIGTERM ends it.
#   flood      Writes numbered notifications without end, as fast as it can, and reads nothing.
#
# Tools: "arguments" returns the arguments after the mode, each in brackets;
# "environment" returns some environment variables and the working directory; "length"
# returns the length of the request's line; "complain" writes to the error stream;
# "big" returns a very long line; "crash" exits without answering; "flood" writes as many
# valid notifications as $FIXTURE_FLOOD says, as fast as its output takes them, and then
# answers. "received" reports the last "length" request's size and cancelled request IDs.

mode=$1
shift

# Runs for as long as the process that started the server (the test run) is alive. The
# modes that stay running, and the child that "litter" leaves behind, wait this way, so
# that a test run that is killed, or a test that gives up before it has shut its server
# down, leaves nothing running for more than a second.
linger() {
    while kill -0 "$PPID" 2>/dev/null; do sleep 1; done
}

# Makes text safe inside a JSON string. The tests pass nothing with a line break in it.
escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

result() {
    printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$1" "$2"
}

failure() {
    printf '{"jsonrpc":"2.0","id":%s,"error":{"code":%s,"message":"%s"}}\n' "$1" "$2" "$3"
}

text() {
    if [ "$mode" = modern ]; then
        result "$1" "{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"$(escape "$2")\"}],\"isError\":false}"
    else
        result "$1" "{\"content\":[{\"type\":\"text\",\"text\":\"$(escape "$2")\"}],\"isError\":false}"
    fi
}

tools='[{"name":"arguments","description":"The arguments the server was started with.","inputSchema":{"type":"object"}},{"name":"environment","title":"Environment","description":"Some of the environment.","inputSchema":{"type":"object","properties":{}},"annotations":{"readOnlyHint":true}}]'

joined=
cancellations=
last_length=0
for argument in "$@"; do
    joined="$joined[$argument]"
done

echo "fixture: started in $mode mode" >&2

case $mode in
    stubborn)
        trap '' TERM
        ;;
    witness)
        trap ': > "$FIXTURE_WITNESS"' TERM
        # Nor does it end by writing to an error stream that nobody reads any more.
        trap '' PIPE
        ;;
    litter)
        linger &
        echo "fixture: child $!" >&2
        ;;
    deaf)
        exec <&-
        echo "fixture: deaf" >&2
        linger
        ;;
    unreading)
        echo "fixture: unreading" >&2
        while :; do sleep 1; done
        ;;
    flood)
        number=0
        while :; do
            number=$((number + 1))
            printf '{"jsonrpc":"2.0","method":"notifications/flood","params":{"number":%s}}\n' "$number"
        done
        ;;
esac

prefix=
while IFS= read -r line; do
    line=$prefix$line
    prefix=
    id=${line#*\"id\":}
    id=${id%%,*}
    case $line in
        *'"method":"fixture/pauseAfterByte"'*)
            # Leave the next line partly read until the test opens the gate.
            prefix=$(dd bs=1 count=1 2>/dev/null)
            echo "fixture: read first byte" >&2
            IFS= read -r unused < "$FIXTURE_GATE"
            ;;
        *'"method":"server/discover"'*)
            if [ "$mode" = modern ]; then
                result "$id" '{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"ttlMs":3600000,"cacheScope":"public"}'
            else
                failure "$id" -32601 "Method not found"
            fi
            ;;
        *'"method":"initialize"'*)
            if [ "$mode" = modern ]; then
                failure "$id" -32601 "Method not found. This server speaks 2026-07-28."
            else
                result "$id" '{"protocolVersion":"2025-11-25","capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":"fixture","version":"1"}}'
            fi
            ;;
        *'"method":"notifications/cancelled"'*)
            cancelled=${line#*\"requestId\":}
            cancelled=${cancelled%%\}*}
            cancellations="$cancellations[$cancelled]"
            ;;
        *'"method":"notifications/'*)
            ;;
        *'"method":"tools/list"'*)
            if [ "$mode" = modern ]; then
                result "$id" "{\"resultType\":\"complete\",\"tools\":$tools,\"ttlMs\":60000,\"cacheScope\":\"public\"}"
            else
                result "$id" "{\"tools\":$tools}"
            fi
            ;;
        *'"method":"tools/call"'*)
            case $line in
                *'"name":"arguments"'*)
                    text "$id" "$joined"
                    ;;
                *'"name":"environment"'*)
                    text "$id" "FIXTURE_VALUE=$FIXTURE_VALUE INHERITED=$INHERITED OVERRIDDEN=$OVERRIDDEN PWD=$PWD pwd=$(pwd)"
                    ;;
                *'"name":"length"'*)
                    last_length=${#line}
                    text "$id" "$last_length"
                    ;;
                *'"name":"received"'*)
                    text "$id" "$last_length $cancellations"
                    ;;
                *'"name":"complain"'*)
                    echo "fixture: 0123456789 0123456789 0123456789 0123456789 the end of the complaint" >&2
                    text "$id" "complained"
                    ;;
                *'"name":"big"'*)
                    text "$id" "$(head -c 5000 /dev/zero | tr '\0' 'x')"
                    ;;
                *'"name":"flood"'*)
                    yes '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}' | head -n "$FIXTURE_FLOOD"
                    text "$id" "flooded"
                    ;;
                *'"name":"crash"'*)
                    echo "fixture: crashing" >&2
                    exit 3
                    ;;
                *)
                    failure "$id" -32602 "Unknown tool"
                    ;;
            esac
            ;;
        *)
            failure "$id" -32601 "Method not found"
            ;;
    esac
done

case $mode in
    lingering | stubborn)
        echo "fixture: input closed, still here" >&2
        linger
        ;;
    witness)
        # The test of this mode kills the process that started the server, on purpose, and
        # then looks at what the watcher does to a server that stays. So this one does not
        # go when its parent goes, as the others do. If nothing ends it, it gives up by
        # itself after a minute.
        echo "fixture: input closed, still here" >&2
        waited=0
        while [ "$waited" -lt 60 ]; do
            sleep 1
            waited=$((waited + 1))
        done
        ;;
esac
