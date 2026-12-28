#!/bin/sh
# KBKO OpenWrt one-line setup
# Links this router to the KBKO panel (https://router.kxant.net):
#   1. Adds the panel SSH public key to dropbear authorized_keys
#   2. Adds firewall rule "kbko-panel-ssh" (vpn zone -> router SSH, panel sources only)
# Safe to run again: existing key/rule are replaced, not duplicated.
# It does NOT flash firmware and does NOT touch WiFi, LAN, WAN or the VPN config.
set -eu

PANEL_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICuR2BfqeP0C+VTYOJPBHFPIkbCakiBNZWry8ucdgjW kbko-router-panel'
RULE_NAME='kbko-panel-ssh'

if [ ! -f /etc/openwrt_release ]; then
	echo "ERROR: this is not an OpenWrt router. Nothing changed." >&2
	exit 1
fi
command -v uci >/dev/null 2>&1 || { echo "ERROR: uci not found. Nothing changed." >&2; exit 1; }

# The panel reaches the router through the VPN tunnel, so the vpn firewall
# zone must exist first (created when the AmneziaWG interface was set up).
vpn_zone=""
for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
	if [ "$(uci -q get "firewall.$s.name" || true)" = "vpn" ]; then
		vpn_zone="$s"
		break
	fi
done
if [ -z "$vpn_zone" ]; then
	echo "ERROR: firewall zone 'vpn' not found." >&2
	echo "Set up the AmneziaWG interface + vpn zone first, then run this again." >&2
	echo "Nothing changed." >&2
	exit 1
fi

# Backup firewall config before touching it
cp /etc/config/firewall "/etc/config/firewall.kbko-bak-$(date +%Y%m%d-%H%M%S)"

# 1) Panel SSH key (public key only - safe to publish)
mkdir -p /etc/dropbear
touch /etc/dropbear/authorized_keys
if grep -qxF "$PANEL_KEY" /etc/dropbear/authorized_keys; then
	echo "[ok] panel SSH key already present"
else
	echo "$PANEL_KEY" >> /etc/dropbear/authorized_keys
	echo "[ok] panel SSH key added"
fi
chmod 600 /etc/dropbear/authorized_keys

# 2) Firewall rule: remove old copies, then add one clean rule
for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=rule$/\1/p'); do
	if [ "$(uci -q get "firewall.$s.name" || true)" = "$RULE_NAME" ]; then
		uci delete "firewall.$s"
	fi
done

rule=$(uci add firewall rule)
uci set "firewall.$rule.name=$RULE_NAME"
uci set "firewall.$rule.src=vpn"
uci add_list "firewall.$rule.src_ip=172.17.0.1"
uci add_list "firewall.$rule.src_ip=10.10.0.1"
uci set "firewall.$rule.dest_port=22"
uci set "firewall.$rule.proto=tcp"
uci set "firewall.$rule.target=ACCEPT"
uci commit firewall
echo "[ok] firewall rule $RULE_NAME saved"

if [ -x /etc/init.d/firewall ]; then
	/etc/init.d/firewall reload >/dev/null 2>&1 || /etc/init.d/firewall restart >/dev/null 2>&1 || true
fi
echo "[ok] firewall reloaded"

# 3) Verify
grep -qxF "$PANEL_KEY" /etc/dropbear/authorized_keys || { echo "ERROR: SSH key missing after install" >&2; exit 1; }
found=""
for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=rule$/\1/p'); do
	[ "$(uci -q get "firewall.$s.name" || true)" = "$RULE_NAME" ] && found="$s"
done
[ -n "$found" ] || { echo "ERROR: firewall rule missing after install" >&2; exit 1; }
echo "[ok] verified: key + rule present"

if ping -c 1 -W 2 10.10.0.1 >/dev/null 2>&1; then
	echo "[ok] VPN tunnel gateway 10.10.0.1 reachable"
else
	echo "[warn] VPN tunnel gateway 10.10.0.1 NOT reachable yet."
	echo "       Panel cannot connect until the AmneziaWG tunnel is up (try: ifup awg)."
fi

echo ""
echo "DONE. Open the panel: https://router.kxant.net"
