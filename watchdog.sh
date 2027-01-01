#!/bin/sh
# KBKO AmneziaWG watchdog v4.1 - unattended/travel proof.
# v4.1 (2027-01-01, owner travelling): persistent fail-count in /etc (survives
#   reboot/power loss), auto-reboot guard 12h->3h, lock stale 600s->1800s +
#   heartbeat touch (long renew runs must not be lock-broken into concurrency),
#   fail-count only increments when WAN internet is proven OK (a dead line
#   must not pre-arm a reboot for the moment it returns), ARP flush on WAN
#   renew, init service enable ensured every run.
# v3 failure 2026-12-31/2027-01-01 (main ZTE router on powerbank died, power
#   returned hours later): SG received ZERO UDP from home - packets never left
#   the Archer. v3 only restarted the awg interface; it never checked whether
#   the WAN itself was healthy. After a long upstream death the Archer can sit
#   on a stale DHCP lease / stale gateway ARP / stale host-route via the old
#   gateway, so awg restarts send into a dead WAN. Manual Archer reboot fixed
#   it because boot forces fresh WAN DHCP + fresh routes.
# v4 fixes:
#   1. WAN health proof before awg work: WAN address + gateway ping, or direct
#      internet ping bound to the WAN device. If WAN is dead, renew it
#      (ifdown/ifup wan, then network restart) - the part reboot used to do.
#   2. Stale endpoint host-route deleted and re-added via the CURRENT gateway;
#      conntrack UDP entries to the endpoint flushed when the tool exists.
#   3. Listen-port rotation starts at attempt 3 (was 4).
#   4. procd respawn loop service in addition to cron, so a dead crond cannot
#      wedge recovery forever.
#   5. Last resort, replicating his manual fix: WAN internet proven OK but
#      VPN still dead after 3 consecutive failed runs and uptime > 15 min ->
#      one auto-reboot, at most once per 12 h (persistent timestamp).
# v3 - power-restore proof.
# v2 failure 2026-12-30 (real power return, after simulated ifdown test passed):
#   Router sent valid handshake initiations every ~5s, SG server received them
#   and sent responses (tcpdump + amneziawg-go debug log), but handshake never
#   completed: response blackholed on return path / stale NAT-conntrack mapping
#   (same external source port kept alive by the 5s retries).
#   v2 only re-set the endpoint in-place and only ifdown/ifup when the link was
#   missing, so it kept the same socket/source port forever and never recovered.
# v3 fixes:
#   1. Escalation: attempt 1 in-place endpoint set; attempt 2+ full ifdown/ifup
#      (new socket + new NAT mapping); attempt 4+ rotate listen_port + ifup.
#   2. No @reboot crontab line (BusyBox crond does not support it): boot run via
#      /etc/rc.local + WAN hotplug + cron every 2 min. Old @reboot line removed.
#   3. Clock sync retried every attempt until sane (v2 skipped it if WAN was
#      not ready on attempt 1), two NTP IPs, host-routed via WAN.
#   4. Stale lock breaking (v2 lock could wedge cron forever after a kill).
#   5. handshake age guard: negative age (clock stepped back) is NOT fresh.
#   6. Data proof by RX delta during the check, not absolute rx>0.
#   7. Pinned endpoint IP trusted first; hostname re-resolve only as last resort.
IFACE="${KBKO_AWG_IFACE:-awg}"
MAX_AGE="${KBKO_AWG_MAX_AGE:-180}"
LOCK=/tmp/kbko-awg-watchdog.lock
CACHE_IP=/etc/kbko-awg-endpoint-ip
CACHE_HOST=/etc/kbko-awg-endpoint-host
DNS_IP=1.1.1.1
NTP_IPS="162.159.200.1 216.239.35.0"
FAIL_COUNT=/etc/kbko-awg-fail-count
LAST_REBOOT=/etc/kbko-awg-last-reboot

log() { logger -t kbko-awg-watchdog "$*" 2>/dev/null; echo "[kbko-awg-watchdog] $*"; }
is_ip() { case "$1" in ''|*[!0-9.]*) return 1;; *.*.*.*) return 0;; *) return 1;; esac; }

# lock with stale breaking: a killed run must not wedge cron forever
if ! mkdir "$LOCK" 2>/dev/null; then
	now=$(date +%s); mtime=$(date -r "$LOCK" +%s 2>/dev/null || echo 0)
	if [ $((now - mtime)) -gt 1800 ]; then
		rmdir "$LOCK" 2>/dev/null; mkdir "$LOCK" 2>/dev/null || exit 0
	else
		exit 0
	fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

uci -q get "network.$IFACE.proto" >/dev/null 2>&1 || exit 0
TOOL=""
command -v awg >/dev/null 2>&1 && TOOL=awg
[ -z "$TOOL" ] && command -v wg >/dev/null 2>&1 && TOOL=wg
[ -n "$TOOL" ] || { log "no awg/wg tool"; exit 0; }

