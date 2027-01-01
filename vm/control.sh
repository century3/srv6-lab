#!/bin/sh
set -eu
if [ "$1" = client ]; then
    echo "$action"
    case "$action" in *.pcap|dynamic.html) exec 2>"/tmp/$action.b64" ;; esac
    while IFS= read -r line; do
        case "$line" in
            DONE*) echo "${line#DONE }" > "$status"; exit ;;
            *) echo "$line" >&2 ;;
        esac
    done
    exit 1
fi
export action="$1" status="/tmp/status.$$"
trap 'rm -f "$status"' EXIT
socat -T 60 UNIX-CONNECT:/run/lab.sock EXEC:"sh $0 client"
test -s "$status"
case "$action" in
    *.pcap|dynamic.html) base64 -d "/tmp/$action.b64" > "/tmp/$action" ;;
esac
exit "$(cat "$status")"
