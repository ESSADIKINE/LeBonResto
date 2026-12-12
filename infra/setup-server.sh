#!/usr/bin/env bash
# lebonresto server setup (Ubuntu 24.04 on Oracle Cloud Always Free, A1 4 OCPU / 24 GB / 200 GB)
# Installs the web stack and the "stay free" limits. Safe to run again.
#
#   curl -fsSL <raw-url>/infra/setup-server.sh | sudo bash
#
# Stack:  Node.js 22 LTS + PM2, Nginx, Certbot, Git
# Limits: firewall (only 22/80/443), Fail2ban for SSH, monthly outbound traffic guard
#         (stops Nginx at 8 TB, Always Free includes 10 TB), disk alert at 90 %,
#         journald capped at 500 MB, automatic security updates.
set -euo pipefail

TRAFFIC_LIMIT_TB="${TRAFFIC_LIMIT_TB:-8}"
DISK_ALERT_PCT="${DISK_ALERT_PCT:-90}"

[ "$(id -u)" -eq 0 ] || { echo "Run as root (sudo)"; exit 1; }
export DEBIAN_FRONTEND=noninteractive
log() { echo -e "\n=== $* ==="; }

log "1/8 System update"
apt-get update -y
apt-get upgrade -y
apt-get install -y curl git ca-certificates gnupg unzip htop vnstat fail2ban \
  iptables-persistent netfilter-persistent unattended-upgrades nginx certbot python3-certbot-nginx

log "2/8 Node.js 22 LTS + PM2"
if ! command -v node >/dev/null || ! node -v | grep -q '^v22'; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
fi
npm install -g pm2
pm2 startup systemd -u ubuntu --hp /home/ubuntu >/dev/null || true

log "3/8 Firewall: only SSH (22), HTTP (80), HTTPS (443)"
# Oracle's Ubuntu image ships iptables rules that REJECT everything except SSH.
# Open 80/443 before that REJECT rule (UFW is not used: it conflicts with these rules).
for p in 443 80; do
  while iptables -D INPUT -p tcp --dport "$p" -m state --state NEW -j ACCEPT 2>/dev/null; do :; done
  REJECT_LINE="$(iptables -L INPUT -n --line-numbers | awk '/REJECT/{print $1; exit}')"
  iptables -I INPUT "${REJECT_LINE:-1}" -p tcp --dport "$p" -m state --state NEW -j ACCEPT
done
netfilter-persistent save

log "4/8 Fail2ban (blocks SSH brute force)"
cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
backend  = systemd

[sshd]
enabled = true
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban

log "5/8 Traffic guard (monthly outbound limit: ${TRAFFIC_LIMIT_TB} TB)"
IFACE="$(ip route show default | awk '{print $5; exit}')"
systemctl enable --now vnstat
vnstat --add -i "$IFACE" >/dev/null 2>&1 || true
mkdir -p /var/lib/traffic-guard
cat > /usr/local/bin/traffic-guard.sh <<EOF
#!/usr/bin/env bash
# Stops Nginx when this month's outbound traffic reaches the limit; starts it again next month.
LIMIT_BYTES=\$(( ${TRAFFIC_LIMIT_TB} * 1000 * 1000 * 1000 * 1000 ))
IFACE="${IFACE}"
FLAG=/var/lib/traffic-guard/stopped
TX=\$(vnstat -i "\$IFACE" --oneline b 2>/dev/null | cut -d';' -f10)
[[ "\$TX" =~ ^[0-9]+$ ]] || exit 0
if [ "\$TX" -ge "\$LIMIT_BYTES" ]; then
  if [ ! -f "\$FLAG" ]; then
    systemctl stop nginx
    date -u +%Y-%m > "\$FLAG"
    logger -t traffic-guard "Outbound \$TX bytes >= limit: nginx STOPPED to stay in Always Free"
    echo "!!! traffic-guard: nginx stopped on \$(date -u) (monthly outbound limit reached)" > /etc/motd
  fi
elif [ -f "\$FLAG" ] && [ "\$(cat "\$FLAG")" != "\$(date -u +%Y-%m)" ]; then
  rm -f "\$FLAG" /etc/motd
  systemctl start nginx
  logger -t traffic-guard "New month: nginx started again"
fi
EOF
chmod +x /usr/local/bin/traffic-guard.sh
cat > /etc/systemd/system/traffic-guard.service <<'EOF'
[Unit]
Description=Stop nginx if monthly outbound traffic reaches the Always Free limit
[Service]
Type=oneshot
ExecStart=/usr/local/bin/traffic-guard.sh
EOF
cat > /etc/systemd/system/traffic-guard.timer <<'EOF'
[Unit]
Description=Run traffic-guard every 15 minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
EOF

log "6/8 Disk alert (${DISK_ALERT_PCT} %)"
cat > /usr/local/bin/disk-alert.sh <<EOF
#!/usr/bin/env bash
USED=\$(df --output=pcent / | tail -1 | tr -dc '0-9')
if [ "\$USED" -ge ${DISK_ALERT_PCT} ]; then
  logger -t disk-alert "Disk / is \${USED}% full"
  grep -q disk-alert /etc/motd 2>/dev/null || echo "!!! disk-alert: / is \${USED}% full" >> /etc/motd
fi
EOF
chmod +x /usr/local/bin/disk-alert.sh
cat > /etc/systemd/system/disk-alert.service <<'EOF'
[Unit]
Description=Warn when the disk is almost full
[Service]
Type=oneshot
ExecStart=/usr/local/bin/disk-alert.sh
EOF
cat > /etc/systemd/system/disk-alert.timer <<'EOF'
[Unit]
Description=Run disk-alert every hour
[Timer]
OnBootSec=5min
OnUnitActiveSec=1h
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now traffic-guard.timer disk-alert.timer

log "7/8 Logs capped (journald 500 MB) + automatic security updates"
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=500M\n' > /etc/systemd/journald.conf.d/size.conf
systemctl restart systemd-journald
echo 'APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";' > /etc/apt/apt.conf.d/20auto-upgrades

log "8/8 Nginx"
systemctl enable --now nginx
mkdir -p /var/www/lebonresto && chown ubuntu:ubuntu /var/www/lebonresto

log "DONE"
echo "Node   : $(node -v)   npm: $(npm -v)   pm2: $(pm2 -v 2>/dev/null)"
echo "Nginx  : $(nginx -v 2>&1)"
echo "Ports  : $(iptables -S INPUT | grep -E 'dport (22|80|443)' | wc -l) ACCEPT rules (22/80/443)"
echo "Guard  : $(systemctl is-active traffic-guard.timer) (limit ${TRAFFIC_LIMIT_TB} TB/month on ${IFACE})"
echo "Disk   : $(df -h / | tail -1 | awk '{print $2" total, "$5" used"}')   alert at ${DISK_ALERT_PCT}%"
echo "Fail2ban: $(systemctl is-active fail2ban)"
