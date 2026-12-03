#!/bin/sh
# Idempotent one-click installer for OpenWrt 25.12 dual-uplink + split routing.
# Run directly on the OpenWrt router or remotely via scripts/deploy.ps1.
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

# Configurable parameters (override via environment variables or .env)
OPENWRT_LAN_IP="${OPENWRT_LAN_IP:-192.168.38.1}"
OPENWRT_LAN_PREFIX="${OPENWRT_LAN_PREFIX:-192.168.38}"
MIGRATE_STATIC_LEASES="${MIGRATE_STATIC_LEASES:-1}"

WWAN_RADIO="${WWAN_RADIO:-radio0}"
WWAN_SSID="${WWAN_SSID:-}"
WWAN_ENCRYPTION="${WWAN_ENCRYPTION:-psk2}"
WWAN_KEY="${WWAN_KEY:-}"

SOCKS5_PORT="${SOCKS5_PORT:-10808}"
SOCKS5_USER="${SOCKS5_USER:-xbp}"
SOCKS5_PASS="${SOCKS5_PASS:-}"

APK_MIRROR_BASE="${APK_MIRROR_BASE:-https://mirrors.ustc.edu.cn/openwrt/}"

DOH_DOMESTIC_URL="${DOH_DOMESTIC_URL:-https://223.5.5.5/dns-query}"
DOH_DOMESTIC_BOOTSTRAP="${DOH_DOMESTIC_BOOTSTRAP:-223.5.5.5,223.6.6.6}"
DOH_FOREIGN_1_URL="${DOH_FOREIGN_1_URL:-https://1.12.12.12/dns-query}"
DOH_FOREIGN_1_BOOTSTRAP="${DOH_FOREIGN_1_BOOTSTRAP:-1.12.12.12}"
DOH_FOREIGN_2_URL="${DOH_FOREIGN_2_URL:-https://223.6.6.6/dns-query}"
DOH_FOREIGN_2_BOOTSTRAP="${DOH_FOREIGN_2_BOOTSTRAP:-223.6.6.6}"

validate_inputs() {
	case "$WWAN_SSID" in
		""|"YOUR_WWAN_SSID")
			echo "ERROR: WWAN_SSID must be set to your target Wi-Fi SSID." >&2
			exit 1
			;;
	esac
	case "$WWAN_KEY" in
		""|"YOUR_WWAN_PASSWORD")
			echo "ERROR: WWAN_KEY must be set to your target Wi-Fi password." >&2
			exit 1
			;;
	esac
	case "$SOCKS5_PASS" in
		""|"CHANGE_ME_STRONG_PASSWORD")
			echo "ERROR: SOCKS5_PASS must be set to a strong password." >&2
			exit 1
			;;
	esac
	if ! command -v apk >/dev/null 2>&1; then
		echo "ERROR: OpenWrt 25.12+ (apk) is required." >&2
		exit 1
	fi
}

backup_configs() {
	if [ ! -d /root/backup_before_dualwan ]; then
		echo "[1/7] Creating pristine backup in /root/backup_before_dualwan..."
		mkdir -p /root/backup_before_dualwan
		cp -a /etc/config /etc/apk/repositories.d /etc/iproute2/rt_tables /etc/rc.local /root/backup_before_dualwan/
	else
		echo "[1/7] Pristine backup /root/backup_before_dualwan already exists; saving snapshot to /root/backup_latest..."
		rm -rf /root/backup_latest
		mkdir -p /root/backup_latest
		cp -a /etc/config /etc/apk/repositories.d /etc/iproute2/rt_tables /etc/rc.local /root/backup_latest/
	fi
}

