#!/bin/sh
# KBKO OpenWrt FULL one-line setup
#   wget -qO- https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/install.sh | sh
#
# Does everything in one run (safe to re-run, idempotent):
#   - hostname + Myanmar timezone
#   - LAN 192.168.2.1/24, WAN DHCP (ZTE dials itself, no PPPoE)
#   - AmneziaWG packages (if missing) + VPN interface "awg" from a pasted .conf
#     (paste nothing to keep the existing VPN), persistent_keepalive=25, MTU 1280
#   - firewall zone vpn + lan->vpn forwarding, software flow offloading
#   - WiFi "win room" (VPN) + "win gaming" (direct Myanmar line, policy routing)
#   - panel link: SSH public key + firewall rule kbko-panel-ssh
#   - awg watchdog: cron every 2 min, restart tunnel if handshake > 180s
#   - optional SQM 13.5/13.5 Mbps (off by default; conflicts with flow offloading)
# Secrets (VPN private key, WiFi passwords) are typed/pasted at run time only.
# Nothing secret is stored in this script or on GitHub.
set -eu

PANEL_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICuR2BfqeP0C+VTYOJPBHFPIkbCakiBNZWry8ucdgjW kbko-router-panel'
AWG_MIRROR='https://player.kxant.net/awg'
AWG_MIRROR_HTTP='http://player.kxant.net/awg'
LAN_IP='192.168.2.1'
GAME_IP='192.168.3.1'
STAMP=$(date +%Y%m%d-%H%M%S)

say() { echo "[kbko] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

[ -f /etc/openwrt_release ] || die "not an OpenWrt router. Nothing changed."
command -v uci >/dev/null 2>&1 || die "uci not found. Nothing changed."
. /etc/openwrt_release
say "OpenWrt $DISTRIB_RELEASE ($DISTRIB_TARGET)"

# ---------- prompts (read from terminal even when piped) ----------
ask() { # ask "prompt" "default" -> REPLY
	printf '%s [%s]: ' "$1" "$2" > /dev/tty
	IFS= read -r REPLY < /dev/tty || REPLY=""
	[ -n "$REPLY" ] || REPLY="$2"
}
ask_pass() { # ask_pass "prompt" -> REPLY (blank = keep existing)
	printf '%s (blank = keep existing): ' "$1" > /dev/tty
	stty -echo < /dev/tty 2>/dev/null || true
	IFS= read -r REPLY < /dev/tty || REPLY=""
	stty echo < /dev/tty 2>/dev/null || true
	echo "" > /dev/tty
}

ask "WiFi name (VPN)" "win room"; WIFI_SSID="$REPLY"
ask_pass "WiFi password"; WIFI_KEY="$REPLY"
ask "Gaming WiFi name (direct, no VPN)" "win gaming"; GAME_SSID="$REPLY"
ask_pass "Gaming WiFi password"; GAME_KEY="$REPLY"
ask "Gaming WiFi band 2g/5g/both" "2g"; GAME_BAND="$REPLY"
case "$GAME_BAND" in 2g|5g|both) ;; *) GAME_BAND="2g";; esac
ask "Enable SQM 13.5Mbps? y/N" "n"; SQM_YN="$REPLY"

echo "" > /dev/tty
echo "Paste the AmneziaWG .conf now, then press Ctrl-D." > /dev/tty
echo "(Just press Ctrl-D alone to keep the existing VPN config.)" > /dev/tty
CONF_FILE=/tmp/kbko-awg.conf
: > "$CONF_FILE"; chmod 600 "$CONF_FILE"
cat > "$CONF_FILE" < /dev/tty || true

getp() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF_FILE" | head -1 | sed 's/[[:space:]]*$//'; }
HAVE_CONF=0
if [ -s "$CONF_FILE" ] && [ -n "$(getp PrivateKey)" ]; then HAVE_CONF=1; fi
if [ "$HAVE_CONF" = 0 ] && ! uci -q get network.awg.proto >/dev/null 2>&1; then
	rm -f "$CONF_FILE"
	die "no VPN config pasted and no existing awg interface. Nothing changed."
fi

