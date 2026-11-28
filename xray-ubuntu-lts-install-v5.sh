#!/usr/bin/env bash
# Personal VPN installer V5.0 — Ubuntu 22.04 / 24.04 / 26.04 LTS x86_64.
# Fresh, dedicated VPS only. Existing installations are not modified.
# No real domain or credentials are embedded. Read before running as root.
set -Eeuo pipefail
umask 022
export LC_ALL=C
STEP='preflight'; WORK=''; TEST_PID=''
VERSION=5.0
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
log() { printf '\n[%s] %s\n' "$1" "$2"; }
stop() { log STOP "$*" >&2; exit 1; }
cleanup() {
  if [[ -n "$TEST_PID" ]]; then kill "$TEST_PID" 2>/dev/null || true; wait "$TEST_PID" 2>/dev/null || true; fi
  if [[ -n "$WORK" && -d "$WORK" ]]; then rm -rf -- "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "\nSTOP: step=%s line=%s. 安装未全部完成；不要盲目重跑，先检查失败步骤。\n" "$STEP" "$LINENO" >&2' ERR
if [[ ${1:-} == --version ]]; then printf 'Xray installer V%s (Ubuntu 22.04 / 24.04 / 26.04 LTS x86_64)\n' "$VERSION"; exit 0; fi
[[ $# == 0 ]] || stop '未知参数：直接运行脚本或使用 --version。'
[[ $EUID == 0 ]] || stop 'Run with sudo bash or as root.'
[[ -t 0 && -t 1 ]] || stop 'Run in an interactive terminal, not a curl | bash pipeline.'
. /etc/os-release
[[ "$ID" == ubuntu && $(uname -m) == x86_64 ]] || stop '仅支持 Ubuntu x86_64。'
case "$VERSION_ID" in
  22.04|24.04|26.04) log OK "识别系统：Ubuntu $VERSION_ID LTS" ;;
  *) stop '仅支持 Ubuntu 22.04 / 24.04 / 26.04 LTS。' ;;
esac
[[ -d /run/systemd/system ]] || stop 'Requires systemd.'
command -v ss >/dev/null || stop 'ss missing; install iproute2 first.'
command -v vless >/dev/null && stop '已存在 vless 命令；请勿覆盖。'
for p in /usr/local/bin/vless /usr/local/bin/xray /usr/local/etc/xray /etc/systemd/system/xray.service /root/vpn-domain.txt /root/vpn-ssh-port.txt /root/xray-node.txt /root/xray-network-before.txt /etc/nginx/conf.d/personal-site.conf /etc/nginx/conf.d/personal-https.conf /var/www/personal-site /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh /etc/apt/apt.conf.d/52-personal-security /etc/sysctl.d/90-xray-bbr.conf; do
  [[ ! -e "$p" && ! -L "$p" ]] || stop "Existing file or installation: $p. This installer is fresh-install only."
done
for port in 80 443 8443; do
  [[ -z $(ss -H -lnt "sport = :$port") ]] || stop "TCP $port already in use."
done
# Extract only actual SSH listeners, including Ubuntu socket activation.
valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
ssh_ports_from() {
  local listeners=$1 sockets=$2
  {
    awk '$0 ~ /"sshd(-session|-auth)?"/ {n=split($4,a,":"); print a[n]}' <<< "$listeners"
    grep -oE '(^|[[:space:]:])[0-9]{1,5}[[:space:]]+\(Stream\)' <<< "$sockets" | grep -oE '[0-9]+' || true
  } | while IFS= read -r p; do
    if valid_port "$p" && awk -v p="$p" '{n=split($4,a,":"); if(a[n]==p) found=1} END{exit !found}' <<< "$listeners"; then
      printf '%s\n' "$p"
    fi
  done | sort -nu
}
detect_ssh_ports() {
  local listeners sockets='' unit
  listeners=$(ss -H -lntp)
  for unit in ssh.socket sshd.socket; do
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
      sockets+="$(systemctl show "$unit" -p Listen --value 2>/dev/null || true)"$'\n'
    fi
  done
  ssh_ports_from "$listeners" "$sockets"
}
printf '\n====================================\nXray 一键安装程序 V%s\nUbuntu %s LTS | 全新独立服务器\n====================================\n' "$VERSION" "$VERSION_ID"
read -r -p '【域名】请输入本次服务器域名（不含 https://）: ' DOMAIN
DOMAIN=${DOMAIN,,}
[[ ${#DOMAIN} -le 253 && "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || stop '域名格式错误。'
read -r -p '请输入 SSL 证书注册邮箱: ' EMAIL
[[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ && "$EMAIL" != -* ]] || stop '邮箱格式错误。'
PORT_LIST=$(detect_ssh_ports)
mapfile -t SSH_PORTS < <(printf '%s\n' "$PORT_LIST" | sed '/^$/d')
DETECTED=$(awk '{print $4}' <<< "${SSH_CONNECTION:-}")
if (( ${#SSH_PORTS[@]} == 0 )); then
  printf '\n未找到可确认的 SSH 监听端口。当前监听：\n'
  ss -lntp
  systemctl show ssh.socket -p Listen -p ActiveState 2>/dev/null || true
  /usr/sbin/sshd -T 2>/dev/null | awk '$1=="port" {print}' || true
  read -r -p '请输入实际 SSH 端口: ' MANUAL
  valid_port "$MANUAL" || stop 'SSH 端口无效。'
  # Retry detection rather than allow an arbitrary listening service.
  PORT_LIST=$(detect_ssh_ports)
  grep -Fxq "$MANUAL" <<< "$PORT_LIST" || stop '无法确认该端口由 SSH 监听，未修改防火墙。请检查 ssh.socket / sshd 后再运行。'
  mapfile -t SSH_PORTS < <(printf '%s\n' "$PORT_LIST" | sed '/^$/d')
fi
if valid_port "$DETECTED" && ! grep -Fxq "$DETECTED" <<< "$PORT_LIST"; then
  stop 'SSH_CONNECTION 与实际 SSH 监听不一致，未修改防火墙。请使用服务器控制台检查。'
fi
for p in "${SSH_PORTS[@]}"; do
  [[ "$p" != 80 && "$p" != 443 && "$p" != 8443 ]] || stop 'SSH 端口与 Web 服务冲突。'
done
SSH_PORT=${SSH_PORTS[0]}
if valid_port "$DETECTED"; then SSH_PORT=$DETECTED; fi
if (( ${#SSH_PORTS[@]} > 1 )); then
  log WARN "发现多个 SSH 监听端口：${SSH_PORTS[*]}。将保留全部已确认端口。"
  read -r -p '确认保留以上所有 SSH 端口？输入 YES: ' CONFIRM_PORTS
  [[ "$CONFIRM_PORTS" == YES ]] || stop '已取消。'
fi
log OK "SSH 端口自动识别并验证：${SSH_PORTS[*]}"
printf '\n【域名确认】%s\nSSH 管理端口: %s\n' "$DOMAIN" "${SSH_PORTS[*]}"
printf '%s\n' '开始前请确认：域名 A 记录指向本机公网 IPv4、没有 AAAA 记录、安全组放行以上 SSH 端口及 TCP 80/443，并可访问服务商控制台。' '脚本会安装更新、配置 UFW 并启动服务。证书服务条款：https://letsencrypt.org/repository/'
read -r -p '确认以上条件、全新专用服务器并同意证书条款，输入 YES 开始: ' ANSWER
[[ "$ANSWER" == YES ]] || stop '已取消。'
WORK=$(mktemp -d /root/personal-vpn-install.XXXXXX)
STEP='prerequisites'
log RUN 'Installing DNS and HTTPS verification tools'
apt-get -o Acquire::Retries=3 update
DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates dnsutils
STEP='dns'
log RUN "Checking DNS for $DOMAIN"
PUBLIC_IP=$(curl -q --noproxy '*' --proto '=https' -4fsS --max-time 20 https://api.ipify.org)
DNS_A=$(dig +time=5 +tries=2 +noall +comments +answer A "$DOMAIN") || stop 'A record DNS lookup failed.'
DNS_AAAA=$(dig +time=5 +tries=2 +noall +comments +answer AAAA "$DOMAIN") || stop 'AAAA record DNS lookup failed.'
grep -q 'status: NOERROR,' <<< "$DNS_A" || stop 'A record DNS response was not successful.'
grep -q 'status: NOERROR,' <<< "$DNS_AAAA" || stop 'AAAA record DNS response was not successful.'
A_RECORDS=$(awk '$4=="A" {print $5}' <<< "$DNS_A" | sort -u)
AAAA_RECORDS=$(awk '$4=="AAAA" {print $5}' <<< "$DNS_AAAA" | sort -u)
printf 'A records: %s\nServer outbound IPv4: %s\n' "$A_RECORDS" "$PUBLIC_IP"
[[ "$A_RECORDS" == "$PUBLIC_IP" ]] || stop 'A record mismatch. This installer assumes public ingress and egress IPv4 are the same (no NAT or CDN). Correct DNS before continuing.'
[[ -z "$AAAA_RECORDS" ]] || stop 'AAAA record exists. This installer uses IPv4 ingress only; remove unusable AAAA or use an IPv6-aware deployment.'
log OK "Domain confirmed: $DOMAIN"
STEP='packages'
log RUN 'Installing required packages and security updates'
DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
DEBIAN_FRONTEND=noninteractive apt-get install -y nginx certbot ufw curl ca-certificates unzip openssl dnsutils iproute2 python3 unattended-upgrades
(umask 077; printf '%s\n' "$DOMAIN" > /root/vpn-domain.txt; printf '%s\n' "${SSH_PORTS[@]}" > /root/vpn-ssh-port.txt)
log OK 'Packages installed'
if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || true) != yes ]]; then
  log WARN 'NTP sync not confirmed. Verify system clock; TLS can fail if time is wrong.'
fi
STEP='firewall-security'
log RUN 'Configuring firewall and unattended security updates'
# Package upgrades can change socket configuration. Recheck before UFW.
CURRENT_PORTS=$(detect_ssh_ports)
for p in "${SSH_PORTS[@]}"; do
  grep -Fxq "$p" <<< "$CURRENT_PORTS" || stop "SSH port $p changed during package updates. Firewall not changed."
done
[[ "$CURRENT_PORTS" == "$PORT_LIST" ]] || stop 'SSH listener set changed during updates. Firewall not changed.'
for p in "${SSH_PORTS[@]}"; do ufw allow "$p/tcp"; done
ufw allow 80/tcp
ufw allow 443/tcp
ufw default deny incoming
ufw default allow outgoing
ufw --force enable
ufw status verbose
printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' 'Unattended-Upgrade::Automatic-Reboot "false";' > /etc/apt/apt.conf.d/52-personal-security
chmod 644 /etc/apt/apt.conf.d/52-personal-security
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
log OK 'Firewall and security updates configured; keep SSH open and test a second connection'
STEP='http-website'
log RUN "Creating owned website for $DOMAIN"
install -d -m 755 /var/www/personal-site
install -d -m 755 /var/www/personal-site/.well-known /var/www/personal-site/.well-known/acme-challenge
cat > /var/www/personal-site/index.html <<'EOF'
<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Personal Website</title><h1>Personal Website</h1><p>A personal space for notes and projects.</p></html>
EOF
chmod 644 /var/www/personal-site/index.html
cat > /etc/nginx/conf.d/personal-site.conf <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    root /var/www/personal-site;
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { try_files \$uri \$uri/ =404; }
}
EOF
chmod 644 /etc/nginx/conf.d/personal-site.conf
# Keep the distribution default site rather than deleting unrelated configuration.
nginx -t
systemctl enable --now nginx
systemctl reload nginx
curl -q --noproxy '*' -fsS --max-time 15 --resolve "$DOMAIN:80:127.0.0.1" "http://$DOMAIN/" >/dev/null
log OK "HTTP website responds locally: $DOMAIN"
STEP='certificate'
log RUN "Requesting certificate for $DOMAIN"
certbot certonly --non-interactive --agree-tos --email "$EMAIL" --webroot -w /var/www/personal-site -d "$DOMAIN" --cert-name "$DOMAIN" --keep-until-expiring
CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
[[ -s "$CERT_DIR/fullchain.pem" && -s "$CERT_DIR/privkey.pem" ]] || stop 'Certificate files missing.'
openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkhost "$DOMAIN" -checkend 86400
# Nginx 1.25.1+ uses a separate http2 directive; older distro builds use listen ... http2.
NGINX_VERSION=$(nginx -v 2>&1 | sed -nE 's/.*nginx\/([0-9.]+).*/\1/p')
[[ -n "$NGINX_VERSION" ]] || stop 'Unable to identify Nginx version.'
if dpkg --compare-versions "$NGINX_VERSION" ge 1.25.1; then
  TLS_LISTEN=$'listen 127.0.0.1:8443 ssl;\n    http2 on;'
else
  TLS_LISTEN='listen 127.0.0.1:8443 ssl http2;'
fi
cat > /etc/nginx/conf.d/personal-https.conf <<EOF
server {
    ${TLS_LISTEN}
    server_name ${DOMAIN};
    root /var/www/personal-site;
    index index.html;
    ssl_certificate ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
cat > /etc/nginx/conf.d/personal-site.conf <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    root /var/www/personal-site;
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { return 301 https://${DOMAIN}\$request_uri; }
}
EOF
chmod 644 /etc/nginx/conf.d/personal-https.conf /etc/nginx/conf.d/personal-site.conf
nginx -t
systemctl reload nginx
curl -q --noproxy '*' -fsS --max-time 15 --resolve "$DOMAIN:8443:127.0.0.1" "https://$DOMAIN:8443/" >/dev/null
log OK "HTTPS certificate and website match $DOMAIN"
STEP='renewal'
install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
printf '%s\n' '#!/bin/sh' '/usr/sbin/nginx -t && /usr/bin/systemctl reload nginx' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod 700 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
systemctl enable --now certbot.timer
certbot renew --cert-name "$DOMAIN" --dry-run
/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
log OK 'Certificate renewal dry-run passed'
STEP='xray-install'
log RUN 'Downloading official Xray installer'
curl -q --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 15 https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh -o "$WORK/install-release.sh"
[[ -s "$WORK/install-release.sh" ]] || stop 'Official installer missing.'
bash -n "$WORK/install-release.sh"
bash "$WORK/install-release.sh" install --without-logfiles
systemctl stop xray
XRAY=/usr/local/bin/xray
[[ -x "$XRAY" ]] || stop 'Xray binary missing.'
"$XRAY" version
id xray >/dev/null
[[ $(id -u xray) != 0 && $(id -g xray) != 0 ]] || stop 'Unsafe Xray user.'
log OK 'Xray installed'
STEP='configuration'
log RUN "Generating fresh credentials and configuration for $DOMAIN"
(umask 077; "$XRAY" uuid > "$WORK/uuid"; "$XRAY" x25519 > "$WORK/keys"; openssl rand -hex 8 > "$WORK/sid")
# Parse current and older official CLI labels without echoing secret material.
python3 - "$WORK" "$DOMAIN" <<'PY'
import json, os, pathlib, re, sys, uuid, socket, secrets, base64, subprocess
os.umask(0o077)
from urllib.parse import urlencode, urlsplit, parse_qs
p=pathlib.Path(sys.argv[1]); domain=sys.argv[2]
uid=str(uuid.UUID((p/'uuid').read_text().strip()))
labels={re.sub(r'\s+', '', k).lower():v.strip() for line in (p/'keys').read_text().splitlines() if ':' in line for k,v in [line.split(':',1)]}
private=labels.get('privatekey','')
public=next((labels[k] for k in ('password','password(publickey)','publickey') if k in labels),'')
sid=(p/'sid').read_text().strip()
if not all(re.fullmatch(r'[A-Za-z0-9_-]{43}', x) for x in (private,public)) or not re.fullmatch(r'[0-9a-f]{16}',sid):
    raise SystemExit('STOP: unexpected Xray key format; do not share key output.')
def public_from_private(private):
    raw=base64.urlsafe_b64decode(private+'=')
    if len(raw)!=32: raise ValueError('invalid key')
    pkcs8=bytes.fromhex('302e020100300506032b656e04220420')+raw
    der=subprocess.run(['/usr/bin/openssl','pkey','-inform','DER','-pubout','-outform','DER'],input=pkcs8,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,check=True).stdout
    prefix=bytes.fromhex('302a300506032b656e032100')
    if len(der)!=44 or not der.startswith(prefix): raise ValueError('unexpected key format')
    return base64.urlsafe_b64encode(der[len(prefix):]).decode().rstrip('=')
if public_from_private(private)!=public:
    raise SystemExit('STOP: X25519 key pair mismatch.')
config={'log':{'loglevel':'warning','access':'none'},'inbounds':[{'listen':'0.0.0.0','port':443,'protocol':'vless','settings':{'users':[{'id':uid,'flow':'xtls-rprx-vision'}],'decryption':'none'},'streamSettings':{'network':'raw','security':'reality','realitySettings':{'show':False,'target':'127.0.0.1:8443','xver':0,'serverNames':[domain],'privateKey':private,'shortIds':[sid]}}}], 'outbounds':[{'protocol':'freedom','tag':'direct'},{'protocol':'blackhole','tag':'blocked'}], 'routing':{'domainStrategy':'IPOnDemand','rules':[{'type':'field','ip':['geoip:private','169.254.0.0/16','100.64.0.0/10','fe80::/10'],'outboundTag':'blocked'}]}}
link='vless://'+uid+'@'+domain+':443?'+urlencode({'encryption':'none','security':'reality','type':'tcp','flow':'xtls-rprx-vision','sni':domain,'fp':'chrome','pbk':public,'sid':sid,'spx':'/'})+'#Personal-VPN'
parsed=urlsplit(link); q=parse_qs(parsed.query)
assert parsed.hostname==domain and parsed.port==443 and parsed.username==uid and q['sni']==[domain] and q['sid']==[sid]
(p/'config.json').write_text(json.dumps(config,indent=2)+'\n')
(p/'node.txt').write_text(link+'\n')
# Ephemeral, loopback-only test listener with a random password; no permanent client service.
with socket.socket() as s:
    s.bind(('127.0.0.1',0)); port=s.getsockname()[1]
secret=secrets.token_hex(16)
client={'log':{'loglevel':'warning','access':'none'},'inbounds':[{'listen':'127.0.0.1','port':port,'protocol':'socks','settings':{'auth':'password','users':[{'user':'selftest','pass':secret}],'udp':False}}],'outbounds':[{'protocol':'vless','settings':{'address':'127.0.0.1','port':443,'id':uid,'encryption':'none','flow':'xtls-rprx-vision'},'streamSettings':{'network':'raw','security':'reality','realitySettings':{'serverName':domain,'fingerprint':'chrome','password':public,'shortId':sid,'spiderX':'/'}}}]}
(p/'client-test.json').write_text(json.dumps(client)+'\n')
(p/'test-port').write_text(str(port))
# curl reads proxy credentials from protected config, not from its command-line arguments.
(p/'curl-test.conf').write_text(f'proxy = "socks5h://127.0.0.1:{port}"\nproxy-user = "selftest:{secret}"\nnoproxy = ""\n')
PY
"$XRAY" run -test -config "$WORK/config.json"
install -o root -g xray -m 640 "$WORK/config.json" /usr/local/etc/xray/config.json
runuser -u xray -- "$XRAY" run -test -config /usr/local/etc/xray/config.json
install -d -m 755 /etc/systemd/system/xray.service.d
cat > /etc/systemd/system/xray.service.d/90-security.conf <<'EOF'
[Service]
User=xray
Group=xray
CapabilityBoundingSet=
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
UMask=0077
EOF
chmod 644 /etc/systemd/system/xray.service.d/90-security.conf
systemctl daemon-reload
systemctl enable --now xray
systemctl is-active --quiet xray
curl -q --noproxy '*' -fsS --max-time 20 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/" >/dev/null
log OK 'Xray service started and local HTTPS entry verified'
STEP='authenticated-self-test'
log RUN 'Testing authenticated VLESS connection locally (not an external reachability test)'
"$XRAY" run -test -config "$WORK/client-test.json"
"$XRAY" run -config "$WORK/client-test.json" > "$WORK/client-test.log" 2>&1 &
TEST_PID=$!
TEST_PORT=$(cat "$WORK/test-port")
for attempt in {1..20}; do
  kill -0 "$TEST_PID" 2>/dev/null || stop 'Temporary client failed to start.'
  if ss -H -lntp "sport = :$TEST_PORT" | grep -Fq "pid=$TEST_PID,"; then break; fi
  sleep 0.25
done
ss -H -lntp "sport = :$TEST_PORT" | grep -Fq "pid=$TEST_PID," || stop 'Temporary client listener was not verified.'
TEST_IP=$(curl -q --config "$WORK/curl-test.conf" -fsS --connect-timeout 10 --max-time 25 https://api.ipify.org) || stop 'Authenticated local VLESS test failed. Inspect Xray service; do not treat installation as complete.'
[[ "$TEST_IP" == "$PUBLIC_IP" ]] || stop 'Authenticated test returned unexpected egress IPv4.'
kill "$TEST_PID" 2>/dev/null || true
wait "$TEST_PID" 2>/dev/null || true
TEST_PID=''
log OK '本地 VLESS 认证及出口 IPv4 验证通过'
STEP='bbr'
log RUN 'Checking native TCP BBR support'
modprobe tcp_bbr 2>/dev/null || true
if sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
  sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control > /root/xray-network-before.txt
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' > /etc/sysctl.d/90-xray-bbr.conf
  chmod 644 /etc/sysctl.d/90-xray-bbr.conf
  if sysctl -p /etc/sysctl.d/90-xray-bbr.conf; then log OK 'BBR/FQ configured; existing qdisc may need a planned reboot'; else log WARN 'BBR application failed; inspect /etc/sysctl.d/90-xray-bbr.conf'; fi
else
  log WARN 'Kernel does not offer BBR; skipped. No kernel replacement.'
fi
STEP='finish'
systemctl is-active --quiet nginx
systemctl is-active --quiet xray
systemctl is-active --quiet certbot.timer
install -o root -g root -m 600 "$WORK/node.txt" /root/xray-node.txt
cat > "$WORK/vless" <<'VLESS_COMMAND'
#!/bin/bash
# Print the private node URI only to an authorized administrator.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if [[ $EUID != 0 ]]; then
  printf '%s\n' '请使用 sudo vless 获取自己的节点。' >&2
  exit 1
fi
if [[ ! -f /root/xray-node.txt || ! -s /root/xray-node.txt ]]; then
  printf '%s\n' 'STOP: 节点文件不存在，请检查安装状态。' >&2
  exit 1
fi
[[ $(stat -c '%u:%a' /root/xray-node.txt) == 0:600 && ! -L /root/xray-node.txt ]] || { printf '%s\n' 'STOP: 节点文件权限不安全。' >&2; exit 1; }
systemctl is-active --quiet xray || { printf '%s\n' 'STOP: Xray 服务未运行。请检查 systemctl status xray。' >&2; exit 1; }
# Fail closed if the saved address or authentication parameters no longer match configuration.
python3 - <<'PY'
import json, pathlib, sys, base64, subprocess
from urllib.parse import urlsplit, parse_qs
def public_from_private(private):
    raw=base64.urlsafe_b64decode(private+'=')
    if len(raw)!=32: raise ValueError('invalid key')
    pkcs8=bytes.fromhex('302e020100300506032b656e04220420')+raw
    der=subprocess.run(['/usr/bin/openssl','pkey','-inform','DER','-pubout','-outform','DER'],input=pkcs8,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,check=True).stdout
    prefix=bytes.fromhex('302a300506032b656e032100')
    if len(der)!=44 or not der.startswith(prefix): raise ValueError('unexpected key format')
    return base64.urlsafe_b64encode(der[len(prefix):]).decode().rstrip('=')
try:
    p=pathlib.Path('/root/xray-node.txt')
    uri=p.read_text().strip(); u=urlsplit(uri); q=parse_qs(u.query)
    domain=pathlib.Path('/root/vpn-domain.txt').read_text().strip()
    c=json.loads(pathlib.Path('/usr/local/etc/xray/config.json').read_text())
    inbound=next(i for i in c['inbounds'] if i.get('protocol')=='vless' and i.get('port')==u.port)
    r=inbound['streamSettings']['realitySettings']
    users=inbound['settings'].get('users',inbound['settings'].get('clients',[]))
    if not (u.scheme=='vless' and u.hostname==domain and q.get('sni')==[domain] and domain in r['serverNames'] and any(x['id']==u.username and x.get('flow')==q.get('flow',[''])[0] for x in users) and q.get('sid',[''])[0] in r['shortIds'] and q.get('pbk')==[public_from_private(r['privateKey'])]):
        raise ValueError('mismatch')
except (OSError,ValueError,KeyError,StopIteration,TypeError,IndexError,subprocess.SubprocessError):
    sys.exit('STOP: 保存的节点与服务端配置不一致，请检查域名及凭证。')
print(uri)
PY
VLESS_COMMAND
bash -n "$WORK/vless"
install -o root -g root -m 755 "$WORK/vless" /usr/local/bin/vless
/usr/local/bin/vless > /dev/null
printf '\n========== 服务器部署完成 ==========\n系统: Ubuntu %s LTS\n域名: %s\nSSH 端口: %s\n节点文件: /root/xray-node.txt\n' "$VERSION_ID" "$DOMAIN" "${SSH_PORTS[*]}"
printf '%s\n' '获取节点：vless（root 用户）或 sudo vless（普通管理员）' '请私下复制完整链接，不要截图或分享给无关人员。' '本机已进行 VLESS 认证测试，但外部可达性及客户端 TUN、DNS、IPv6、WebRTC、断网保护仍需实际验收。' '不要关闭证书验证。单台 VPS 不保证匿名，也不能隐藏自身公网 IP。'
if [[ -f /var/run/reboot-required ]]; then log WARN '系统更新需要计划重启；请先验证第二个 SSH 连接。'; fi
