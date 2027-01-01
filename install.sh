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
#   - awg watchdog v4: WAN health/renew, endpoint IP pinning, WAN host-route, NTP sync,
#     cron 2min + rc.local boot run + WAN hotplug, stale-NAT escalation
#     ifdown/ifup + listen_port rotation (power-restore proof)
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
uci set system.ntp=timeserver
uci set system.ntp.enabled='1'
uci -q del system.ntp.server || true
uci add_list system.ntp.server='162.159.200.1'
uci add_list system.ntp.server='216.239.35.0'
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
	ep_host="${ep%:*}"
	case "$ep_host" in
		*[!0-9.]*)
			echo "$ep_host" > /etc/kbko-awg-endpoint-host
			ep_ip=$(nslookup "$ep_host" 1.1.1.1 2>/dev/null | awk '/^Address: /{a=$2} END{print a}')
			case "$ep_ip" in *[!0-9.]*|'') ep_ip="$ep_host";; *) echo "$ep_ip" > /etc/kbko-awg-endpoint-ip;; esac
			uci set "network.$peer.endpoint_host=$ep_ip"
			say "endpoint $ep_host pinned to $ep_ip"
			;;
		*) echo "$ep_host" > /etc/kbko-awg-endpoint-ip
		   uci set "network.$peer.endpoint_host=$ep_host";;
	esac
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
WATCHDOG
chmod 755 /usr/sbin/kbko-awg-watchdog
mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -q kbko-awg-watchdog /etc/crontabs/root || \
	echo '*/2 * * * * /usr/sbin/kbko-awg-watchdog' >> /etc/crontabs/root
# BusyBox crond has no @reboot (v2 dead line): remove it, boot run via rc.local
sed -i '/@reboot.*kbko-awg-watchdog/d' /etc/crontabs/root
touch /etc/rc.local
if ! grep -q 'kbko-awg-watchdog' /etc/rc.local 2>/dev/null; then
	sed -i '/^exit 0/d' /etc/rc.local
	echo '( sleep 45; /usr/sbin/kbko-awg-watchdog ) >/dev/null 2>&1 &' >> /etc/rc.local
	echo 'exit 0' >> /etc/rc.local
fi
/etc/init.d/cron enable >/dev/null 2>&1 || true
/etc/init.d/cron restart >/dev/null 2>&1 || true
for f in /usr/sbin/kbko-awg-watchdog /etc/crontabs/root /etc/rc.local \
	/etc/hotplug.d/iface/98-kbko-awg-recover /etc/init.d/kbko-awg-watchdog \
	/etc/kbko-awg-last-reboot /etc/kbko-awg-fail-count /etc/kbko-awg-endpoint-ip \
	/etc/kbko-awg-endpoint-host; do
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