# ---------- AmneziaWG packages ----------
if [ ! -f /lib/netifd/proto/amneziawg.sh ]; then
	say "AmneziaWG package missing, installing..."
	case "$DISTRIB_RELEASE:$DISTRIB_TARGET" in
		25.12.5:ath79/generic) ;;
		*) rm -f "$CONF_FILE"; die "no package mirror for $DISTRIB_RELEASE $DISTRIB_TARGET (only 25.12.5 ath79/generic). Install amneziawg packages first.";;
	esac
	mkdir -p /tmp/kbko-awg-pkg
	for f in amneziawg-tools-3.1.20260812-r1.apk \
		kmod-amneziawg-6.12.94.3.1.20260906-r1.apk \
		luci-proto-amneziawg-3.1.0-r1.apk; do
		wget -qO "/tmp/kbko-awg-pkg/$f" "$AWG_MIRROR/$f" 2>/dev/null || \
		wget -qO "/tmp/kbko-awg-pkg/$f" "$AWG_MIRROR_HTTP/$f" || \
			{ rm -f "$CONF_FILE"; die "cannot download $f from mirror. Check router internet, then re-run."; }
	done
	apk add --allow-untrusted /tmp/kbko-awg-pkg/*.apk || \
		{ rm -f "$CONF_FILE"; die "apk install failed. Nothing else changed."; }
	say "AmneziaWG packages installed"
else
	say "AmneziaWG package already installed"
fi

# ---------- backups ----------
mkdir -p "/etc/kbko-backup-$STAMP"
for c in network firewall wireless dhcp system; do
	[ -f "/etc/config/$c" ] && cp "/etc/config/$c" "/etc/kbko-backup-$STAMP/$c"
done
say "config backup: /etc/kbko-backup-$STAMP"

# ---------- system ----------
uci set system.@system[0].hostname='KBKO-Router'
uci set system.@system[0].timezone='MMT-6:30'
uci set system.@system[0].zonename='Asia/Yangon'
uci commit system

# ---------- LAN / WAN ----------
OLD_LAN=$(uci -q get network.lan.ipaddr || echo "")
uci set network.lan.proto='static'
uci set network.lan.ipaddr="$LAN_IP/24"
uci -q del network.lan.netmask || true
uci set network.wan.proto='dhcp'
uci set network.wan.defaultroute='1'
uci commit network
uci set dhcp.lan.interface='lan'
uci set dhcp.lan.start='100'
uci set dhcp.lan.limit='150'
uci set dhcp.lan.leasetime='12h'
uci commit dhcp
say "LAN $LAN_IP/24, WAN DHCP"

# ---------- VPN interface awg ----------
if [ "$HAVE_CONF" = 1 ]; then
	priv=$(getp PrivateKey); addr=$(getp Address); pub=$(getp PublicKey); ep=$(getp Endpoint)
	[ -n "$addr" ] && [ -n "$pub" ] && [ -n "$ep" ] || { rm -f "$CONF_FILE"; die "conf missing Address/PublicKey/Endpoint"; }
	for p in $(uci show network 2>/dev/null | sed -n 's/^network\.\([^.=]*\)=amneziawg_awg$/\1/p'); do
		uci -q del "network.$p" || true
	done
	uci set network.awg=interface
	uci set network.awg.proto='amneziawg'
	uci set network.awg.private_key="$priv"
	uci -q del network.awg.addresses || true
	for a in $(printf '%s' "$addr" | tr ',' ' '); do uci add_list network.awg.addresses="$a"; done
	uci -q del network.awg.dns || true
	dns=$(getp DNS)
	[ -n "$dns" ] && for d in $(printf '%s' "$dns" | tr ',' ' '); do uci add_list network.awg.dns="$d"; done
	uci set network.awg.mtu='1280'
	uci set network.awg.delegate='0'
	uci -q del network.awg.disabled || true
	for pair in Jc:awg_jc Jmin:awg_jmin Jmax:awg_jmax S1:awg_s1 S2:awg_s2 S3:awg_s3 S4:awg_s4 \
		H1:awg_h1 H2:awg_h2 H3:awg_h3 H4:awg_h4 I1:awg_i1 I2:awg_i2 I3:awg_i3 I4:awg_i4 I5:awg_i5 \
		HeaderProtectionKey:awg_header_protection_key ContentPaddingAddition:awg_content_padding_addition \
		RekeyAfterTime:awg_rekey_after_time RekeyTimeout:awg_rekey_timeout RejectAfterTime:awg_reject_after_time \
		KeepaliveTimeout:awg_keepalive_timeout MaxHandshakeAttempts:awg_max_handshake_attempts; do
		v=$(getp "${pair%%:*}"); [ -n "$v" ] && uci set "network.awg.${pair##*:}=$v"
	done
	for pair in RandomTrailers:awg_random_trailers DisableCookies:awg_disable_cookies; do
		v=$(getp "${pair%%:*}")
		case "$v" in on|true|1) uci set "network.awg.${pair##*:}=1";; off|false|0) uci set "network.awg.${pair##*:}=0";; esac
	done
	peer=$(uci add network amneziawg_awg)
	uci set "network.$peer.public_key=$pub"
	psk=$(getp PresharedKey); [ -n "$psk" ] && uci set "network.$peer.preshared_key=$psk"
	uci set "network.$peer.endpoint_host=${ep%:*}"
	uci set "network.$peer.endpoint_port=${ep##*:}"
	uci -q del "network.$peer.allowed_ips" || true
	allowed=$(getp AllowedIPs); [ -z "$allowed" ] && allowed="0.0.0.0/0"
	for a in $(printf '%s' "$allowed" | tr ',' ' '); do uci add_list "network.$peer.allowed_ips=$a"; done
	uci set "network.$peer.route_allowed_ips=1"
	ka=$(getp PersistentKeepalive); uci set "network.$peer.persistent_keepalive=${ka:-25}"
	say "VPN awg created from pasted conf (keepalive ${ka:-25}, MTU 1280)"
else
	# keep existing VPN, just make sure keepalive + MTU are right
	uci set network.awg.mtu='1280'
	uci -q del network.awg.disabled || true
	for p in $(uci show network 2>/dev/null | sed -n 's/^network\.\([^.=]*\)=amneziawg_awg$/\1/p'); do
		uci set "network.$p.persistent_keepalive=25"
		uci set "network.$p.route_allowed_ips=1"
	done
	say "existing VPN kept, keepalive=25 + MTU 1280 ensured"
fi
rm -f "$CONF_FILE"

# ---------- gaming network (direct) ----------
uci set network.game=interface
uci set network.game.proto='static'
uci set network.game.ipaddr="$GAME_IP/24"
uci -q del network.game.netmask || true
uci commit network
uci set dhcp.game=dhcp
uci set dhcp.game.interface='game'
uci set dhcp.game.start='100'
uci set dhcp.game.limit='150'
uci set dhcp.game.leasetime='12h'
uci -q del dhcp.game.dhcp_option || true
uci add_list dhcp.game.dhcp_option='6,1.1.1.1,8.8.8.8'
uci commit dhcp

# policy routing: game subnet -> WAN table 100 (direct, never via VPN)
mkdir -p /etc/hotplug.d/iface
cat > /etc/hotplug.d/iface/99-kbko-game-route <<'HOTPLUG'
#!/bin/sh
[ "$INTERFACE" = "wan" ] || exit 0
case "$ACTION" in ifup|ifupdate) ;; *) exit 0;; esac
gw=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null | head -1)
dev=$(ifstatus wan 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
[ -n "$gw" ] && [ -n "$dev" ] || exit 0
ip route replace default via "$gw" dev "$dev" table 100
ip rule del from 192.168.3.0/24 lookup 100 2>/dev/null
ip rule add from 192.168.3.0/24 lookup 100 priority 100
HOTPLUG
chmod 755 /etc/hotplug.d/iface/99-kbko-game-route
grep -qx '/etc/hotplug.d/iface/99-kbko-game-route' /etc/sysupgrade.conf 2>/dev/null || \
	echo '/etc/hotplug.d/iface/99-kbko-game-route' >> /etc/sysupgrade.conf
say "gaming network $GAME_IP/24 + direct policy routing"

# ---------- firewall ----------
zone_of() { # zone_of <name> -> section or empty
	for z in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
		if [ "$(uci -q get "firewall.$z.name" || true)" = "$1" ]; then echo "$z"; return 0; fi
	done
	return 0
}
ensure_fwd() { # ensure_fwd <src> <dest>
	for f in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=forwarding$/\1/p'); do
		if [ "$(uci -q get "firewall.$f.src" || true)" = "$1" ] && \
		   [ "$(uci -q get "firewall.$f.dest" || true)" = "$2" ]; then return; fi
	done
	f=$(uci add firewall forwarding)
	uci set "firewall.$f.src=$1"
	uci set "firewall.$f.dest=$2"
}

z=$(zone_of vpn); [ -n "$z" ] || z=$(uci add firewall zone)
uci set "firewall.$z.name=vpn"
uci set "firewall.$z.network=awg"
uci set "firewall.$z.input=REJECT"
uci set "firewall.$z.output=ACCEPT"
uci set "firewall.$z.forward=REJECT"
uci set "firewall.$z.masq=1"
uci set "firewall.$z.mtu_fix=1"

z=$(zone_of game); [ -n "$z" ] || z=$(uci add firewall zone)
uci set "firewall.$z.name=game"
uci set "firewall.$z.network=game"
uci set "firewall.$z.input=ACCEPT"
uci set "firewall.$z.output=ACCEPT"
uci set "firewall.$z.forward=REJECT"
uci set "firewall.$z.masq=1"
uci set "firewall.$z.mtu_fix=1"

ensure_fwd lan vpn
ensure_fwd lan wan
ensure_fwd game wan

# flow offloading (SQM overrides it below if chosen)
uci set firewall.@defaults[0].flow_offloading='1'
uci set firewall.@defaults[0].flow_offloading_hw='0'

# panel SSH rule (replace old copies)
for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=rule$/\1/p'); do
	[ "$(uci -q get "firewall.$s.name" || true)" = "kbko-panel-ssh" ] && uci delete "firewall.$s"
done
rule=$(uci add firewall rule)
uci set "firewall.$rule.name=kbko-panel-ssh"
uci set "firewall.$rule.src=vpn"
uci add_list "firewall.$rule.src_ip=172.17.0.1"
uci add_list "firewall.$rule.src_ip=10.10.0.1"
uci set "firewall.$rule.dest_port=22"
uci set "firewall.$rule.proto=tcp"
uci set "firewall.$rule.target=ACCEPT"
uci commit firewall
say "firewall: vpn zone, game zone, forwarding, flow offloading, panel rule"

# ---------- panel SSH key ----------
mkdir -p /etc/dropbear
touch /etc/dropbear/authorized_keys
grep -qxF "$PANEL_KEY" /etc/dropbear/authorized_keys || echo "$PANEL_KEY" >> /etc/dropbear/authorized_keys
chmod 600 /etc/dropbear/authorized_keys
say "panel SSH key present"

# ---------- WiFi ----------
radio2=""; radio5=""
for r in $(uci show wireless 2>/dev/null | sed -n 's/^wireless\.\([^.=]*\)=wifi-device$/\1/p'); do
	case "$(uci -q get "wireless.$r.band" || true)" in
		2g) radio2="$r";; 5g) radio5="$r";;
	esac
	uci set "wireless.$r.country=MM"
	uci -q del "wireless.$r.disabled" || true
done

# main WiFi: rename/rekey every existing lan AP iface; create if none
# blank password keeps existing key; an iface with NO key (open WiFi, e.g.
# factory 5GHz) inherits the key from another lan iface - never leave open.
if [ -z "$WIFI_KEY" ]; then
	for sec in $(uci show wireless 2>/dev/null | sed -n "s/^wireless\.\([^.=]*\)\.network='lan'$/\1/p"); do
		k=$(uci -q get "wireless.$sec.key" || true)
		[ -n "$k" ] && { WIFI_KEY="$k"; break; }
	done
fi
main_found=0
for sec in $(uci show wireless 2>/dev/null | sed -n "s/^wireless\.\([^.=]*\)\.network='lan'$/\1/p"); do
	main_found=1
	uci set "wireless.$sec.ssid=$WIFI_SSID"
	uci set "wireless.$sec.mode=ap"
	if [ -n "$WIFI_KEY" ]; then
		uci set "wireless.$sec.encryption=psk2"
		uci set "wireless.$sec.key=$WIFI_KEY"
	fi
	uci -q del "wireless.$sec.disabled" || true
done
if [ "$main_found" = 0 ]; then
	[ -n "$WIFI_KEY" ] || die "no existing WiFi and no password typed. Re-run with a password."
	for pair in "kbko_main:$radio2" "kbko_main5:$radio5"; do
		sec=${pair%%:*}; dev=${pair##*:}
		[ -n "$dev" ] || continue
		uci set "wireless.$sec=wifi-iface"
		uci set "wireless.$sec.device=$dev"
		uci set "wireless.$sec.mode=ap"
		uci set "wireless.$sec.network=lan"
		uci set "wireless.$sec.ssid=$WIFI_SSID"
		uci set "wireless.$sec.encryption=psk2"
		uci set "wireless.$sec.key=$WIFI_KEY"
	done
fi

# gaming WiFi: keep old key if blank, else main key
old_game_key=""
for sec in $(uci show wireless 2>/dev/null | sed -n "s/^wireless\.\([^.=]*\)\.network='game'$/\1/p"); do
	k=$(uci -q get "wireless.$sec.key" || true); [ -n "$k" ] && old_game_key="$k"
	uci -q del "wireless.$sec" || true
done
[ -n "$GAME_KEY" ] || GAME_KEY="$old_game_key"
[ -n "$GAME_KEY" ] || GAME_KEY="$WIFI_KEY"
[ -n "$GAME_KEY" ] || die "gaming WiFi needs a password (type one, or a main WiFi password)."

mk_game() { # mk_game <section> <device>
	[ -n "$2" ] || return 0
	uci set "wireless.$1=wifi-iface"
	uci set "wireless.$1.device=$2"
	uci set "wireless.$1.mode=ap"
	uci set "wireless.$1.network=game"
	uci set "wireless.$1.ssid=$GAME_SSID"
	uci set "wireless.$1.encryption=psk2"
	uci set "wireless.$1.key=$GAME_KEY"
}
case "$GAME_BAND" in
	2g) mk_game kbko_game "$radio2";;
	5g) mk_game kbko_game5 "$radio5";;
	both) mk_game kbko_game "$radio2"; mk_game kbko_game5 "$radio5";;
esac
uci commit wireless
say "WiFi '$WIFI_SSID' (VPN) + '$GAME_SSID' (direct, $GAME_BAND)"

# ---------- SQM (optional) ----------
case "$SQM_YN" in
	y|Y|yes)
		if [ ! -x /etc/init.d/sqm ]; then
			apk update >/dev/null 2>&1 && apk add sqm-scripts >/dev/null 2>&1 || \
				say "WARN: SQM install failed, skipping SQM"
		fi
		if [ -x /etc/init.d/sqm ]; then
			wandev=$(uci -q get network.wan.device || echo "eth0.2")
			uci set sqm.kbko=queue
			uci set sqm.kbko.interface="$wandev"
			uci set sqm.kbko.download='13500'
			uci set sqm.kbko.upload='13500'
			uci set sqm.kbko.qdisc='cake'
			uci set sqm.kbko.script='piece_of_cake.qos'
			uci set sqm.kbko.enabled='1'
			uci commit sqm
			uci set firewall.@defaults[0].flow_offloading='0'
			uci commit firewall
			/etc/init.d/sqm enable >/dev/null 2>&1 || true
			/etc/init.d/sqm restart >/dev/null 2>&1 || true
			say "SQM on 13.5/13.5 Mbps (flow offloading off)"
		fi
		;;
	*) say "SQM off (flow offloading on)";;
esac


# ---------- awg watchdog (auto-restart stale tunnel) ----------
cat > /usr/sbin/kbko-awg-watchdog <<'WATCHDOG'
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
WATCHDOG
chmod 755 /usr/sbin/kbko-awg-watchdog
mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -q kbko-awg-watchdog /etc/crontabs/root || \
	echo '*/2 * * * * /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root
