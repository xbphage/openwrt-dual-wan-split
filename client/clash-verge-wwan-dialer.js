// Clash Verge (Mihomo) 全局扩展脚本模板（fallback 自动切换版）
// 使用 scripts/render-client.ps1 根据 .env 自动生成带真实参数的 clash-verge-wwan-dialer.local.js，
// 或手动把下方 SERVER / PORT / USERNAME / PASSWORD 改为你的路由器参数后导入 Clash Verge。

const WWAN_PROXY_NAME = "wwan-out";
const WWAN_GROUP_NAME = "wwan-自动";

// 将容易被校园网/防火墙按 SNI 拦截的国内域名 DoH 替换为直连 IP 型 DoH
const IP_DOH_MAP = {
  "dns.alidns.com": "223.5.5.5",
  "doh.pub": "1.12.12.12",
};

function rewriteDohUrl(entry) {
  if (typeof entry !== "string") return entry;
  const match = entry.match(/^https:\/\/([^/:?#]+)(?::443)?(\/[^#]*)?(#.*)?$/i);
  if (!match) return entry;
  const ip = IP_DOH_MAP[match[1].toLowerCase()];
  if (!ip) return entry;
  const path = match[2] || "/dns-query";
  const hash = match[3] || "";
  return `https://${ip}${path}${hash}`;
}

function rewriteDohList(list) {
  const out = [];
  for (const item of list) {
    const mapped = rewriteDohUrl(item);
    if (!out.includes(mapped)) out.push(mapped);
  }
  return out;
}

function rewriteDnsToIpDoh(dns) {
  if (!dns || typeof dns !== "object") return;
  const listKeys = [
    "default-nameserver",
    "proxy-server-nameserver",
    "direct-nameserver",
    "nameserver",
    "fallback",
  ];
  for (const key of listKeys) {
    if (Array.isArray(dns[key])) {
      dns[key] = rewriteDohList(dns[key]);
    }
  }
  if (dns["nameserver-policy"] && typeof dns["nameserver-policy"] === "object") {
    for (const pattern of Object.keys(dns["nameserver-policy"])) {
      const val = dns["nameserver-policy"][pattern];
      if (Array.isArray(val)) {
        dns["nameserver-policy"][pattern] = rewriteDohList(val);
      } else if (typeof val === "string") {
        dns["nameserver-policy"][pattern] = rewriteDohUrl(val);
      }
    }
  }
}

const WWAN_SOCKS_NODE = {
  name: WWAN_PROXY_NAME,
  type: "socks5",
  server: "__OPENWRT_LAN_IP__",
  port: __SOCKS5_PORT__,
  username: "__SOCKS5_USER__",
  password: "__SOCKS5_PASS__",
  udp: true,
};

const WWAN_FALLBACK_GROUP = {
  name: WWAN_GROUP_NAME,
  type: "fallback",
  proxies: [WWAN_PROXY_NAME, "DIRECT"],
  // 使用国内直连 204 地址探活，避免受海外网络阻断影响导致误判 wwan-out 不可用
  url: "http://connect.rom.miui.com/generate_204",
  interval: 30,
  timeout: 3000,
  lazy: false,
};

function main(config) {
  if (!config || typeof config !== "object") return config;

  // 1. 注入 wwan-out 前置 SOCKS5 节点（幂等）
  const proxies = Array.isArray(config.proxies) ? [...config.proxies] : [];
  const existingIdx = proxies.findIndex((p) => p && p.name === WWAN_PROXY_NAME);
  if (existingIdx >= 0) {
    proxies[existingIdx] = { ...WWAN_SOCKS_NODE };
  } else {
    proxies.push({ ...WWAN_SOCKS_NODE });
  }

  // 2. 为实际代理节点绑定 dialer-proxy: "wwan-自动"
  for (const p of proxies) {
    if (!p || !p.name || p.name === WWAN_PROXY_NAME) continue;
    const t = String(p.type || "").toLowerCase();
    if (t === "direct" || t === "reject" || t === "pass") continue;
    if (!p["dialer-proxy"]) {
      p["dialer-proxy"] = WWAN_GROUP_NAME;
    }
  }
  config.proxies = proxies;

  // 3. 若订阅使用了 proxy-providers，同步注入 override.dialer-proxy
  if (config["proxy-providers"] && typeof config["proxy-providers"] === "object") {
    for (const key of Object.keys(config["proxy-providers"])) {
      const provider = config["proxy-providers"][key];
      if (!provider || typeof provider !== "object") continue;
      provider.override = provider.override || {};
      if (!provider.override["dialer-proxy"]) {
        provider.override["dialer-proxy"] = WWAN_GROUP_NAME;
      }
    }
  }

  // 4. 注入或更新 wwan-自动 fallback 分组（置于分组末尾，不改变默认主组顺序）
  const groups = Array.isArray(config["proxy-groups"]) ? [...config["proxy-groups"]] : [];
  const groupIdx = groups.findIndex((g) => g && g.name === WWAN_GROUP_NAME);
  if (groupIdx >= 0) {
    groups[groupIdx] = { ...WWAN_FALLBACK_GROUP };
  } else {
    groups.push({ ...WWAN_FALLBACK_GROUP });
  }
  config["proxy-groups"] = groups;

  // 5. 确保内网、校园网、Tailscale 网段优先直连
  const lanCidr = "__OPENWRT_LAN_CIDR__";
  const directCidrs = [
    `IP-CIDR,${lanCidr},DIRECT,no-resolve`,
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
  ];
  const rules = Array.isArray(config.rules) ? [...config.rules] : [];
  const filtered = rules.filter((r) => !directCidrs.includes(r));
  config.rules = [...directCidrs, ...filtered];

  // 6. 将国内域名型 DoH 替换为 IP 型 DoH，避免有线出口按 SNI 阻断引发 DIRECT 超时
  rewriteDnsToIpDoh(config.dns);

  return config;
}