self_install() {
	mkdir -p /etc/crontabs /etc/hotplug.d/iface
	touch /etc/crontabs/root
	# BusyBox crond has no @reboot: remove the dead v2 line
	if grep -q '@reboot.*kbko-awg-watchdog' /etc/crontabs/root 2>/dev/null; then
		sed -i '/@reboot.*kbko-awg-watchdog/d' /etc/crontabs/root
	fi
	grep -q 'kbko-awg-watchdog' /etc/crontabs/root 2>/dev/null || \
		echo '*/2 * * * * /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root
	# boot run via rc.local (insert before exit 0)
	touch /etc/rc.local
	if ! grep -q 'kbko-awg-watchdog' /etc/rc.local 2>/dev/null; then
		sed -i '/^exit 0/d' /etc/rc.local
		echo '( sleep 45; /usr/sbin/kbko-awg-watchdog ) >/dev/null 2>&1 &' >> /etc/rc.local
		echo 'exit 0' >> /etc/rc.local
	fi
	if [ ! -f /etc/hotplug.d/iface/98-kbko-awg-recover ]; then
		cat > /etc/hotplug.d/iface/98-kbko-awg-recover <<'HOT'
#!/bin/sh
case "$INTERFACE" in wan) ;; *) exit 0;; esac
case "$ACTION" in ifup|ifupdate) ;; *) exit 0;; esac
( sleep 5; /usr/sbin/kbko-awg-watchdog ) >/dev/null 2>&1 &
HOT
		chmod 755 /etc/hotplug.d/iface/98-kbko-awg-recover
	fi
	# procd respawn loop: recovery must not depend on crond alone (v4)
	if [ ! -f /etc/init.d/kbko-awg-watchdog ]; then
		cat > /etc/init.d/kbko-awg-watchdog <<'INIT'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
	procd_open_instance
	procd_set_param command /bin/sh -c 'while true; do /usr/sbin/kbko-awg-watchdog; sleep 120; done'
	procd_set_param respawn 3600 5 0
	procd_close_instance
}
INIT
		chmod 755 /etc/init.d/kbko-awg-watchdog
		/etc/init.d/kbko-awg-watchdog enable >/dev/null 2>&1 || true
		/etc/init.d/kbko-awg-watchdog start >/dev/null 2>&1 || true
	fi
	[ -e /etc/rc.d/S99kbko-awg-watchdog ] || \
		/etc/init.d/kbko-awg-watchdog enable >/dev/null 2>&1 || true
	for f in /usr/sbin/kbko-awg-watchdog /etc/crontabs/root /etc/rc.local \
		/etc/hotplug.d/iface/98-kbko-awg-recover \
		/etc/init.d/kbko-awg-watchdog "$LAST_REBOOT" "$FAIL_COUNT" \
		"$CACHE_IP" "$CACHE_HOST"; do
		grep -qx "$f" /etc/sysupgrade.conf 2>/dev/null || echo "$f" >> /etc/sysupgrade.conf
	done
	/etc/init.d/cron enable >/dev/null 2>&1 || true
	/etc/init.d/cron start >/dev/null 2>&1 || true
}
self_install

latest_handshake() {
	latest=0
	for ts in $($TOOL show "$IFACE" latest-handshakes 2>/dev/null | awk '{print $2}'); do
		case "$ts" in ''|*[!0-9]*) continue;; esac
		[ "$ts" -gt "$latest" ] && latest=$ts
	done
	echo "$latest"
}
handshake_fresh() {
	latest=$(latest_handshake); now=$(date +%s); age=$((now - latest))
	[ "$latest" -gt 0 ] && [ "$age" -ge 0 ] && [ "$age" -le "$MAX_AGE" ]
}
rx_bytes() { $TOOL show "$IFACE" transfer 2>/dev/null | awk '{s+=$3} END{print s+0}'; }
clock_sane() { [ "$(date +%Y)" -ge 2026 ] 2>/dev/null; }

if handshake_fresh && clock_sane; then
	for p in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)=amneziawg_${IFACE}\$/\1/p"); do
		h=$(uci -q get "network.$p.endpoint_host" || true)
		is_ip "$h" && echo "$h" > "$CACHE_IP"
	done
	rm -f "$FAIL_COUNT"
	exit 0
fi