configure_mirror_and_bootstrap_dns() {
	echo "[2/7] Configuring apk mirror & bootstrapping domestic DoH..."
	if [ -n "$APK_MIRROR_BASE" ] && [ -f /etc/apk/repositories.d/distfeeds.list ]; then
		sed -i "s|https://downloads.openwrt.org/|${APK_MIRROR_BASE}|g" /etc/apk/repositories.d/distfeeds.list
	fi

	if [ -f /etc/config/https-dns-proxy ]; then
		uci set https-dns-proxy.config.dnsmasq_config_update='0'
		uci set https-dns-proxy.config.heartbeat_domain='-'
		uci set https-dns-proxy.config.force_ip_family='ipv4'
		if ! uci -q get https-dns-proxy.alidns >/dev/null; then
			uci set https-dns-proxy.alidns=https-dns-proxy
		fi
		uci set https-dns-proxy.alidns.bootstrap_dns="$DOH_DOMESTIC_BOOTSTRAP"
		uci set https-dns-proxy.alidns.resolver_url="$DOH_DOMESTIC_URL"
		uci set https-dns-proxy.alidns.listen_port='5055'
		uci commit https-dns-proxy
		/etc/init.d/https-dns-proxy restart >/dev/null 2>&1 || true
	fi

	uci -q delete dhcp.@dnsmasq[0].doh_server || true
	uci -q delete dhcp.@dnsmasq[0].doh_backup_server || true
	uci -q delete dhcp.@dnsmasq[0].server || true
	uci set dhcp.@dnsmasq[0].noresolv='0'
	uci add_list dhcp.@dnsmasq[0].server='/mask.icloud.com/'
	uci add_list dhcp.@dnsmasq[0].server='/mask-h2.icloud.com/'
	uci add_list dhcp.@dnsmasq[0].server='/use-application-dns.net/'
	uci add_list dhcp.@dnsmasq[0].server='127.0.0.1#5055'
	uci commit dhcp
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
}

