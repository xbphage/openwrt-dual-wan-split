#!/bin/sh
# Refresh China IPv4 CIDR list (/etc/pbr/cn_ipv4.txt) and foreign DNS list (/etc/dnsmasq.d/foreign_dns.conf).
set -eu

CN_IP_URL="${CN_IP_URL:-https://ispip.clang.cn/all_cn.txt}"
GFW_DOMAIN_URL="${GFW_DOMAIN_URL:-https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/gfw.txt}"
GFW_FALLBACK_URL="${GFW_FALLBACK_URL:-https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/gfw.txt}"
SOCKS_PROXY="${SOCKS_PROXY:-}"

mkdir -p /etc/pbr /etc/dnsmasq.d

echo "[*] Fetching China IPv4 CIDR list..."
curl -4 -fsSL --max-time 25 "$CN_IP_URL" -o /tmp/all_cn.txt.tmp
grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' /tmp/all_cn.txt.tmp > /tmp/cn_ipv4.txt.clean
rm -f /tmp/all_cn.txt.tmp
cn_count="$(wc -l < /tmp/cn_ipv4.txt.clean)"
if [ "$cn_count" -lt 1000 ]; then
	echo "ERROR: Unexpectedly small CN IPv4 list ($cn_count lines)" >&2
	rm -f /tmp/cn_ipv4.txt.clean
	exit 1
fi
mv /tmp/cn_ipv4.txt.clean /etc/pbr/cn_ipv4.txt
echo "[+] Updated /etc/pbr/cn_ipv4.txt ($cn_count CIDRs)"

echo "[*] Fetching foreign domain list..."
if ! curl -4 -fsSL --max-time 25 "$GFW_DOMAIN_URL" -o /tmp/gfw.txt.tmp; then
	if [ -n "$SOCKS_PROXY" ]; then
		curl -4 -fsSL --max-time 30 --socks5-hostname "$SOCKS_PROXY" "$GFW_FALLBACK_URL" -o /tmp/gfw.txt.tmp
	else
		curl -4 -fsSL --max-time 30 "$GFW_FALLBACK_URL" -o /tmp/gfw.txt.tmp
	fi
fi

cat << 'EOF' >> /tmp/gfw.txt.tmp
openwrt.org
downloads.openwrt.org
github.com
githubusercontent.com
githubassets.com
openai.com
chatgpt.com
oaistatic.com
oaiusercontent.com
anthropic.com
claude.ai
google.com
googleapis.com
gstatic.com
youtube.com
youtu.be
ytimg.com
googlevideo.com
docker.com
docker.io
pypi.org
pythonhosted.org
npmjs.org
huggingface.co
cloudflare.com
cloudflare-dns.com
dns.google
EOF

awk '/^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$/ { d=tolower($0); if (!seen[d]++) print d }' /tmp/gfw.txt.tmp > /tmp/gfw_clean.txt.tmp
rm -f /tmp/gfw.txt.tmp
dom_count="$(wc -l < /tmp/gfw_clean.txt.tmp)"
if [ "$dom_count" -lt 100 ]; then
	echo "ERROR: Unexpectedly small foreign domain list ($dom_count lines)" >&2
	rm -f /tmp/gfw_clean.txt.tmp
	exit 1
fi

awk '{
	print "server=/" $0 "/127.0.0.1#5053"
	print "server=/" $0 "/127.0.0.1#5054"
}' /tmp/gfw_clean.txt.tmp > /etc/dnsmasq.d/foreign_dns.conf
rm -f /tmp/gfw_clean.txt.tmp
echo "[+] Updated /etc/dnsmasq.d/foreign_dns.conf ($dom_count domains)"
