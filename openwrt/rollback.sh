#!/bin/sh
# Roll back OpenWrt dual-uplink changes using /root/backup_before_dualwan.
set -eu

BACKUP_DIR="${BACKUP_DIR:-/root/backup_before_dualwan}"
if [ ! -d "$BACKUP_DIR/config" ]; then
	echo "ERROR: Backup directory not found: $BACKUP_DIR" >&2
	exit 1
fi

echo "[*] Stopping pbr and hev-socks5-server..."
/etc/init.d/pbr stop >/dev/null 2>&1 || true
/etc/init.d/pbr disable >/dev/null 2>&1 || true
/etc/init.d/hev-socks5-server stop >/dev/null 2>&1 || true
/etc/init.d/hev-socks5-server disable >/dev/null 2>&1 || true

echo "[*] Removing custom dual-uplink files..."
rm -f /etc/hotplug.d/iface/99-wwan-socks
rm -f /etc/dnsmasq.d/foreign_dns.conf
rm -f /etc/pbr/cn_ipv4.txt
rm -f /usr/share/pbr/pbr.user.cn_ipv4
rm -f /usr/share/pbr/pbr.user.lan_foreign
rm -f /usr/bin/foreign-split
rm -f /usr/share/nftables.d/ruleset-post/30-pbr.nft
ip -4 rule del priority 29000 >/dev/null 2>&1 || true
ip -4 route flush table 103 >/dev/null 2>&1 || true

echo "[*] Restoring /etc/config, repositories.d, rt_tables, and rc.local..."
cp -a "${BACKUP_DIR}/config/." /etc/config/
[ -d "${BACKUP_DIR}/repositories.d" ] && cp -a "${BACKUP_DIR}/repositories.d/." /etc/apk/repositories.d/
[ -f "${BACKUP_DIR}/rt_tables" ] && cp -a "${BACKUP_DIR}/rt_tables" /etc/iproute2/rt_tables
[ -f "${BACKUP_DIR}/rc.local" ] && cp -a "${BACKUP_DIR}/rc.local" /etc/rc.local

echo "[*] Reloading network, wireless, firewall, and DNS..."
/etc/init.d/network reload
wifi reload
/etc/init.d/firewall reload
/etc/init.d/https-dns-proxy restart >/dev/null 2>&1 || true
/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true

echo "[DONE] Rollback completed from ${BACKUP_DIR}."
