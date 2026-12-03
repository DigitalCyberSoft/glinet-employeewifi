#!/bin/sh
# Employee WiFi auto-open. While the router has no uplink, dnsmasq answers the hostnames that
# phones and laptops use for their connectivity check with this router's address. nginx sends
# those requests to probe.lua (see /etc/nginx/gl-conf.d/empwifi.conf), which redirects them to
# /wifi/, so the device shows "Sign in to network" and opens the employee page by itself.
#
# The override is removed as soon as any uplink has an address, without waiting for an
# internet check: a hotel's own sign-in page has to reach devices through those same hostnames.
#
# Event-driven, no daemon: /etc/hotplug.d/iface/99-empwifi runs `reconcile` on interface
# changes; the package scripts and the admin page run it on install, removal and toggling.
# Usage: autoopen.sh reconcile|off|status

HOSTS=/tmp/hosts/empwifi    # dnsmasq reads every file in /tmp/hosts (addn-hosts) on SIGHUP
NAMES="connectivitycheck.gstatic.com connectivitycheck.android.com clients3.google.com captive.apple.com www.msftconnecttest.com www.msftncsi.com detectportal.firefox.com"

enabled() {
	[ "$(uci -q get empwifi.global.auto_open)" != "0" ]
}

# Online = a default route exists, or any network in the firewall's "wan" zone is up with an
# address (GL lists the repeater, ethernet WAN, tethering and cellular there). It errs towards
# "online" on purpose: a missed popup costs nothing, while an override left in place when the
# router is online hides the real connectivity check and any hotel sign-in page.
online() {
	local z n s
	[ -n "$(ip route show default 2>/dev/null)" ] && return 0
	[ -n "$(ip -6 route show default 2>/dev/null)" ] && return 0
	for z in $(uci -q show firewall | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
		[ "$(uci -q get "firewall.$z.name")" = "wan" ] || continue
		for n in $(uci -q get "firewall.$z.network"); do
			s="$(ubus call "network.interface.$n" status 2>/dev/null)" || continue
			[ "$(echo "$s" | jsonfilter -e '@.up')" = "true" ] || continue
			[ -n "$(echo "$s" | jsonfilter -e '@["ipv4-address"][0].address' -e '@["ipv6-address"][0].address')" ] && return 0
		done
	done
	return 1
}

desired() {
	if enabled && ! online; then echo on; else echo off; fi
}

# Same call as OpenWrt's own `/etc/init.d/dnsmasq reload` (procd_send_signal); procd delivers
# it into dnsmasq's jail. A dnsmasq that is not running reads /tmp/hosts when it starts.
signal_dnsmasq() {
	ubus call service signal '{"name":"dnsmasq","signal":1}' >/dev/null 2>&1 && return 0
	pidof dnsmasq >/dev/null || return 0
	logger -t empwifi "auto-open: could not signal dnsmasq to reload $HOSTS"
	return 1
}

turn_on() {
	local ip n tmp
	ip="$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@["ipv4-address"][0].address')"
	[ -n "$ip" ] || ip="$(uci -q get network.lan.ipaddr | cut -d/ -f1)"
	if [ -z "$ip" ]; then
		logger -t empwifi "auto-open: no LAN address, cannot redirect"
		return 1
	fi
	# Written next to, not inside, /tmp/hosts: dnsmasq would read a half-written file there.
	tmp="/tmp/empwifi-hosts.$$"
	{
		echo "# Employee WiFi auto-open: present only while the router has no uplink"
		for n in $NAMES; do echo "$ip $n"; done
	} > "$tmp" || { rm -f "$tmp"; return 1; }
	if cmp -s "$tmp" "$HOSTS"; then
		rm -f "$tmp"
		return 0
	fi
	mkdir -p /tmp/hosts && mv -f "$tmp" "$HOSTS" || { rm -f "$tmp"; return 1; }
	logger -t empwifi "auto-open on: no uplink, connectivity checks go to http://$ip/wifi/"
	signal_dnsmasq
}

turn_off() {
	[ -e "$HOSTS" ] || return 0
	rm -f "$HOSTS" || return 1
	logger -t empwifi "auto-open off"
	signal_dnsmasq && return 0
	# dnsmasq still holding the override would keep hiding connectivity checks (and any
	# hotel sign-in page) while the router is online. Worth a restart.
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
}

# Interface events come in bursts and these runs overlap. Instead of a lock, each run checks
# again after applying and applies again if the state moved: the run that applies last also
# checks last, so the file ends up matching the router's state.
reconcile() {
	local i want now
	want="$(desired)"
	for i in 1 2 3 4 5; do
		if [ "$want" = on ]; then turn_on || return 1; else turn_off || return 1; fi
		now="$(desired)"
		[ "$now" = "$want" ] && return 0
		want="$now"
	done
	logger -t empwifi "auto-open: uplink kept changing; the next interface event settles it"
	return 1
}

case "$1" in
	reconcile) reconcile ;;
	off) turn_off ;;
	status)
		printf 'enabled=%s online=%s active=%s\n' \
			"$(enabled && echo 1 || echo 0)" "$(online && echo 1 || echo 0)" "$([ -e "$HOSTS" ] && echo 1 || echo 0)"
		;;
	*) echo "usage: $0 reconcile|off|status" >&2; exit 2 ;;
esac
