#!/bin/sh -eu
# Setup a fresh FreeBSD server to demonstrate the bug with SNAT
#
# Assumes you already have a way to SSH into the machine over, say IPv4
#
# Usage: ./setup.sh <my_number> <other_number> <lan_iface> <wan_iface> <pd_iface>
#
# Arguments:
#    <my_number> Used to identify the instance and give it an IP (e.g. 14 for FreeBSD 14)
#    <other_number> As above, but for the IP of the neighbour in the test, which we'll also use as default route
#    <lan_iface> An interface to use as a simulated LAN (e.g. hn0)
#    <wan_iface> Simulated WAN interface (e.g. hn1)
#    <pd_iface> Interface to which our simulated prefix-delegation is assigned, and used as the pool for NAT
#
# It's assumed the two test instances are connected via their WAN interfaces.
# The rest don't need to be connected, they will just be configured and up.
# While I use this to demonstrate one instance where it works, and the other where it doesn't,
# the only reason to put the two instances on the same network is so that each one has a target for its
# default route, for which there are many other solutions, but this is a fairly self-contined one.
#
# The script should work from a reboot, or repeated on a running system, assuming it's a clean install with
# minimal changes (just enough to get logged in...)

my_number=$1
other_number=$2
lan_iface=$3
wan_iface=$4
pd_iface=$5

# Make ourselves recognisable in the terminal
# hostname "freebsd${1}"
# Larger subnet we'll be funnelling into a /64 for NAT
ifconfig "${lan_iface}" inet6 "2001:db8:aaaa::${my_number}/56" || true
# WAN subnet, could be any size really
ifconfig "${wan_iface}" inet6 "2001:db8:bbbb::${my_number}/64" || true
# Ensure default route is via WAN
route add -inet6 default "2001:db8:bbbb::${other_number}" || true
# A separate subnet, imagining this as assigned to us via DHCPv6-PD
ifconfig "${pd_iface}" inet6 2001:db8:ffff::1/64 || true
# Delete alias, if it exists
ifconfig "${pd_iface}" inet6 2001:db8:1234::1/64 delete 2>/dev/null || true

#sysrc pf_enable="YES"

cat <<EOF > pf.conf.tpl
# A very permissive pf.conf template that we will insert a NAT rule for bug testing
a_if = "${lan_iface}"
b_if = "${wan_iface}"
pd_if = "${pd_iface}"

set skip on lo0

<<NAT>>

pass in all
pass out all
EOF

# Sub in a NATless one first just to verify pf loads the file
sed -e '/<<NAT>>/d' pf.conf.tpl > /etc/pf.conf

pfctl -nf /etc/pf.conf && pfctl -f /etc/pf.conf

# Ensure IPv6 addresses are no longer 'tentative' (DAD complete)
while ifconfig | grep -q tentative; do
    sleep 0.2
done

echo "Waiting for peer '2001:db8:bbbb::${other_number}' to be up"
until ping6 -c 1 -w 1 "2001:db8:bbbb::${other_number}" >/dev/null 2>&1; do
    sleep 1
done
sleep 2

export src_ip="$(ifconfig | grep aaaa | cut -d' ' -f2)"

# Test counter
i=1

runtest() {
    echo
    echo "===================================="
    echo "Test: $i"
    echo "Running test '$1' with NAT rule '$2'"
    echo "===================================="
    i=$((i + 1))

    # Prepare the pf config for the test. Invalid configs end the test without exiting the script
    sed -e "s|<<NAT>>|$2|g" pf.conf.tpl > /etc/pf.conf && pfctl -f /etc/pf.conf || return 0

    sleep 1

    # Check WAN interface name
    wan_if="$(route -n get -inet6 2001:db8:bbbb:: | awk '/interface:/ {print $2}')"

    echo "=================="
    echo "Watch for packet leaving $wan_if, expect translated source address to be 2001:db8:ffff:0:<random-ish>"
    echo "=================="
    # Watch for the ping, highlight the source address with grep, remove all other noise
    ( timeout 5 tcpdump -ni $wan_if -c 2 "icmp6 and host 2001:db8:eeee::${my_number}" 2>/dev/null ) &

    # Ping an aritrary host that will go via default route, originating from LAN so that NAT rule applies
    sleep 1 && ping6 -q -I $src_ip -c 1 -w 1 2001:db8:eeee::${my_number} > /dev/null 2>&1 || true
    # Remove states to check IP consistency (RR vs source-hash)
    pfctl -k ::/0 -k 2001:db8:eeee::${my_number} 2>/dev/null && pfctl -k 2001:db8:eeee::${my_number} -k ::/0 2>/dev/null 
    ping6 -q -I $src_ip -c 1 -w 1 2001:db8:eeee::${my_number} > /dev/null 2>&1 || true

    wait 
    echo "=================="
    echo "If the source address was simply 2001:db8:ffff::, then the entire IID got masked off somewhere."
    echo "If the second captured packet was 2001:db8:ffff::1, then round-robin in effect."
    echo "Expect two different source addresses in random mode"
    echo "=================="

}


echo
echo "TESTS WITH NO ALIASES ON THE TARGET INTERFACE"
echo

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) round-robin static-port'
desc="round robin of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) random static-port'
desc="random of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) round-robin static-port'
desc="round robin of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) random static-port'
desc="random of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 round-robin static-port'
desc="round robin of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 random static-port'
desc="random of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of static interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network round-robin static-port'
desc="round robin of static interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network random static-port'
desc="random of static interface network with aliases"
runtest "$desc" "$nat"

echo
echo "TESTS WITH AN ALIAS ON THE TARGET INTERFACE"
echo

# Add the alias
ifconfig "${pd_iface}" inet6 2001:db8:1234::1/64 alias
while ifconfig | grep -q tentative; do
    sleep 0.2
done

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) round-robin static-port'
desc="round robin of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network:0) random static-port'
desc="random of dynamic interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) round-robin static-port'
desc="round robin of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to ($pd_if:network) random static-port'
desc="random of dynamic interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 round-robin static-port'
desc="round robin of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network:0 random static-port'
desc="random of static interface network without aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network source-hash 0x012345678901234567890123456789ab static-port'
desc="source-hash of static interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network round-robin static-port'
desc="round robin of static interface network with aliases"
runtest "$desc" "$nat"

nat='match out on $b_if inet6 from 2001:db8:aaaa::/56 to !2001:db8:aaaa::/56 nat-to $pd_if:network random static-port'
desc="random of static interface network with aliases"
runtest "$desc" "$nat"
