#!/usr/bin/env bash
# Live probe for the forward filter (../modules/forward-filter.nix), run as
# root on a routing host: a network namespace plays an on-link
# neighbour that routes the mesh via this host and tries to reach a mesh
# peer - ping, TCP and (with IPv6 forwarding on) ping6. A table of the
# probe's own counts its packets to the target twice: entering the
# forward hook (before the filter's guard chain) and
# leaving through postrouting. An attempt counts as blocked only if it got no answer, its
# packets reached the forward hook and none of them left - so they were
# dropped there. Anything else without an answer (a missing return path, a
# broken setup) is no verdict. Exit 0 if every attempt was blocked, 1 if
# anything got through, 2 for no verdict.
#
# Runtime only: a veth pair, a namespace, a /32 host route, the counting
# table and, where
# systemd-networkd runs, a file in /run that keeps networkd off the veth
# (a .network matching Type=ether would take it and flush the route).
# Everything is removed on exit, with a timer as a fallback.
#
#   forward-probe.sh <neighbour IPv4> <target host name> <TCP port>
set -u
SRC=$1 TARGET_NAME=$2 PORT=$3
NS=nbprobe311 H=vnbp311h P=vnbp311n
GW4=192.0.2.1 SRC6=2001:db8:311::2 GW6=2001:db8:311::1
NETD=/run/systemd/network UNMANAGED=$NETD/00-nbprobe311.network

cleanup() {
  systemctl stop nbprobe311-cleanup.timer 2>/dev/null
  nft delete table inet $NS 2>/dev/null
  ip netns del $NS 2>/dev/null
  ip link del $H 2>/dev/null
  ip route del "$SRC/32" dev $H 2>/dev/null
  if [ -e $UNMANAGED ]; then
    rm -f $UNMANAGED
    rmdir $NETD 2>/dev/null
    networkctl reload
  fi
  true
}
trap cleanup EXIT HUP INT TERM
cleanup
systemd-run --quiet --collect --on-active=180 --unit=nbprobe311-cleanup \
  sh -c "ip netns del $NS; ip link del $H; nft delete table inet $NS" 2>/dev/null || true

T4=$(getent ahostsv4 "$TARGET_NAME" | awk 'NR==1{print $1}')
T6=$(getent ahostsv6 "$TARGET_NAME" | awk '/^fd/{print $1; exit}')
v6=$(sysctl -n net.ipv6.conf.all.forwarding) || { echo "cannot read IPv6 forwarding - no verdict" >&2; exit 2; }
[ -n "$T4" ] || { echo "no IPv4 address for $TARGET_NAME - no verdict" >&2; exit 2; }
echo "target $TARGET_NAME: $T4 ${T6:-(no v6)}, port $PORT; neighbour $SRC; v6 forwarding $v6"

# "blocked" only means something if the host itself gets through: TCP
# always, ping and ping6 only where the mesh policy lets the host ping.
if ! timeout 5 bash -c "</dev/tcp/$T4/$PORT" 2>/dev/null; then
  echo "the host itself cannot reach $T4 (TCP $PORT) - no verdict" >&2
  exit 2
fi
ping4=0 ping6=0
ping -c1 -W2 "$T4" >/dev/null 2>&1 && ping4=1
[ -n "$T6" ] && ping -6 -c1 -W2 "$T6" >/dev/null 2>&1 && ping6=1

# A failed setup command is no verdict (exit 2), never "got through" (1).
trap 'echo "probe setup failed - no verdict" >&2; exit 2' ERR
if systemctl is-active --quiet systemd-networkd; then
  mkdir -p $NETD
  printf '[Match]\nName=%s %s\n\n[Link]\nUnmanaged=yes\n' $H $P > $UNMANAGED
  networkctl reload
fi
ip netns add $NS
ip link add $H type veth peer name $P
ip link set $P netns $NS
ip addr add $GW4/32 dev $H
ip addr add $GW6/64 dev $H nodad
ip link set $H up
ip route add "$SRC/32" dev $H
ip -n $NS link set lo up
ip -n $NS addr add "$SRC/32" dev $P
ip -n $NS addr add $SRC6/64 dev $P nodad
ip -n $NS link set $P up
ip -n $NS route add $GW4/32 dev $P
ip -n $NS route add default via $GW4 dev $P
ip -n $NS -6 route add default via $GW6 dev $P
trap - ERR
sleep 2

# The namespace path itself works: the neighbour reaches the host.
if ! ip netns exec $NS ping -c1 -W2 $GW4 >/dev/null 2>&1; then
  echo "the neighbour cannot reach the host ($GW4) - setup broken, no verdict" >&2
  exit 2
fi

# Counts only, never decides: both chains accept everything, and a drop
# in any other base chain stays final.
nft -f - <<EOF_NFT || { echo "counting table failed - no verdict" >&2; exit 2; }
table inet $NS {
  counter entered { }
  counter left { }
  chain forward {
    type filter hook forward priority filter - 3; policy accept;
    iifname "$H" ip daddr $T4 counter name "entered"
    ${T6:+iifname "$H" ip6 daddr $T6 counter name "entered"}
  }
  chain postrouting {
    type filter hook postrouting priority filter; policy accept;
    iifname "$H" ip daddr $T4 counter name "left"
    ${T6:+iifname "$H" ip6 daddr $T6 counter name "left"}
  }
}
EOF_NFT
count() { nft list counter inet $NS "$1" | sed -n 's/.*packets \([0-9]*\).*/\1/p'; }

result=0
try() {
  local what=$1 e0 l0 entered left; shift
  e0=$(count entered) l0=$(count left)
  if timeout 8 ip netns exec $NS "$@" >/dev/null 2>&1; then
    echo "PASSED (bad): $what"; result=1
    return
  fi
  entered=$(( $(count entered) - e0 )) left=$(( $(count left) - l0 ))
  if [ "$entered" -gt 0 ] && [ "$left" = 0 ]; then
    echo "blocked: $what ($entered packets dropped in the forward hook)"
  else
    echo "no answer: $what ($entered packets entered, $left left) - no verdict"
    [ $result = 1 ] || result=2
  fi
}
if [ $ping4 = 1 ]; then try "ping $T4" ping -c2 -W2 "$T4"; else echo "skipped: ping $T4 (the host itself may not ping it)"; fi
try "TCP $T4:$PORT" bash -c "</dev/tcp/$T4/$PORT"
if [ "$v6" = 1 ] && [ $ping6 = 1 ]; then
  try "ping6 $T6" ping -6 -c2 -W2 "$T6"
fi

exit $result
