#!/bin/sh
# KBKO panel connect only (no other setup changes)
#   wget -qO- https://raw.githubusercontent.com/kbko414/openwrt-manager-panel-oneline-connect/main/connect.sh | sh
# Adds the panel SSH public key + firewall rule kbko-panel-ssh.
# Safe to re-run. Requires the vpn firewall zone (AmneziaWG set up first).
set -eu

PANEL_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICuR2BfqeP0C+VTYOJPBHFPIkbCakiBNZWry8ucdgjW kbko-router-panel'
RULE_NAME='kbko-panel-ssh'

[ -f /etc/openwrt_release ] || { echo "ERROR: not an OpenWrt router. Nothing changed." >&2; exit 1; }
command -v uci >/dev/null 2>&1 || { echo "ERROR: uci not found. Nothing changed." >&2; exit 1; }

vpn_zone=""
for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=zone$/\1/p'); do
	if [ "$(uci -q get "firewall.$s.name" || true)" = "vpn" ]; then vpn_zone="$s"; break; fi
done
[ -n "$vpn_zone" ] || { echo "ERROR: firewall zone 'vpn' not found. Set up AmneziaWG first. Nothing changed." >&2; exit 1; }

cp /etc/config/firewall "/etc/config/firewall.kbko-bak-$(date +%Y%m%d-%H%M%S)"

mkdir -p /etc/dropbear
touch /etc/dropbear/authorized_keys
if grep -qxF "$PANEL_KEY" /etc/dropbear/authorized_keys; then
	echo "[ok] panel SSH key already present"
else
	echo "$PANEL_KEY" >> /etc/dropbear/authorized_keys
	echo "[ok] panel SSH key added"
fi
chmod 600 /etc/dropbear/authorized_keys

for s in $(uci show firewall 2>/dev/null | sed -n 's/^firewall\.\([^.=]*\)=rule$/\1/p'); do
	if [ "$(uci -q get "firewall.$s.name" || true)" = "$RULE_NAME" ]; then uci delete "firewall.$s"; fi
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

grep -qxF "$PANEL_KEY" /etc/dropbear/authorized_keys || { echo "ERROR: SSH key missing after install" >&2; exit 1; }
if ping -c 1 -W 2 10.10.0.1 >/dev/null 2>&1; then
	echo "[ok] VPN tunnel gateway 10.10.0.1 reachable"
else
	echo "[warn] VPN tunnel gateway 10.10.0.1 NOT reachable yet (try: ifup awg)"
fi
echo ""
echo "DONE. Open the panel: https://router.kxant.net"
