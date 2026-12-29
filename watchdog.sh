#!/bin/sh
# KBKO AmneziaWG watchdog - run by cron every 2 minutes.
# If the awg tunnel handshake is older than 180s (or never happened),
# re-resolve the endpoint hostname and restart the awg interface.
# Install now (router SSH, one line):
#   wget -qO /usr/sbin/kbko-awg-watchdog https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/watchdog.sh && chmod +x /usr/sbin/kbko-awg-watchdog && { grep -q kbko-awg-watchdog /etc/crontabs/root 2>/dev/null || echo '*/2 * * * * /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root; } && /etc/init.d/cron enable && /etc/init.d/cron restart && /usr/sbin/kbko-awg-watchdog; echo watchdog-installed
IFACE="${KBKO_AWG_IFACE:-awg}"
MAX_AGE="${KBKO_AWG_MAX_AGE:-180}"
LOCK=/tmp/kbko-awg-watchdog.lock

log() { logger -t kbko-awg-watchdog "$*" 2>/dev/null; echo "[kbko-awg-watchdog] $*"; }

# one run at a time
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

# give the router time to boot / first handshake
up=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 9999)
[ "$up" -lt 180 ] && exit 0

# interface must exist in config; nothing to watch otherwise
uci -q get "network.$IFACE.proto" >/dev/null 2>&1 || exit 0

TOOL=""
command -v awg >/dev/null 2>&1 && TOOL=awg
[ -z "$TOOL" ] && command -v wg >/dev/null 2>&1 && TOOL=wg

now=$(date +%s)
latest=0
if [ -n "$TOOL" ]; then
	for ts in $($TOOL show "$IFACE" latest-handshakes 2>/dev/null | awk '{print $2}'); do
		case "$ts" in ''|*[!0-9]*) continue;; esac
		[ "$ts" -gt "$latest" ] && latest=$ts
	done
fi

if [ "$latest" -gt 0 ] && [ $((now - latest)) -le "$MAX_AGE" ]; then
	exit 0
fi

if [ "$latest" -eq 0 ]; then
	log "no handshake yet on $IFACE, restarting interface"
else
	log "handshake age $((now - latest))s > ${MAX_AGE}s on $IFACE, restarting interface"
fi

# re-resolve endpoint hostname (skip if endpoint is already an IP)
for p in $(uci show network 2>/dev/null | sed -n "s/^network\.\([^.=]*\)=amneziawg_${IFACE}\$/\1/p"); do
	host=$(uci -q get "network.$p.endpoint_host" || true)
	port=$(uci -q get "network.$p.endpoint_port" || true)
	pub=$(uci -q get "network.$p.public_key" || true)
	case "$host" in
		''|*[!0-9.]*) ;;
		*) continue ;; # plain IPv4, nothing to resolve
	esac
	ip=$(nslookup "$host" 1.1.1.1 2>/dev/null | awk '/^Address: /{a=$2} END{print a}')
	case "$ip" in
		''|*[!0-9.]*) log "endpoint $host did not resolve, restarting anyway" ;;
		*)
			log "endpoint $host resolved to $ip"
			# apply immediately if the device is up; ifup below re-resolves too
			[ -n "$TOOL" ] && [ -n "$pub" ] && [ -n "$port" ] && \
				$TOOL set "$IFACE" peer "$pub" endpoint "$ip:$port" 2>/dev/null || true
			;;
	esac
done

ifdown "$IFACE" >/dev/null 2>&1 || true
sleep 2
ifup "$IFACE" >/dev/null 2>&1 || true
sleep 5

latest=0
if [ -n "$TOOL" ]; then
	for ts in $($TOOL show "$IFACE" latest-handshakes 2>/dev/null | awk '{print $2}'); do
		case "$ts" in ''|*[!0-9]*) continue;; esac
		[ "$ts" -gt "$latest" ] && latest=$ts
	done
fi
now=$(date +%s)
if [ "$latest" -gt 0 ] && [ $((now - latest)) -le "$MAX_AGE" ]; then
	log "$IFACE recovered, handshake age $((now - latest))s"
else
	log "$IFACE still no fresh handshake after restart (server or line down?)"
fi