wan_gw=""; wan_dev=""
get_wan() {
	wan_gw=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null | head -1)
	wan_dev=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null | head -1)
	if [ -z "$wan_gw" ] || [ -z "$wan_dev" ]; then
		line=$(ip route show default 2>/dev/null | grep -v "dev $IFACE" | head -1)
		wan_gw=$(echo "$line" | sed -n 's/.*via \([0-9.]*\).*/\1/p')
		wan_dev=$(echo "$line" | sed -n 's/.*dev \([^ ]*\).*/\1/p')
	fi
	[ -n "$wan_gw" ] && [ -n "$wan_dev" ]
}
host_route() {
	is_ip "$1" && [ -n "$wan_gw" ] && [ -n "$wan_dev" ] && \
		ip route replace "$1/32" via "$wan_gw" dev "$wan_dev" 2>/dev/null
}

# v4: prove the WAN itself works, not just that a lease exists. After the
# upstream ZTE dies for hours, the Archer can keep a stale lease/gateway and
# awg packets never leave the house (0 UDP seen at SG, 2027-01-01).
wan_internet_ok() {
	get_wan || return 1
	ip -4 addr show dev "$wan_dev" 2>/dev/null | grep -q 'inet ' || return 1
	host_route 1.1.1.1; host_route 8.8.8.8
	ping -I "$wan_dev" -c 2 -W 2 1.1.1.1 >/dev/null 2>&1 && return 0
	ping -I "$wan_dev" -c 2 -W 2 8.8.8.8 >/dev/null 2>&1 && return 0
	# gateway answering means the upstream link is alive even if ICMP out is filtered
	ping -I "$wan_dev" -c 2 -W 2 "$wan_gw" >/dev/null 2>&1 && return 0
	return 1
}
renew_wan() { # $1=hard(0/1)
	if [ "$1" = 1 ]; then
		log "WAN dead after renew, restarting network service"
		/etc/init.d/network restart >/dev/null 2>&1 || true
	else
		log "WAN unhealthy (stale lease/gateway?), renewing WAN DHCP"
		get_wan && ip neigh flush dev "$wan_dev" >/dev/null 2>&1 || true
		ifdown wan >/dev/null 2>&1 || true
		sleep 3
		ifup wan >/dev/null 2>&1 || true
	fi
	# wait for address + gateway, up to ~60s
	i=0
	while [ "$i" -lt 12 ]; do
		sleep 5; i=$((i+1))
		wan_internet_ok && { log "WAN healthy after renew (gw $wan_gw dev $wan_dev)"; return 0; }
	done
	log "WAN still unhealthy after renew"
	return 1
}

sync_time() {
	clock_sane && return 0
	for ip in $NTP_IPS; do
		host_route "$ip"
		if command -v timeout >/dev/null 2>&1; then
			timeout 12 ntpd -n -q -p "$ip" >/dev/null 2>&1 || true
		else
			ntpd -n -q -p "$ip" >/dev/null 2>&1 || true
		fi
		clock_sane && break
	done
	log "clock now $(date '+%F %T')"
}

resolve_host() {
	host_route "$DNS_IP"
	nslookup "$1" "$DNS_IP" 2>/dev/null | awk '/^Address: /{a=$2} END{print a}'
}

peer_list() {
	uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)=amneziawg_${IFACE}\$/\1/p"
}

# endpoint IP: pinned UCI IP first, cache second, DNS last resort (attempt>=5)
endpoint_ip() { # $1=attempt
	for p in $(peer_list); do
		h=$(uci -q get "network.$p.endpoint_host" || true)
		if is_ip "$h"; then echo "$h"; return 0; fi
		[ -n "$h" ] && echo "$h" > "$CACHE_HOST"
	done
	c=$(cat "$CACHE_IP" 2>/dev/null || true)
	if is_ip "$c" && [ "$1" -lt 5 ]; then echo "$c"; return 0; fi
	saved=$(cat "$CACHE_HOST" 2>/dev/null || true)
	if [ -n "$saved" ] && ! is_ip "$saved"; then
		new=$(resolve_host "$saved")
		if is_ip "$new"; then echo "$new" > "$CACHE_IP"; echo "$new"; return 0; fi
	fi
	is_ip "$c" && echo "$c"
}

restart_iface() { # $1=rotate_port(0/1)
	ep=$(cat "$CACHE_IP" 2>/dev/null || true)
	if [ "$1" = 1 ]; then
		port=$((40000 + $(date +%s) % 20000))
		uci set "network.$IFACE.listen_port=$port"
		uci commit network
		log "rotated listen_port=$port (fresh NAT mapping)"
	fi
	log "restarting $IFACE (new socket, endpoint pinned IP)"
	ifdown "$IFACE" >/dev/null 2>&1 || true
	sleep 3
	# v4: drop any stale host-route/conntrack for the endpoint, re-add via
	# the CURRENT gateway (old gateway after upstream reboot = blackhole)
	is_ip "$ep" && ip route del "$ep/32" >/dev/null 2>&1 || true
	if is_ip "$ep" && command -v conntrack >/dev/null 2>&1; then
		conntrack -D -p udp -d "$ep" >/dev/null 2>&1 || true
	fi
	get_wan && host_route "$ep"
	ifup "$IFACE" >/dev/null 2>&1 || true
	sleep 2
	get_wan && host_route "$ep"
}

