#!/bin/sh
set -eu
cd "$(dirname "$0")"

node() {
    n=$1; shift
    docker exec "clab-srv6-$n" "$@"
}

route() {
    node "$1" vtysh -c 'configure terminal' -c "ipv6 route $2 $3"
}

configure() {
    for r in r1 r2 r3 r4; do
        node "$r" touch /etc/frr/vtysh.conf
        for i in 1 2 3 4 5; do
            if node "$r" vtysh -c 'show ipv6 route' >/dev/null 2>&1; then break; fi
            if [ "$i" = 5 ]; then docker logs --tail 25 "clab-srv6-$r"; exit 1; fi
            sleep 1
        done
        node "$r" sysctl -qw net.ipv6.conf.all.forwarding=1
        for dev in all eth1 eth2; do
            node "$r" sysctl -qw "net.ipv6.conf.$dev.seg6_enabled=1"
        done
    done
    while read -r r intf addr; do
        node "$r" ip -6 addr replace "2001:db8:$addr/64" dev "eth$intf" nodad
    done <<'ADDR'
h1 1 10::10
r1 3 10::1
r1 1 12::1
r2 1 12::2
r2 2 24::2
r4 1 24::4
r1 2 13::1
r3 1 13::3
r3 2 34::3
r4 2 34::4
r4 3 40::4
h2 1 40::10
ADDR
    node h1 ip -6 route replace 2001:db8:40::/64 via 2001:db8:10::1
    node h2 ip -6 route replace 2001:db8:10::/64 via 2001:db8:40::4
    route r1 2001:db8:40::/64 2001:db8:12::2
    route r2 2001:db8:40::/64 2001:db8:24::4
    route r4 2001:db8:10::/64 2001:db8:24::2
    route r2 2001:db8:10::/64 2001:db8:12::1
    for hop in 2 3; do
        route r1 "fc00:$hop::/64" "2001:db8:1$hop::$hop"
        route "r$hop" fc00:4::/64 "2001:db8:${hop}4::4"
        node "r$hop" ip -6 route replace "fc00:$hop::1/128" encap seg6local action End dev eth2
    done
    node r4 ip -6 route replace fc00:4::1/128 encap seg6local action End.DX6 nh6 2001:db8:40::10 dev eth3
}

policy() {
    echo "SRv6: R1 -> R$1 -> R4 (fc00:$1::1, fc00:4::1)"
    node r1 ip -6 route replace 2001:db8:40::10/128 encap seg6 mode encap \
        segs "fc00:$1::1,fc00:4::1" via "2001:db8:1$1::$1" dev "eth$(($1 - 1))"
}

plain() {
    if [ -n "$(node r1 ip -6 route show exact 2001:db8:40::10/128)" ]; then
        node r1 ip -6 route del 2001:db8:40::10/128
    fi
}

probe() {
    node h1 ping -6 -c 3 -W 2 2001:db8:40::10
}

capture() {
    pid=$(docker inspect -f '{{.State.Pid}}' "clab-srv6-$1")
    nsenter -t "$pid" -n tcpdump -U -ni "$2" -c 1 -w "$3.pcap" "$4" &
    cap=$!
    sleep 1
    probe || { kill "$cap" 2>/dev/null || wait "$cap"; exit 1; }
    sleep 1
    if kill -0 "$cap" 2>/dev/null; then
        kill "$cap"
        echo "Missing expected packet: $3" >&2
        exit 1
    fi
    wait "$cap"
    tcpdump -nnvr "$3.pcap"
}

case "${1:-}" in
    up)
        containerlab deploy -t srv6.clab.yml
        configure
        policy 3 ;;
    test)
        plain
        capture r2 eth1 plain 'icmp6 and dst 2001:db8:40::10'
        policy 3
        capture r3 eth1 end 'ip6[6] = 43 and ip6[42] = 4 and ip6[43] = 1 and dst fc00:3::1'
        capture r4 eth2 dx6 'ip6[6] = 43 and ip6[42] = 4 and ip6[43] = 0 and dst fc00:4::1'
        capture h2 eth1 inner 'icmp6 and src 2001:db8:10::10 and dst 2001:db8:40::10' ;;
    plain) plain; probe ;;
    sr|te-r3) policy 3; probe ;;
    te-r2) policy 2; probe ;;
    te)
        for hop in 2 3; do
            policy "$hop"
            # In this two-SID SRH, bytes 66-67 hold the second hextet of Segment List[1].
            capture r4 "eth$((hop - 1))" "te-r$hop" \
                "ip6[6] = 43 and ip6[42] = 4 and ip6[43] = 0 and ip6[44] = 1 and dst fc00:4::1 and ip6[66:2] = $hop"
        done ;;
    show)
        for r in r1 r2 r3 r4; do
            echo "=== $r ==="
            node "$r" vtysh -c 'show ipv6 route'
            node "$r" ip -6 route show | grep encap || [ "$r" = r1 ]
        done ;;
    down) containerlab destroy -t srv6.clab.yml --cleanup ;;
    *) echo 'Usage: sh lab.sh up|plain|sr|test|te-r2|te-r3|te|show|down' >&2; exit 2 ;;
esac