install_packages() {
	echo "[3/7] Installing dnsmasq-full, hev-socks5-server, pbr, luci-app-pbr..."
	apk update
	apk add dnsmasq-full hev-socks5-server pbr luci-app-pbr https-dns-proxy luci-app-https-dns-proxy
	rm -f /etc/config/*.apk-new
}

configure_network_wireless_firewall() {
	echo "[4/7] Configuring LAN (${OPENWRT_LAN_IP}/24), WWAN STA (${WWAN_SSID}), and firewall..."
	uci -q delete network.lan.ipaddr || true
	uci add_list network.lan.ipaddr="${OPENWRT_LAN_IP}/24"

	uci set network.wwan=interface
	uci set network.wwan.proto='dhcp'
	uci set network.wwan.defaultroute='0'
	uci set network.wwan.peerdns='0'
	uci commit network

	if [ "$MIGRATE_STATIC_LEASES" = "1" ]; then
		i=0
		while uci -q get "dhcp.@host[$i]" >/dev/null 2>&1; do
			old_ip="$(uci -q get "dhcp.@host[$i].ip" || true)"
			case "$old_ip" in
				192.168.1.*)
					suffix="${old_ip#192.168.1.}"
					uci set "dhcp.@host[$i].ip=${OPENWRT_LAN_PREFIX}.${suffix}"
					;;
			esac
			i=$((i + 1))
		done
		uci commit dhcp
	fi

	uci set "wireless.${WWAN_RADIO}.disabled=0"
	uci set wireless.wifinet_wwan=wifi-iface
	uci set wireless.wifinet_wwan.device="$WWAN_RADIO"
	uci set wireless.wifinet_wwan.network='wwan'
	uci set wireless.wifinet_wwan.mode='sta'
	uci set wireless.wifinet_wwan.ssid="$WWAN_SSID"
	uci set wireless.wifinet_wwan.encryption="$WWAN_ENCRYPTION"
	uci set wireless.wifinet_wwan.key="$WWAN_KEY"
	uci commit wireless

	if ! uci show firewall | grep -q "\.name='wwan'"; then
		z="$(uci add firewall zone)"
		uci set "firewall.${z}.name=wwan"
		uci set "firewall.${z}.input=REJECT"
		uci set "firewall.${z}.output=ACCEPT"
		uci set "firewall.${z}.forward=DROP"
		uci set "firewall.${z}.masq=1"
		uci set "firewall.${z}.mtu_fix=1"
		uci add_list "firewall.${z}.network=wwan"

		f="$(uci add firewall forwarding)"
		uci set "firewall.${f}.src=lan"
		uci set "firewall.${f}.dest=wwan"
		uci commit firewall
	fi
}

configure_split_dns() {
	echo "[5/7] Configuring split DoH (5055 domestic / 5053+5054 foreign) & dnsmasq..."
	uci set https-dns-proxy.config.dnsmasq_config_update='0'
	uci set https-dns-proxy.config.heartbeat_domain='-'
	uci set https-dns-proxy.config.force_ip_family='ipv4'
	uci set https-dns-proxy.config.force_dns='1'

	uci set https-dns-proxy.@https-dns-proxy[0].resolver_url="$DOH_FOREIGN_1_URL"
	uci set https-dns-proxy.@https-dns-proxy[0].bootstrap_dns="$DOH_FOREIGN_1_BOOTSTRAP"
	uci set https-dns-proxy.@https-dns-proxy[0].listen_port='5053'

	uci set https-dns-proxy.@https-dns-proxy[1].resolver_url="$DOH_FOREIGN_2_URL"
	uci set https-dns-proxy.@https-dns-proxy[1].bootstrap_dns="$DOH_FOREIGN_2_BOOTSTRAP"
	uci set https-dns-proxy.@https-dns-proxy[1].listen_port='5054'

	if ! uci -q get https-dns-proxy.alidns >/dev/null; then
		uci set https-dns-proxy.alidns=https-dns-proxy
	fi
	uci set https-dns-proxy.alidns.resolver_url="$DOH_DOMESTIC_URL"
	uci set https-dns-proxy.alidns.bootstrap_dns="$DOH_DOMESTIC_BOOTSTRAP"
	uci set https-dns-proxy.alidns.listen_port='5055'
	uci commit https-dns-proxy

	uci -q delete dhcp.@dnsmasq[0].doh_server || true
	uci -q delete dhcp.@dnsmasq[0].doh_backup_server || true
	uci -q delete dhcp.@dnsmasq[0].server || true
	uci -q delete dhcp.@dnsmasq[0].confdir || true
	uci set dhcp.@dnsmasq[0].noresolv='0'
	uci add_list dhcp.@dnsmasq[0].server='/mask.icloud.com/'
	uci add_list dhcp.@dnsmasq[0].server='/mask-h2.icloud.com/'
	uci add_list dhcp.@dnsmasq[0].server='/use-application-dns.net/'
	uci add_list dhcp.@dnsmasq[0].server='127.0.0.1#5055'
	uci add_list dhcp.@dnsmasq[0].confdir='/etc/dnsmasq.d'
	uci commit dhcp
}

configure_socks5_and_table() {
	echo "[6/7] Configuring hev-socks5-server and isolated table 103 (wwan_socks)..."
	grep -q 'wwan_socks' /etc/iproute2/rt_tables || sed -i '/^# local/a 103\twwan_socks' /etc/iproute2/rt_tables

	mkdir -p /etc/hotplug.d/iface /etc/hev-socks5-server
	cp -f "${SCRIPT_DIR}/files/etc/hotplug.d/iface/99-wwan-socks" /etc/hotplug.d/iface/99-wwan-socks
	chmod +x /etc/hotplug.d/iface/99-wwan-socks

	if ! grep -q '99-wwan-socks' /etc/rc.local 2>/dev/null; then
		sed -i '/exit 0/i INTERFACE=wwan /bin/sh /etc/hotplug.d/iface/99-wwan-socks' /etc/rc.local
	fi

	printf '%s %s\n' "$SOCKS5_USER" "$SOCKS5_PASS" > /etc/hev-socks5-server/auth.txt
	chmod 600 /etc/hev-socks5-server/auth.txt

	cat << EOF > /etc/hev-socks5-server/main.yml
main:
  workers: 2
  port: ${SOCKS5_PORT}
  listen-address: '${OPENWRT_LAN_IP}'
  listen-ipv6-only: false
  bind-address: ''
  bind-address-v4: ''
  bind-address-v6: ''
  bind-interface: ''
  domain-address-type: ipv4
  mark: 0x200

auth:
  file: /etc/hev-socks5-server/auth.txt
EOF

	uci set hev-socks5-server.config.enabled='1'
	uci set hev-socks5-server.config.conffile='/etc/hev-socks5-server/main.yml'
	uci commit hev-socks5-server

	/etc/init.d/network reload
	/etc/init.d/firewall reload
	wifi reload

	echo "[*] Waiting for wwan interface to associate and acquire IP..."
	tries=0
	while [ "$tries" -lt 15 ]; do
		if ubus call network.interface.wwan status 2>/dev/null | grep -q '"up": true'; then
			break
		fi
		sleep 1
		tries=$((tries + 1))
	done

	INTERFACE=wwan /bin/sh /etc/hotplug.d/iface/99-wwan-socks
	/etc/init.d/hev-socks5-server enable
	/etc/init.d/hev-socks5-server restart
}

configure_pbr_and_lists() {
	echo "[7/7] Updating CN/GFW lists and configuring pbr..."
	SOCKS_PROXY="${SOCKS5_USER}:${SOCKS5_PASS}@${OPENWRT_LAN_IP}:${SOCKS5_PORT}" \
		/bin/sh "${SCRIPT_DIR}/scripts/update-lists.sh"

	mkdir -p /usr/share/pbr /usr/bin
	cp -f "${SCRIPT_DIR}/files/usr/share/pbr/pbr.user.cn_ipv4" /usr/share/pbr/pbr.user.cn_ipv4
	cp -f "${SCRIPT_DIR}/files/usr/share/pbr/pbr.user.lan_foreign" /usr/share/pbr/pbr.user.lan_foreign
	cp -f "${SCRIPT_DIR}/files/usr/bin/foreign-split" /usr/bin/foreign-split
	chmod +x /usr/share/pbr/pbr.user.cn_ipv4 /usr/share/pbr/pbr.user.lan_foreign /usr/bin/foreign-split

	cat << EOF > /etc/config/pbr
config pbr 'config'
	option enabled '1'
	option fw_mask '00ff0000'
	option ipv6_enabled '0'
	option nft_rule_counter '0'
	option nft_set_auto_merge '1'
	option nft_set_counter '0'
	option nft_set_flags_interval '1'
	option nft_set_flags_timeout '0'
	option nft_set_policy 'performance'
	option nft_user_set_counter '0'
	option procd_boot_trigger_delay '5000'
	option procd_reload_delay '0'
	option resolver_set 'dnsmasq.nftset'
	option strict_enforcement '1'
	option uplink_interface 'wan'
	option uplink_interface6 'wan6'
	option uplink_ip_rules_priority '30000'
	option uplink_mark '00010000'
	option verbosity '2'
	option webui_show_ignore_target '1'
	list ignored_interface 'vpnserver'
	list ignored_interface 'tailscale'
	list lan_device 'br-lan'
	list resolver_instance '*'
	list webui_supported_protocol 'all'
	list webui_supported_protocol 'tcp'
	list webui_supported_protocol 'udp'
	list webui_supported_protocol 'tcp udp'
	list webui_supported_protocol 'icmp'

config policy 'bypass_local'
	option name 'Local Campus Tailscale Bypass'
	option dest_addr '10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 224.0.0.0/4'
	option interface 'ignore'
	option enabled '1'

config policy 'doh_foreign'
	option name 'Foreign DoH via wwan'
	option chain 'output'
	option dest_addr '${DOH_FOREIGN_1_BOOTSTRAP} ${DOH_FOREIGN_2_BOOTSTRAP} 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4'
	option proto 'tcp udp'
	option interface 'wwan'
	option enabled '1'

config include 'cn_ipv4'
	option path '/usr/share/pbr/pbr.user.cn_ipv4'
	option enabled '1'

config include 'lan_foreign'
	option path '/usr/share/pbr/pbr.user.lan_foreign'
	option enabled '1'
EOF

	/etc/init.d/https-dns-proxy restart
	/etc/init.d/dnsmasq restart
	/etc/init.d/pbr enable
	/etc/init.d/pbr restart
}

verify_deployment() {
	echo "=== Verification ==="
	echo "LAN IP: $(ip -4 -o addr show dev br-lan | awk '{print $4}')"
	echo "WWAN up: $(ubus call network.interface.wwan status 2>/dev/null | jsonfilter -e '@.up' -e '@["ipv4-address"][0].address' | tr '\n' ' ')"
	echo "WAN IP: $(curl -4 -s --max-time 8 https://myip.ipip.net || echo 'N/A')"
	echo "SOCKS5 WWAN IP: $(curl -4 -s --max-time 10 --socks5-hostname "${SOCKS5_USER}:${SOCKS5_PASS}@${OPENWRT_LAN_IP}:${SOCKS5_PORT}" https://myip.ipip.net || echo 'N/A')"
	foreign-split status
	free -m
}

validate_inputs
backup_configs
configure_mirror_and_bootstrap_dns
install_packages
configure_network_wireless_firewall
configure_split_dns
configure_socks5_and_table
configure_pbr_and_lists
verify_deployment
echo "[DONE] OpenWrt dual-uplink configuration completed."