# v4: fix the WAN first - restarting awg into a dead WAN never recovers.
# This is the step a manual Archer reboot was silently doing (fresh DHCP).
if ! wan_internet_ok; then
	renew_wan 0 || renew_wan 1 || true
fi

attempt=1
while [ "$attempt" -le 6 ]; do
	touch "$LOCK" 2>/dev/null || true
	if ! get_wan; then
		log "attempt $attempt: WAN not ready yet, waiting"
		sleep 20; attempt=$((attempt+1)); continue
	fi
	# upstream may have come back mid-run with a new gateway: re-prove WAN
	if [ "$attempt" = 3 ] && ! wan_internet_ok; then
		renew_wan 0 || true
	fi
	log "attempt $attempt: WAN gw $wan_gw dev $wan_dev"
	sync_time

	ep_ip=$(endpoint_ip "$attempt")
	if is_ip "$ep_ip"; then
		echo "$ep_ip" > "$CACHE_IP"
		# pin in UCI so netifd ifup never needs DNS
		for p in $(peer_list); do
			h=$(uci -q get "network.$p.endpoint_host" || true)
			if [ "$h" != "$ep_ip" ]; then
				[ -n "$h" ] && ! is_ip "$h" && echo "$h" > "$CACHE_HOST"
				uci set "network.$p.endpoint_host=$ep_ip"
				uci commit network
				log "pinned endpoint_host=$ep_ip"
			fi
		done
		host_route "$ep_ip"
	else
		log "no endpoint IP available"
	fi

	if [ "$attempt" = 1 ] && ip link show "$IFACE" >/dev/null 2>&1 && is_ip "$ep_ip"; then
		# gentle first: in-place endpoint set, keep session if it was just stale
		for p in $(peer_list); do
			port=$(uci -q get "network.$p.endpoint_port" || true)
			pub=$(uci -q get "network.$p.public_key" || true)
			[ -n "$port" ] && [ -n "$pub" ] && \
				$TOOL set "$IFACE" peer "$pub" endpoint "$ep_ip:$port" \
					persistent-keepalive 25 2>/dev/null || true
		done
	elif [ "$attempt" -ge 3 ]; then
		restart_iface 1
	else
		# KEY v3 escalation: full restart breaks stale NAT/conntrack mapping
		restart_iface 0
	fi

	rx_before=$(rx_bytes)
	sleep 12
	if handshake_fresh; then
		srv=$(ip -4 addr show dev "$IFACE" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1 | sed 's/\.[0-9]*$/.1/')
		rx_after=$(rx_bytes)
		if { [ -n "$srv" ] && ping -c 2 -W 2 "$srv" >/dev/null 2>&1; } || \
		   [ "$rx_after" -gt "$rx_before" ]; then
			ip route show default 2>/dev/null | grep -q "dev $IFACE" || \
				ip route replace default dev "$IFACE" 2>/dev/null || true
			log "$IFACE recovered attempt $attempt: handshake fresh + data (rx $rx_before->$rx_after)"
			rm -f "$FAIL_COUNT"
			exit 0
		fi
		log "handshake fresh but no data yet, retrying"
	else
		log "still no fresh handshake (attempt $attempt)"
	fi
	attempt=$((attempt+1))
	sleep 8
done
log "$IFACE not recovered after 6 attempts (WAN/line/server down?)"

# v4 last resort = his manual fix, automated with hard guards:
# WAN internet proven OK + VPN dead 3 runs in a row + uptime > 15 min +
# no auto-reboot in the last 3 h -> reboot once. Never reboot when the
# WAN/line itself is down (reboot cannot fix a dead line, only loop).
fails=$(cat "$FAIL_COUNT" 2>/dev/null || echo 0)
case "$fails" in ''|*[!0-9]*) fails=0;; esac
# only count failures where the WAN itself is proven OK: a dead line must not
# pre-arm an auto-reboot for the moment it comes back
if wan_internet_ok; then fails=$((fails+1)); echo "$fails" > "$FAIL_COUNT"; fi
uptime_s=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
last_reboot=$(cat "$LAST_REBOOT" 2>/dev/null || echo 0)
case "$last_reboot" in ''|*[!0-9]*) last_reboot=0;; esac
now=$(date +%s)
if [ "$fails" -ge 3 ] && [ "$uptime_s" -gt 900 ] && clock_sane && \
   [ $((now - last_reboot)) -gt 10800 ] && wan_internet_ok; then
	log "WAN ok but VPN dead $fails runs: auto-reboot (manual-reboot fix, 3h guard)"
	echo "$now" > "$LAST_REBOOT"
	rm -f "$FAIL_COUNT"
	sync
	reboot
fi
exit 1
