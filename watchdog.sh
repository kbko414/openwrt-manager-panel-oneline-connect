#!/bin/sh
# KBKO AmneziaWG watchdog v2 - boot/power-restore resilient.
# Run by cron every 2 min, @reboot, and WAN hotplug.
#
# Why v1 failed after every power cut:
#  1. Router boots faster than the ZTE ONT. awg starts before WAN DHCP,
#     endpoint hostname (awg-sg.kxant.org) cannot resolve, netifd gives up.
#  2. Default route points into the dead tunnel, so DNS/NTP/handshake
#     packets themselves get blackholed (no endpoint host-route via WAN).
#  3. Archer C6 has no RTC: clock resets at power loss, WireGuard replay
#     protection silently rejects handshakes with old timestamps.
# v2 fixes: endpoint pinned to IP in UCI (no DNS needed to bring tunnel up),
# cached endpoint IP/hostname in /etc, endpoint /32 host-route via WAN,
# NTP time sync via WAN before handshake, WAN-ready wait with retries,
# endpoint set in-place (no ifdown/ifup DNS re-resolve), self-installs
# cron + hotplug so one download+run is the whole fix.
#
# Install / fix now (router SSH, one line):
#   wget -qO /usr/sbin/kbko-awg-watchdog https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/watchdog.sh && chmod +x /usr/sbin/kbko-awg-watchdog && /usr/sbin/kbko-awg-watchdog; echo done
IFACE="${KBKO_AWG_IFACE:-awg}"
MAX_AGE="${KBKO_AWG_MAX_AGE:-180}"
LOCK=/tmp/kbko-awg-watchdog.lock
CACHE_IP=/etc/kbko-awg-endpoint-ip
CACHE_HOST=/etc/kbko-awg-endpoint-host
DNS_IP=1.1.1.1
NTP_IP=162.159.200.1

log() { logger -t kbko-awg-watchdog "$*" 2>/dev/null; echo "[kbko-awg-watchdog] $*"; }
is_ip() { case "$1" in ''|*[!0-9.]*) return 1;; *.*.*.*) return 0;; *) return 1;; esac; }

mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

uci -q get "network.$IFACE.proto" >/dev/null 2>&1 || exit 0
TOOL=""
command -v awg >/dev/null 2>&1 && TOOL=awg
[ -z "$TOOL" ] && command -v wg >/dev/null 2>&1 && TOOL=wg
[ -n "$TOOL" ] || { log "no awg/wg tool"; exit 0; }

# ---------- self-install: cron, @reboot, hotplug, sysupgrade ----------
self_install() {
	mkdir -p /etc/crontabs /etc/hotplug.d/iface
	touch /etc/crontabs/root
	grep -q 'kbko-awg-watchdog' /etc/crontabs/root 2>/dev/null || \
		echo '*/2 * * * * /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root
	grep -q '@reboot.*kbko-awg-watchdog' /etc/crontabs/root 2>/dev/null || \
		echo '@reboot sleep 45; /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root
	if [ ! -f /etc/hotplug.d/iface/98-kbko-awg-recover ]; then
		cat > /etc/hotplug.d/iface/98-kbko-awg-recover <<'HOT'
#!/bin/sh
# WAN just came up (boot/power restore): recover awg now, don't wait for cron.
case "$INTERFACE" in wan) ;; *) exit 0;; esac
case "$ACTION" in ifup|ifupdate) ;; *) exit 0;; esac
( sleep 5; /usr/sbin/kbko-awg-watchdog ) >/dev/null 2>&1 &
HOT
		chmod 755 /etc/hotplug.d/iface/98-kbko-awg-recover
	fi
	for f in /usr/sbin/kbko-awg-watchdog /etc/crontabs/root \
		/etc/hotplug.d/iface/98-kbko-awg-recover "$CACHE_IP" "$CACHE_HOST"; do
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
	latest=$(latest_handshake); now=$(date +%s)
	[ "$latest" -gt 0 ] && [ $((now - latest)) -le "$MAX_AGE" ]
}
rx_bytes() { $TOOL show "$IFACE" transfer 2>/dev/null | awk '{s+=$3} END{print s+0}'; }

if handshake_fresh; then
	# healthy: keep cache warm so a later power cut can recover offline
	for p in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)=amneziawg_${IFACE}\$/\1/p"); do
		h=$(uci -q get "network.$p.endpoint_host" || true)
		is_ip "$h" && echo "$h" > "$CACHE_IP"
	done
	exit 0
fi

# ---------- WAN gateway/device (must bypass the dead tunnel) ----------
wan_gw=""; wan_dev=""
get_wan() {
	wan_gw=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null | head -1)
	wan_dev=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null | head -1)
	if [ -z "$wan_gw" ] || [ -z "$wan_dev" ]; then
		# fallback: main-table default NOT via awg
		line=$(ip route show default 2>/dev/null | grep -v "dev $IFACE" | head -1)
		wan_gw=$(echo "$line" | sed -n 's/.*via \([0-9.]*\).*/\1/p')
		wan_dev=$(echo "$line" | sed -n 's/.*dev \([^ ]*\).*/\1/p')
	fi
	[ -n "$wan_gw" ] && [ -n "$wan_dev" ]
}
host_route() { # host_route <ip> : force via WAN, never into tunnel
	is_ip "$1" && [ -n "$wan_gw" ] && [ -n "$wan_dev" ] && \
		ip route replace "$1/32" via "$wan_gw" dev "$wan_dev" 2>/dev/null
}