/etc/init.d/cron enable >/dev/null 2>&1 || true
/etc/init.d/cron restart >/dev/null 2>&1 || true
for f in /usr/sbin/kbko-awg-watchdog /etc/crontabs/root; do
	grep -qx "$f" /etc/sysupgrade.conf 2>/dev/null || echo "$f" >> /etc/sysupgrade.conf
done
say "awg watchdog installed (cron every 2 min, restart if handshake > 180s)"

# ---------- apply ----------
INTERFACE=wan ACTION=ifup /etc/hotplug.d/iface/99-kbko-game-route || true
/etc/init.d/firewall reload >/dev/null 2>&1 || /etc/init.d/firewall restart >/dev/null 2>&1 || true
/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
ifup game >/dev/null 2>&1 || true
ifup awg >/dev/null 2>&1 || true
wifi reload >/dev/null 2>&1 || true

if [ "$OLD_LAN" != "$LAN_IP/24" ] && [ "$OLD_LAN" != "$LAN_IP" ]; then
	say "LAN address changed $OLD_LAN -> $LAN_IP"
	say "SSH will disconnect. Reconnect: ssh root@$LAN_IP"
	( sleep 2; /etc/init.d/network restart >/dev/null 2>&1; wifi reload >/dev/null 2>&1 ) &
else
	say "waiting for VPN tunnel..."
	sleep 5
	if ping -c 3 -W 2 10.10.0.1 >/dev/null 2>&1; then
		say "VPN tunnel UP (10.10.0.1 reachable)"
	else
		say "WARN: VPN tunnel not reachable yet. Check: awg show ; logread | grep -i awg"
	fi
fi

echo ""
echo "DONE. Panel: https://router.kxant.net"
echo "WiFi: $WIFI_SSID = VPN | $GAME_SSID = direct Myanmar line"