sync_time() {
	# No RTC: wrong clock = WireGuard replay-reject. Sync via WAN by IP.
	host_route "$NTP_IP"
	if command -v timeout >/dev/null 2>&1; then
		timeout 15 ntpd -n -q -p "$NTP_IP" >/dev/null 2>&1 || true
	else
		ntpd -n -q -p "$NTP_IP" >/dev/null 2>&1 || true
	fi
	log "clock now $(date '+%F %T')"
}

resolve_host() { # resolve_host <hostname> -> ip or empty (via WAN DNS)
	host_route "$DNS_IP"
	nslookup "$1" "$DNS_IP" 2>/dev/null | awk '/^Address: /{a=$2} END{print a}'
}

# ---------- recovery attempts ----------
attempt=1
while [ "$attempt" -le 6 ]; do
	if ! get_wan; then
		log "attempt $attempt: WAN not ready yet, waiting"
		sleep 20; attempt=$((attempt+1)); continue
	fi
	log "attempt $attempt: WAN gw $wan_gw dev $wan_dev"
	[ "$attempt" = 1 ] && sync_time

	need_ifup=0
	ip link show "$IFACE" >/dev/null 2>&1 || need_ifup=1

	for p in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)=amneziawg_${IFACE}\$/\1/p"); do
		host=$(uci -q get "network.$p.endpoint_host" || true)
		port=$(uci -q get "network.$p.endpoint_port" || true)
		pub=$(uci -q get "network.$p.public_key" || true)
		[ -n "$port" ] && [ -n "$pub" ] || continue
		ep_ip=""
		if is_ip "$host"; then
			ep_ip="$host"; echo "$host" > "$CACHE_IP"
			# re-resolve saved hostname in case server IP moved
			saved_host=$(cat "$CACHE_HOST" 2>/dev/null || true)
			if [ -n "$saved_host" ] && ! is_ip "$saved_host"; then
				new_ip=$(resolve_host "$saved_host")
				if is_ip "$new_ip" && [ "$new_ip" != "$ep_ip" ]; then
					log "endpoint $saved_host moved $ep_ip -> $new_ip"
					ep_ip="$new_ip"; echo "$ep_ip" > "$CACHE_IP"
				fi
			fi
		else
			[ -n "$host" ] && echo "$host" > "$CACHE_HOST"
			ep_ip=$(resolve_host "$host")
			if is_ip "$ep_ip"; then
				echo "$ep_ip" > "$CACHE_IP"
			else
				ep_ip=$(cat "$CACHE_IP" 2>/dev/null || true)
				log "endpoint $host unresolved, using cached IP $ep_ip"
			fi
			# pin IP in UCI: netifd ifup must never need DNS again
			if is_ip "$ep_ip"; then
				uci set "network.$p.endpoint_host=$ep_ip"
				uci commit network
				log "pinned endpoint_host=$ep_ip (hostname saved in $CACHE_HOST)"
			fi
		fi
		is_ip "$ep_ip" || { log "no endpoint IP available"; need_ifup=1; continue; }
		host_route "$ep_ip"
		if [ "$need_ifup" = 0 ]; then
			$TOOL set "$IFACE" peer "$pub" endpoint "$ep_ip:$port" \
				persistent-keepalive 25 2>/dev/null || need_ifup=1
		fi
	done

	if [ "$need_ifup" = 1 ]; then
		log "restarting $IFACE (endpoint already pinned to IP)"
		ifdown "$IFACE" >/dev/null 2>&1 || true
		sleep 2
		get_wan && host_route "$(cat "$CACHE_IP" 2>/dev/null || true)"
		ifup "$IFACE" >/dev/null 2>&1 || true
	fi

	sleep 12
	if handshake_fresh; then
		# handshake alone is not proof: require data or server ping
		srv=$(ip -4 addr show dev "$IFACE" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -1 | sed 's/\.[0-9]*$/.1/')
		if { [ -n "$srv" ] && ping -c 2 -W 2 "$srv" >/dev/null 2>&1; } || [ "$(rx_bytes)" -gt 0 ]; then
			ip route show default 2>/dev/null | grep -q "dev $IFACE" || \
				ip route replace default dev "$IFACE" 2>/dev/null || true
			log "$IFACE recovered: handshake fresh + data flowing (rx $(rx_bytes))"
			exit 0
		fi
		log "handshake fresh but no data yet, retrying"
	else
		log "still no fresh handshake"
	fi
	attempt=$((attempt+1))
	sleep 15
done
log "$IFACE not recovered after 6 attempts (WAN/line/server down?)"
exit 1
