#!/usr/bin/env bash
# V5.4 — Free Let's Encrypt certificates, automatic renewal only; dedicated Ubuntu 22.04/24.04/26.04 LTS x86_64 VPS.
# No embedded domains or credentials. Review before running as root.
set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
VERSION=5.4
# Keep the V5.2 state path deliberately for safe resume/maintenance compatibility.
STATE=/root/.personal-vpn-v52
WORK=''; STEP=preflight; TEST_PID=''; PROBE_FILE=''; TOKEN_TMP=''; PHASE=unknown
XRAY=/usr/local/bin/xray
WEBROOT=/var/www/personal-site
HTTP=/etc/nginx/conf.d/personal-site.conf
HTTPS=/etc/nginx/conf.d/personal-https.conf
HOOK=/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
LE_PRODUCTION=https://acme-v02.api.letsencrypt.org/directory
LE_STAGING=https://acme-staging-v02.api.letsencrypt.org/directory
log() { printf '\n[%s] %s\n' "$1" "$2"; }
stop() { log STOP "$*" >&2; exit 1; }
stop_test() { if [[ -n $TEST_PID ]]; then kill "$TEST_PID" 2>/dev/null || true; wait "$TEST_PID" 2>/dev/null || true; TEST_PID=''; fi; }
cleanup() { stop_test; if [[ -n $PROBE_FILE ]]; then rm -f -- "$PROBE_FILE"; fi; if [[ -n $TOKEN_TMP ]]; then rm -f -- "$TOKEN_TMP"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "\n[FAIL] step=%s line=%s。安装未完成；已保存的阶段可重新运行同一新版脚本继续。\n" "$STEP" "$LINENO" >&2' ERR
ACTION=install
case ${1:-} in --version) echo 'V5.4 Ubuntu 22.04 / 24.04 / 26.04 LTS (free ACME, automatic renewal)'; exit 0;; --resume|--resume-certificate|'') ;; --diagnose) ACTION=diagnose;; --repair-certificate) ACTION=repair;; *) stop '用法：bash 本脚本 [--resume|--resume-certificate|--diagnose|--repair-certificate|--version]' ;; esac
(( $# <= 1 )) || stop '参数过多。'
[[ $EUID == 0 ]] || stop '请使用 sudo bash。'
[[ -t 0 && -t 1 ]] || stop '请下载脚本再在交互终端执行，不要 curl | bash。'
. /etc/os-release
[[ $ID == ubuntu && $(uname -m) == x86_64 ]] || stop '仅支持 Ubuntu x86_64。'
case $VERSION_ID in 22.04|24.04|26.04) log OK "Ubuntu $VERSION_ID LTS";; *) stop '仅支持 22.04/24.04/26.04 LTS。';; esac
[[ -d /run/systemd/system ]] || stop '需要 systemd。'
log OK 'V5.4：Let’s Encrypt 证书签发及自动续签免费；Cloudflare Free 可用。无需购买 SSL 或升级 Cloudflare 套餐（VPS、域名费用另计）。' 
command -v ss >/dev/null && command -v flock >/dev/null || stop '缺少 iproute2/util-linux，请使用完整 VPS 镜像。'
exec 9>/root/.personal-vpn-install.lock
flock -n 9 || stop '已有安装进程运行。'
exists() { [[ -e $1 || -L $1 ]]; }
owned_file() { [[ -f $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]]; }
get_public_ip() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com; do
    if ip=$(curl -q --noproxy '*' -4fsS --proto '=https' --connect-timeout 8 --max-time 15 "$url") && [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then PUBLIC_IP=$ip; IP_ENDPOINT=$url; return 0; fi
  done
  return 1
}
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
# All editable input loops distinguish invalid input from explicit cancellation.
# EOF is handled as a real exit, not an endless retry.
ask() {
  local target=$1 prompt=$2 input
  if ! IFS= read -r -p "$prompt" input; then stop '输入已关闭，安全退出。'; fi
  if [[ ${input,,} == q ]]; then stop '用户选择退出；已完成的文件不会删除。'; fi
  printf -v "$target" '%s' "$input"
}
valid_domain() {
  [[ ${#1} -le 253 && "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}
valid_email() {
  [[ ${#1} -le 254 && "$1" =~ ^[A-Za-z0-9._%+!-]+@([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ && "$1" != -* && "$1" != .* && "$1" != *..* && "$1" != *.@* ]]
}
ask_domain() {
  while :; do
    ask DOMAIN '【域名】请输入本次服务器域名（如 vpn.example.com，不含 https://；Q 退出）: '
    DOMAIN=${DOMAIN,,}
    valid_domain "$DOMAIN" && return 0
    log WARN '域名格式无效，请重新输入；不要带协议、路径、端口或空格。'
  done
}
ask_email() {
  while :; do
    ask EMAIL '请输入 SSL 证书注册邮箱（Q 退出）: '
    valid_email "$EMAIL" && return 0
    log WARN '邮箱格式无效，请重新输入。仅检查常见邮箱格式，不验证邮箱是否真实存在。'
  done
}
confirm_yes() {
  local answer
  while :; do
    ask answer "$1 [YES=确认 / N=取消 / Q=退出]: "
    case "${answer,,}" in
      yes) return 0 ;;
      n|no) stop '用户取消，未继续执行。' ;;
      *) log WARN '输入无效，请输入 YES、N 或 Q。' ;;
    esac
  done
}
retry_menu() {
  local answer
  while :; do
    ask answer "$1 [R=修复后重试 / Q=退出]: "
    case "${answer,,}" in
      r) return 0 ;;
      *) log WARN '输入无效，请输入 R 或 Q。' ;;
    esac
  done
}
choose_ssh_ports() {
  local manual detected p valid_set
  while :; do
    PORT_LIST=$(detect_ssh_ports)
    mapfile -t SSH_PORTS < <(printf '%s\n' "$PORT_LIST" | sed '/^$/d')
    detected=$(awk '{print $4}' <<< "${SSH_CONNECTION:-}")
    valid_set=yes
    if (( ${#SSH_PORTS[@]} == 0 )); then
      valid_set=no
      log WARN '未识别到由 SSH 管理的监听端口，不能安全启用防火墙。'
    elif valid_port "$detected" && ! grep -Fxq "$detected" <<< "$PORT_LIST"; then
      valid_set=no
      log WARN '当前 SSH_CONNECTION 与实际监听不一致。请检查服务商控制台和 SSH 配置。'
    fi
    for p in "${SSH_PORTS[@]}"; do
      if [[ $p == 80 || $p == 443 || $p == 8443 ]]; then
        valid_set=no
        log WARN "SSH 端口 $p 与网站端口冲突，不能继续。"
      fi
    done
    if [[ $valid_set == yes ]]; then
      if (( ${#SSH_PORTS[@]} > 1 )); then
        log WARN "检测到多个 SSH 端口：${SSH_PORTS[*]}；将保留所有已验证端口。"
        confirm_yes '确认这些端口均需保留？'
      fi
      SSH_PORT=${SSH_PORTS[0]}
      if valid_port "$detected"; then SSH_PORT=$detected; fi
      log OK "SSH 端口自动识别并验证：${SSH_PORTS[*]}"
      return 0
    fi
    ss -lntp
    systemctl show ssh.socket -p Listen -p ActiveState 2>/dev/null || true
    /usr/sbin/sshd -T 2>/dev/null | awk '$1=="port" {print}' || true
    ask manual '输入实际 SSH 端口以重新验证，或 R 重新检测，Q 退出: '
    if [[ ${manual,,} == r ]]; then continue; fi
    if ! valid_port "$manual"; then log WARN '端口必须是 1 至 65535 的整数，请重新输入。'; continue; fi
    # A manually entered port never replaces verification of ownership.
    if ! grep -Fxq "$manual" <<< "$(detect_ssh_ports)"; then
      log WARN '仍无法确认此端口由 SSH 监听，请修复 SSH 配置后重试。'
    fi
  done
}
render_http_conf() {
  cat <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    root /var/www/personal-site;
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { try_files \$uri \$uri/ =404; }
}
EOF
}
check_dns() {
  local response_a response_aaaa
  if ! get_public_ip; then
    log WARN '无法检测公网出口 IPv4，请检查外网 HTTPS 连接。'; return 1
  fi
  if ! response_a=$(dig +time=5 +tries=2 +noall +comments +answer A "$DOMAIN") || ! response_aaaa=$(dig +time=5 +tries=2 +noall +comments +answer AAAA "$DOMAIN"); then
    log WARN 'DNS 查询失败，请检查域名解析或 DNS 网络。'; return 1
  fi
  if ! grep -q 'status: NOERROR,' <<< "$response_a" || ! grep -q 'status: NOERROR,' <<< "$response_aaaa"; then
    log WARN 'DNS 返回非 NOERROR，域名可能未生效或填写错误。'; return 1
  fi
  A_RECORDS=$(awk '$4=="A" {print $5}' <<< "$response_a" | sort -u)
  AAAA_RECORDS=$(awk '$4=="AAAA" {print $5}' <<< "$response_aaaa" | sort -u)
  printf '【域名】%s\nA 记录：%s\n服务器出口 IPv4：%s\nAAAA：%s\n' "$DOMAIN" "${A_RECORDS:-无}" "$PUBLIC_IP" "${AAAA_RECORDS:-无}"
  if [[ "$A_RECORDS" != "$PUBLIC_IP" ]]; then
    log WARN 'A 记录与出口 IPv4 不一致。本脚本支持单一 IPv4 直连；核对 A 记录是否填错、Cloudflare 是否 DNS only（灰云）、供应商是否采用不同入站/出口 IP 或 NAT。'; return 1
  fi
  if [[ -n "$AAAA_RECORDS" ]]; then
    log WARN '本版仅支持 IPv4 入站；请检查并移除本部署域名的 AAAA 记录后重试。'; return 1
  fi
  log OK "DNS 核对通过：$DOMAIN（尚未证明公网端口可达）"
}
# Find the closest DNS zone. Do not assume the last two labels are a zone.
# Delegated ACME CNAME/NS requires a compatible authenticator; do not guess.
query_dns() {
  DNS_ANSWER=$(dig +time=3 +tries=1 +noall +comments +answer "$1" "$2") || return 1
  grep -Eq 'status: (NOERROR|NXDOMAIN),' <<< "$DNS_ANSWER"
}
detect_dns_provider() {
  local candidate=$DOMAIN challenge="_acme-challenge.$DOMAIN" ns
  DNS_PROVIDER=unknown; DNS_ZONE=''; DNS_RECOMMENDED=http
  command -v dig >/dev/null || return 0
  query_dns CNAME "$challenge" || return 0
  if awk -v owner="$challenge." 'tolower($1)==tolower(owner)&&$4=="CNAME"{found=1} END{exit !found}' <<< "$DNS_ANSWER"; then
    DNS_PROVIDER=delegated; DNS_RECOMMENDED=choose; return 0
  fi
  query_dns NS "$challenge" || return 0
  if awk -v owner="$challenge." 'tolower($1)==tolower(owner)&&$4=="NS"{found=1} END{exit !found}' <<< "$DNS_ANSWER"; then
    DNS_PROVIDER=delegated; DNS_RECOMMENDED=choose; return 0
  fi
  while [[ $candidate == *.* ]]; do
    query_dns NS "$candidate" || return 0
    ns=$(awk -v owner="$candidate." 'tolower($1)==tolower(owner)&&$4=="NS"{print tolower($5)}' <<< "$DNS_ANSWER")
    if [[ -n $ns ]]; then
      DNS_ZONE=$candidate; DNS_PROVIDER=other
      if ! grep -Evq '\.ns\.cloudflare\.com\.$' <<< "$ns"; then DNS_PROVIDER=cloudflare; DNS_RECOMMENDED=cloudflare
      elif ! grep -Evq '\.digitalocean\.com\.$' <<< "$ns"; then DNS_PROVIDER=digitalocean; DNS_RECOMMENDED=digitalocean; fi
      return 0
    fi
    candidate=${candidate#*.}
  done
  return 0
}
certificate_recommendation() {
  detect_dns_provider
  # If HTTP has failed and no supported DNS API was identified, do not
  # silently switch to a non-renewable manual certificate.
  if [[ $DNS_RECOMMENDED == http && -n ${STATE:-} ]] && grep -Eiq 'timeout during connect|connection refused|connection timed out' "$STATE/last-staging.log" "$STATE/last-production.log" 2>/dev/null; then
    DNS_RECOMMENDED=choose
  fi
  printf '【域名】%s | DNS 平台：%s | 区域：%s | 推荐：%s\n' "$DOMAIN" "$DNS_PROVIDER" "${DNS_ZONE:-未确认}" "$DNS_RECOMMENDED"
  if [[ $DNS_RECOMMENDED == choose ]]; then log WARN '未识别可用的自动验证方式；请选择可授权的 DNS API 或可达的 HTTP-01。不自动切换到手工续期。'; fi
  if [[ $DNS_PROVIDER == delegated ]]; then log WARN 'ACME 验证名称存在 CNAME 或 NS 委派，自动插件可能不适用；需使用可管理实际验证记录的自动方式，否则保存进度退出。'; fi
  return 0
}
# State files contain data only and are never sourced as shell code.
put() { local key=$1; printf '%s\n' "$2" > "$STATE/.$key.new" && mv -fT "$STATE/.$key.new" "$STATE/$key" || stop "无法保存 $key 状态；检查磁盘和权限。"; }
get() { owned_file "$STATE/$1" && cat "$STATE/$1"; }
checkpoint() { put phase "$1" || stop '无法保存阶段，拒绝继续。'; PHASE=$1; }
# Never silently overwrite modified or unrelated configuration.
managed_install() {
  local src=$1 dest=$2 mode=$3 group=${4:-root} previous=${5:-} tmp
  if exists "$dest"; then
    owned_file "$dest" || { log WARN "拒绝覆盖不安全的文件 $dest"; return 1; }
    if cmp -s "$src" "$dest"; then chmod "$mode" "$dest" && chown "root:$group" "$dest"; return; fi
    if [[ -z $previous ]] || ! cmp -s "$previous" "$dest"; then log WARN "发现自定义或不明配置 $dest；不自动覆盖。"; return 1; fi
  fi
  tmp=$(mktemp "$(dirname "$dest")/.vpn-v52.XXXXXX") || return 1
  if install -o root -g "$group" -m "$mode" "$src" "$tmp" && mv -fT "$tmp" "$dest"; then return 0; fi
  rm -f "$tmp"; return 1
}
# Bounded transient retries and repair only recognized dpkg errors.
apt_retry() {
  local i rc=1 tmp
  tmp=$(mktemp /root/.vpn-apt.XXXXXX) || return 1
  for i in 1 2 3; do
    log RUN "APT 尝试 $i/3：$*（详细输出暂存在 root 临时日志）"
    if DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" > "$tmp" 2>&1; then tail -n 12 "$tmp"; rm -f "$tmp"; return 0; else rc=$?; fi
    tail -n 18 "$tmp" >&2
    if grep -Eiq 'dpkg was interrupted|dpkg --configure -a' "$tmp"; then
      log WARN '修复中断的 dpkg 配置（不会删除锁文件）。'; DEBIAN_FRONTEND=noninteractive dpkg --configure -a || true
    elif grep -Eiq 'unmet dependencies|broken packages' "$tmp"; then
      log WARN '尝试修复依赖，不允许自动移除软件包。'; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -y --no-remove -f install || true
    fi
    if (( i < 3 )); then sleep $((3*i)); fi
  done
  if [[ -d $STATE ]]; then install -m 600 "$tmp" "$STATE/last-apt.log" || true; fi
  rm -f "$tmp"; return "$rc"
}
retry_stage() {
  local name=$1; shift; STEP=$name
  while :; do
    log RUN "$name"
    if "$@"; then log OK "$name"; return 0; fi
    log WARN "$name 失败，尚未进入下一阶段。"
    case "$name" in *nginx*|setup) nginx -t 2>&1 || true; systemctl is-active nginx || true;; *xray*) systemctl is-active xray || true; journalctl -u xray -n 12 --no-pager 2>/dev/null || true;; esac
    retry_menu '修复当前提示的问题后重试，或退出保留进度。'
  done
}
show_diagnostics() {
  local d=${DOMAIN:-} p svc
  printf '\n=== 本机诊断（不读取节点或私钥） ===\n阶段: %s\n【域名】%s\n' "$PHASE" "${d:-未设置}"
  ip -br addr || true
  if command -v curl >/dev/null && get_public_ip; then printf '出口 IPv4: %s\n' "$PUBLIC_IP"; fi
  if valid_domain "$d" && command -v dig >/dev/null; then dig +time=3 +tries=1 +short A "$d" || true; dig +time=3 +tries=1 +short AAAA "$d" || true; certificate_recommendation; fi
  for p in 80 443 8443; do ss -lntp "sport = :$p" || true; done
  if command -v ufw >/dev/null; then ufw status verbose || true; fi
  for svc in nginx xray certbot.timer; do printf '%s: ' "$svc"; systemctl is-active "$svc" || true; done
  if command -v nginx >/dev/null; then nginx -t || true; fi
  if valid_domain "$d" && [[ -s /etc/letsencrypt/live/$d/fullchain.pem ]]; then openssl x509 -in "/etc/letsencrypt/live/$d/fullchain.pem" -noout -dates || true; fi
  printf '%s\n' '本机正常不代表公网可达；若外部 TCP 超时，检查供应商安全组、NAT 和端口映射。'
  if valid_domain "$d"; then printf 'Windows PowerShell 外部验证：\nTest-NetConnection %s -Port 80\nTest-NetConnection %s -Port 443\n' "$d" "$d"; fi
  printf '%s\n' '详细证书日志：/var/log/letsencrypt/letsencrypt.log（不要公开原始日志或凭证）。'
}
if [[ $ACTION == diagnose ]]; then
  DOMAIN=''; if owned_file /root/vpn-domain.txt; then DOMAIN=$(cat /root/vpn-domain.txt); fi
  if [[ -d $STATE && ! -L $STATE ]] && owned_file "$STATE/phase"; then PHASE=$(cat "$STATE/phase"); fi
  show_diagnostics; exit 0
fi
if exists "$STATE"; then
  [[ -d $STATE && ! -L $STATE && $(stat -c '%u:%a' "$STATE") == 0:700 ]] || stop '状态目录权限异常。'
  PHASE=$(get phase) || stop '状态文件缺失。'; DOMAIN=$(get domain) || stop '域名状态缺失。'; EMAIL=$(get email) || stop '邮箱状态缺失。'
  valid_domain "$DOMAIN" && valid_email "$EMAIL" || stop '保存的域名或邮箱异常。'
  case $PHASE in setup|certificate|https|renewal|xray-install|configuration|selftest|bbr|finish|complete) ;; *) stop '未知阶段。';; esac
  if exists /root/vpn-domain.txt; then owned_file /root/vpn-domain.txt && [[ $(cat /root/vpn-domain.txt) == "$DOMAIN" ]] || stop '域名与保存状态不一致。'; fi
  log OK "检测到已保存阶段：$PHASE；【域名】$DOMAIN"
  if [[ $PHASE == complete && $ACTION != repair ]]; then show_diagnostics; printf '%s\n' '已有完整部署，不重复安装。获取链接：sudo vless；证书维护：sudo vless-cert-renew；旧证书若不是自动续期模式，请重新执行本脚本 --repair-certificate。'; exit 0; fi
  WORK=$STATE/work
  [[ -d $WORK && ! -L $WORK && $(stat -c '%u:%a' "$WORK") == 0:700 ]] || stop '工作目录异常。'
  if [[ $ACTION == repair ]]; then
    [[ $PHASE == complete ]] || stop '安装未完成，请直接重新运行安装脚本，不使用修复模式。'
    confirm_yes '只修复现有网站证书，不重新安装、不修改节点凭证；确认？'
  else confirm_yes '确认继续本次未完成安装？'; fi
else
  [[ $ACTION != repair ]] || stop '未发现已完成的 V5.2 安装状态。'
  for p in /usr/local/bin/vless /usr/local/bin/vless-cert-renew /usr/local/bin/xray /usr/local/etc/xray /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d /root/xray-node.txt /root/xray-network-before.txt "$HTTPS" "$HOOK" /etc/sysctl.d/90-xray-bbr.conf; do
    if exists "$p"; then stop "已有 Xray 或未知后期配置：$p；不覆盖。仅自动接续 V5/V5.1 HTTP 证书阶段。"; fi
  done
  if command -v xray >/dev/null || command -v vless >/dev/null; then stop '已经存在 Xray/VLESS，不覆盖。'; fi
  for p in 443 8443; do [[ -z $(ss -H -lnt "sport = :$p") ]] || stop "TCP $p 已被占用。"; done
  ADOPT=no
  if exists /root/vpn-domain.txt || exists "$HTTP" || exists "$WEBROOT"; then
    for p in /root/vpn-domain.txt /root/vpn-ssh-port.txt "$HTTP" "$WEBROOT/index.html" /etc/apt/apt.conf.d/52-personal-security; do owned_file "$p" || stop "旧部署文件缺失/权限异常：$p"; done
    DOMAIN=$(cat /root/vpn-domain.txt); valid_domain "$DOMAIN" || stop '旧域名无效。'
    [[ $(render_http_conf) == "$(cat "$HTTP")" ]] || stop '旧网站配置与 V5/V5.1 模板不同，不覆盖。'
    ADOPT=yes; log OK "自动识别 V5/V5.1 证书阶段；【域名】$DOMAIN"
  else
    for p in /root/vpn-ssh-port.txt /etc/apt/apt.conf.d/52-personal-security; do if exists "$p"; then stop "不明旧配置：$p"; fi; done
    [[ -z $(ss -H -lnt 'sport = :80') ]] || stop '80 端口已占用，不自动停止未知服务。'
    ask_domain
  fi
  ask_email; choose_ssh_ports
  printf '\n【域名】%s\nSSH：%s\n' "$DOMAIN" "${SSH_PORTS[*]}"
  printf '%s\n' '确保域名归你管理、供应商允许部署私人网络；证书条款：https://letsencrypt.org/repository/'
  confirm_yes '确认安装并接受证书服务条款？'
  retry_stage prerequisites apt_retry update
  retry_stage dns-tools apt_retry -y install curl ca-certificates dnsutils
  while ! check_dns; do
    if [[ $ADOPT == yes ]]; then retry_menu '修正原域名解析后再检查。'
    else
      ask a 'R=重新检查 / D=重新输入域名 / Q=退出: '
      case ${a,,} in r) ;; d) ask_domain;; *) log WARN '输入无效。';; esac
    fi
  done
  # Publish the state directory atomically; a power interruption cannot leave a half-created live state.
  STAGED=$(mktemp -d /root/.personal-vpn-v52.new.XXXXXX)
  mkdir -m 700 "$STAGED/work"
  printf '%s\n' "$DOMAIN" > "$STAGED/domain"; printf '%s\n' "$EMAIL" > "$STAGED/email"; printf '%s\n' "$ADOPT" > "$STAGED/adopted"; printf '%s\n' auto > "$STAGED/cert-mode"; printf '%s\n' setup > "$STAGED/phase"
  mv -T "$STAGED" "$STATE"; WORK=$STATE/work; PHASE=setup
fi
ADOPT=$(get adopted) || stop '缺少来源状态。'
CERT_MODE=$(get cert-mode) || stop '缺少验证方式。'
case $CERT_MODE in auto|http|cloudflare|digitalocean|manual|existing) ;; *) stop '未知验证方式。';; esac
CERT_DIR=/etc/letsencrypt/live/$DOMAIN
while ! check_dns; do retry_menu '【域名】修正 DNS 后重试。'; done
setup_stage() {
  local avail
  avail=$(df -Pk / | awk 'NR==2{print $4}') || return 1
  if [[ $avail =~ ^[0-9]+$ ]] && (( avail < 1048576 )); then log WARN '根分区剩余不到 1GB，先在服务商面板扩容或清理自己的无用文件；脚本不会自动删除用户数据。'; return 1; fi
  apt_retry update || return 1
  apt_retry -y install nginx certbot ufw curl ca-certificates unzip openssl dnsutils iproute2 python3 unattended-upgrades || return 1
  if [[ $ADOPT == no && ! -f $STATE/upgrade-ok ]]; then apt_retry -y upgrade || return 1; put upgrade-ok yes || return 1; fi
  choose_ssh_ports
  local p
  for p in "${SSH_PORTS[@]}"; do ufw allow "$p/tcp" || return 1; done
  ufw allow 80/tcp && ufw allow 443/tcp || return 1
  if ! ufw status | grep -q '^Status: active'; then
    confirm_yes '开启 UFW 前，请确认有可用的供应商控制台、SSH 端口已放行。'
    ufw default deny incoming && ufw default allow outgoing && ufw --force enable || return 1
  fi
  ufw status verbose || return 1
  printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' 'Unattended-Upgrade::Automatic-Reboot "false";' > "$WORK/apt-security" || return 1
  managed_install "$WORK/apt-security" /etc/apt/apt.conf.d/52-personal-security 644 || return 1
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer || return 1
  printf '%s\n' "$DOMAIN" > "$WORK/domain" || return 1
  managed_install "$WORK/domain" /root/vpn-domain.txt 600 || return 1
  printf '%s\n' "${SSH_PORTS[@]}" > /root/vpn-ssh-port.txt && chmod 600 /root/vpn-ssh-port.txt || return 1
  install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge" || return 1
  if ! exists "$WEBROOT/index.html"; then
    printf '%s\n' '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Personal Website</title><h1>Personal Website</h1><p>A personal space for notes and projects.</p></html>' > "$WORK/index.html" || return 1
    managed_install "$WORK/index.html" "$WEBROOT/index.html" 644 || return 1
  else owned_file "$WEBROOT/index.html" || return 1; fi
  render_http_conf > "$WORK/http.conf" || return 1
  managed_install "$WORK/http.conf" "$HTTP" 644 || return 1
  nginx -t && systemctl enable --now nginx && systemctl reload nginx || return 1
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || true) != yes ]]; then timedatectl set-ntp true 2>/dev/null || true; log WARN '时间同步未确认；TLS 错误时检查系统时间。'; fi
  return 0
}
if [[ $PHASE == setup ]]; then retry_stage setup setup_stage; checkpoint certificate; fi
certificate_valid() {
  local a b
  [[ -s $CERT_DIR/fullchain.pem && -s $CERT_DIR/privkey.pem && -s $CERT_DIR/cert.pem && -s $CERT_DIR/chain.pem ]] || return 1
  openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -untrusted "$CERT_DIR/chain.pem" "$CERT_DIR/cert.pem" >/dev/null 2>&1 || return 1
  a=$(openssl x509 -in "$CERT_DIR/fullchain.pem" -pubkey -noout 2>/dev/null) || return 1
  b=$(openssl pkey -in "$CERT_DIR/privkey.pem" -pubout 2>/dev/null) || return 1
  [[ -n $a && $a == "$b" ]]
}
renew_auth() { awk -F ' *= *' '$1=="authenticator" {print $2; exit}' "/etc/letsencrypt/renewal/$DOMAIN.conf" 2>/dev/null; }
renew_server() { awk -F ' *= *' '$1=="server" {print $2; exit}' "/etc/letsencrypt/renewal/$DOMAIN.conf" 2>/dev/null; }
automatic_renewal_config() {
  local auth server
  auth=$(renew_auth || true); server=$(renew_server || true)
  case "$auth" in webroot|dns-cloudflare|dns-digitalocean) ;; *) return 1;; esac
  # Certbot defaults to Let's Encrypt when no server is recorded. The dry-run
  # is explicitly pinned to staging; new issuance is pinned to production.
  [[ -z $server || $server == "$LE_PRODUCTION" ]]
}
http_probe() {
  local name data body
  # Repair local service and rules only; never disable UFW or provider restrictions.
  ufw allow 80/tcp || return 1
  if ! exists "$HTTP"; then
    log WARN '缺少脚本管理的 HTTP 配置，恢复本次安装的已知模板。'
    if [[ -s $WORK/redirect.conf ]]; then managed_install "$WORK/redirect.conf" "$HTTP" 644 || return 1
    else render_http_conf > "$WORK/http.conf" && managed_install "$WORK/http.conf" "$HTTP" 644 || return 1; fi
  fi
  nginx -t && systemctl enable --now nginx && systemctl reload nginx || return 1
  install -d -m 755 "$WEBROOT/.well-known/acme-challenge" || return 1
  name="preflight-$(openssl rand -hex 12)"; data="acme-check-$(openssl rand -hex 16)"
  PROBE_FILE="$WEBROOT/.well-known/acme-challenge/$name"
  printf '%s\n' "$data" > "$PROBE_FILE" && chmod 644 "$PROBE_FILE" || return 1
  if body=$(curl -q --noproxy '*' -fsS --max-time 10 --resolve "$DOMAIN:80:127.0.0.1" "http://$DOMAIN/.well-known/acme-challenge/$name") && [[ $body == "$data" ]]; then
    rm -f "$PROBE_FILE"; PROBE_FILE=''; log OK '本机 ACME 文件验证通过；公网需由 CA 验证。'; return 0
  fi
  rm -f "$PROBE_FILE"; PROBE_FILE=''
  log WARN '本机 ACME 路径失败。请检查 Nginx 配置；可切换 DNS 验证。'; return 1
}
choose_certificate_mode() {
  local a
  while :; do
    printf '\n【域名】%s | 免费证书与自动续签（仅自动模式）\n' "$DOMAIN"
    certificate_recommendation
    printf '%s\n' '回车 / A  使用当前推荐方式' '1 / R  HTTP-01（免费自动续签，需公网 TCP 80）' '2      DNS-01 Cloudflare API（免费自动续签，无需公网 80）' '3      DNS-01 DigitalOcean API（证书免费自动续签，需已有 DNS 服务）' 'E      重新填写邮箱' 'D      诊断端口和 DNS' 'Q      退出，保存进度'
    ask a "输入操作（回车=$DNS_RECOMMENDED）: "
    case ${a,,} in
      ''|a) if [[ $DNS_RECOMMENDED == choose ]]; then log WARN '无法自动确认适用模式，请选择 1、2 或 3。'; continue; fi; CERT_MODE=$DNS_RECOMMENDED;;
      1|r) CERT_MODE=http;; 2) CERT_MODE=cloudflare;; 3) CERT_MODE=digitalocean;;
      4) log WARN 'V5.4 不提供手工 TXT 模式：它无法满足自动续签要求。请选择可用的自动方式。'; continue;;
      e) ask_email; put email "$EMAIL"; continue;; d) show_diagnostics; continue;; *) log WARN '无效输入，请重试。'; continue;;
    esac
    put cert-mode "$CERT_MODE"; return 0
  done
}
# Normalize common single-line clipboard wrappers without printing the secret.
# Never evaluate pasted text as shell code or accept an entire curl command.
normalize_api_token() {
  local v=$1 dest=$2
  v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}
  if [[ $v == \"*\" || $v == \'*\' ]]; then v=${v:1:${#v}-2}; fi
  if [[ ${v,,} == bearer[[:space:]]* ]]; then v=${v:7}; fi
  v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}
  printf -v "$dest" '%s' "$v"
}
valid_api_token() { [[ "$1" =~ ^[A-Za-z0-9._~+/-]{16,512}={0,2}$ ]]; }
cloudflare_token_help() {
  printf '%s\n' 'Cloudflare 免费 API Token（不是付费证书）：https://dash.cloudflare.com/profile/api-tokens' 'Create Token → Edit zone DNS 模板；Zone DNS Edit/Write + Zone Zone Read；Zone Resources 仅选指定区域。' '只复制生成的 Token 字符串，不是 Token 名称、Token ID、Zone ID、邮箱、Global API Key 或整段 curl 命令。' '令牌仅需创建一次；要持续自动续签，请确保令牌权限与有效期持续有效。不要将令牌上传 GitHub 或截图分享。'
  printf '本次需授权 DNS 区域：%s\n' "${DNS_ZONE:-请按实际 DNS 后台确认}"
}
# Read-only Cloudflare API check. No secrets in argv, logs or environment.
# Scope check does not prove DNS Write; the staging ACME transaction tests that.
cloudflare_scope_check() {
  python3 - "$1" "$2" <<'PY_CF'
import json, pathlib, re, sys, urllib.error, urllib.parse, urllib.request
path, zone = sys.argv[1:]
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
try:
    token = pathlib.Path(path).read_text().split('=',1)[1].strip()
    if not re.fullmatch(r'[A-Za-z0-9._~+/-]{16,512}={0,2}',token):
        sys.exit(2)
    req = urllib.request.Request('https://api.cloudflare.com/client/v4/zones?' + urllib.parse.urlencode({'name':zone,'per_page':5}),headers={'Authorization':'Bearer '+token,'Accept':'application/json'})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    with opener.open(req, timeout=15) as response:
        payload=json.load(response)
    if not payload.get('success') or not any(z.get('name','').lower()==zone.lower() and z.get('status')=='active' for z in payload.get('result',[])):
        print('[WARN] Token 无法读取目标活动 Zone；检查 Zone Read 权限、范围和域名是否已激活。',file=sys.stderr)
        sys.exit(2)
except urllib.error.HTTPError as e:
    print(f'[WARN] Cloudflare API HTTP {e.code}（不输出凭证或响应正文）。',file=sys.stderr)
    sys.exit(2 if e.code in (400,401,403) else 3)
except (OSError, ValueError, TypeError, KeyError, IndexError):
    print('[WARN] 无法完成 Cloudflare API 读取检查；检查外网 HTTPS 或凭证格式。',file=sys.stderr)
    sys.exit(3)
print('[OK] Cloudflare Zone 读取权限通过；DNS 写权限仍由测试签发验证。')
PY_CF
}
prepare_plugin() {
  local provider=$1 key token path a temp delay rc selected force_new=no net_choice
  certificate_recommendation
  case $provider in
    cloudflare) key=dns_cloudflare_api_token; cloudflare_token_help;;
    digitalocean) key=dns_digitalocean_token; echo 'DigitalOcean API → Tokens；授权 DNS domain read/create/delete。证书免费，需已有 DNS 服务。';;
    *) return 1;;
  esac
  echo 'Token 不回显；不要输入全局 API Key。H 查看帮助，B 返回菜单，Q 保存进度退出。'
  install -d -m 700 /etc/letsencrypt/personal-vpn-credentials || return 1
  path="/etc/letsencrypt/personal-vpn-credentials/$DOMAIN.$provider.ini"
  if ! certbot plugins 2>/dev/null | grep -F "dns-$provider" >/dev/null; then
    apt_retry -y install "python3-certbot-dns-$provider" || { log WARN 'DNS 插件安装失败，可重试或选择另一种自动模式。'; return 1; }
    certbot plugins 2>/dev/null | grep -F "dns-$provider" >/dev/null || { log WARN 'Certbot 未加载所需 DNS 插件；请核对 Certbot 来源。'; return 1; }
  else log OK 'DNS 插件已安装，跳过重复安装。'; fi
  while :; do
    a=n; selected=$path; temp=''
    if exists "$path"; then
      owned_file "$path" && [[ $(stat -c %a "$path") == 600 ]] || { log WARN '凭证文件权限异常；不自动覆盖。'; return 1; }
      if [[ $force_new == no ]]; then
        while :; do ask a '回车/U=使用已保存 Token / N=重新输入 / B=返回菜单 / Q=退出: '; case ${a,,} in ''|u|n) break;; b) return 1;; *) log WARN '无效输入。';; esac; done
      fi
    fi
    if [[ ${a,,} == n ]]; then
      while :; do
        if ! IFS= read -r -s -p '粘贴免费 API Token（不显示内容；H 帮助 / B 返回 / Q 退出）: ' token; then echo; stop '输入关闭。'; fi; echo
        normalize_api_token "$token" token
        case ${token,,} in
          b) unset token; return 1;; q) unset token; stop '已保存进度。';;
          h|'') unset token; if [[ $provider == cloudflare ]]; then cloudflare_token_help; else echo '只复制已生成的 API Token。'; fi; continue;;
        esac
        if valid_api_token "$token"; then break; fi
        unset token
        log WARN '未识别到 Token 字符串。请从 API Token 创建成功页面复制实际密钥（不是 URL、名称或 ID）。输入 H 查看帮助，可继续重输。'
      done
      temp=$(mktemp /etc/letsencrypt/personal-vpn-credentials/.token.XXXXXX) || return 1
      TOKEN_TMP=$temp
      if ! printf '%s = %s\n' "$key" "$token" > "$temp" || ! chmod 600 "$temp"; then unset token; rm -f "$temp"; return 1; fi
      unset token
      selected=$temp
    fi
    if [[ $provider == cloudflare && $DNS_PROVIDER == cloudflare && -n $DNS_ZONE ]]; then
      rc=0
      while :; do
        if cloudflare_scope_check "$selected" "$DNS_ZONE"; then rc=0; break; else rc=$?; fi
        if [[ $rc == 2 ]]; then
          log WARN 'Token 权限/范围无效。请重新生成或调整权限；本次会要求输入新 Token，不会反复使用已知无效凭证。'
          force_new=yes; break
        fi
        log WARN 'Cloudflare API 暂不可达；不需要再次复制 Token。'
        while :; do
          ask net_choice 'R=用同一 Token 重试网络 / N=重新输入 Token / B=返回菜单 / Q=退出: '
          case ${net_choice,,} in r|n|b) break;; *) log WARN '无效输入。';; esac
        done
        case ${net_choice,,} in r) continue;; n) force_new=yes; break;; b) [[ -z $temp ]] || rm -f -- "$temp"; TOKEN_TMP=''; return 1;; esac
      done
      if (( rc != 0 )); then [[ -z $temp ]] || rm -f -- "$temp"; TOKEN_TMP=''; continue; fi
    fi
    if [[ -n $temp ]] && ! mv -fT "$temp" "$path"; then rm -f "$temp"; return 1; fi
    TOKEN_TMP=''
    break
  done
  delay=$(get "delay-$provider" 2>/dev/null || true); delay=${delay:-120}
  if ! [[ $delay =~ ^[1-9][0-9]{0,3}$ ]] || (( 10#$delay < 30 || 10#$delay > 1800 )); then delay=120; fi
  log OK "DNS 自动传播等待：${delay}s（无需手动填写）；续签使用保存的受限凭证。"
  CERT_ARGS+=("--dns-$provider" "--dns-$provider-credentials" "$path" "--dns-$provider-propagation-seconds" "$delay" --non-interactive)
  return 0
}
prepare_cert_args() {
  CERT_ARGS=(certonly --agree-tos --email "$EMAIL" -d "$DOMAIN" --cert-name "$DOMAIN")
  case $CERT_MODE in
    http) http_probe || return 1; CERT_ARGS+=(--non-interactive --webroot -w "$WEBROOT");;
    cloudflare|digitalocean) prepare_plugin "$CERT_MODE" || return 1;;
    manual) log WARN '旧手工验证不能自动续签，请切换到自动方式。'; return 1;;
    *) return 1;;
  esac
}
rate_limited() { grep -Eiq 'rate.?limit|too many (failed|certificates|requests|new orders)|retry after' "$1"; }
cert_hint() {
  if grep -Eiq 'timeout during connect|connection refused|connection timed out' "$1"; then log WARN '公网连接失败：本机正常时优先选 DNS-01。443 仍需公网可达。'
  elif grep -Eiq 'invalid access token|invalid api token|unable to determine zone_id|authentication error|invalid request headers|permission denied|insufficient permissions' "$1"; then log WARN 'DNS API 权限或 Token 异常；重选 DNS API 模式后可输入新的 Token。'
  elif grep -Eiq 'NXDOMAIN|SERVFAIL|DNS problem|no valid IP addresses|CAA' "$1"; then log WARN 'DNS/CAA 错误：检查域名、权威解析、DNSSEC、CAA 是否允许 Let’s Encrypt。'
  elif grep -Eiq 'unauthorized|invalid response|404|403' "$1"; then log WARN '验证内容或权限错误：检查 webroot、DNS Token 权限及 TXT 传播。'
  else log WARN '证书验证失败；请按当前 Certbot 输出选择重试或切换验证方式。'; fi
}
run_certbot() {
  local out=$1 rc=0; shift
  if [[ $CERT_MODE == manual ]]; then
    # Keep both stdin and stdout attached to terminal for Certbot manual prompts.
    certbot "$@" || rc=$?
    # Store only a bounded, private copy of the log for diagnosis, not display.
    if [[ -f /var/log/letsencrypt/letsencrypt.log ]]; then tail -n 180 /var/log/letsencrypt/letsencrypt.log > "$out"; else printf 'manual certbot exit %s\n' "$rc" > "$out"; fi
    return "$rc"
  else
    certbot "$@" 2>&1 | tee "$out"
  fi
}
production_guard() {
  local now prev
  now=$(date +%s); prev=$(get last-production-at 2>/dev/null || true)
  if [[ $prev =~ ^[0-9]+$ ]] && (( now - prev < 300 )); then log WARN '上次正式申请距今不足 5 分钟；请稍后重新执行，遵守实际 CA 限额。'; return 1; fi
  if exists "$STATE/rate-limit"; then
    log WARN "CA 此前明确返回限额，请阅读 $STATE/last-production.log 并遵守 Retry-After。"
    confirm_yes '确认已超过证书机构要求的等待时间？'; rm -f "$STATE/rate-limit" || return 1
  fi
  return 0
}
issue_certificate() {
  local force=${1:-no} failures=0 dns_retry=0 delay; local -a extra
  while :; do
    if ! check_dns; then retry_menu '修正本域名 DNS 后重试。'; continue; fi
    if [[ $force == no ]] && certificate_valid; then
      if automatic_renewal_config; then
        case $(renew_auth || true) in webroot) CERT_MODE=http;; dns-cloudflare) CERT_MODE=cloudflare;; dns-digitalocean) CERT_MODE=digitalocean;; esac
        put cert-mode "$CERT_MODE"; log OK '复用已有有效证书（已核对信任链、域名与私钥）；稍后验证自动续签。'; return 0
      fi
      log WARN '已有有效证书，但不属于本脚本支持的免费自动续签方式。保留现有证书，直至新证书签发成功。'
      confirm_yes '确认切换至自动验证并重新签发？（免费，但占用 CA 签发额度）'
      force=yes; CERT_MODE=auto
    fi
    if [[ $CERT_MODE == manual || $CERT_MODE == existing ]]; then CERT_MODE=auto; fi
    if [[ $CERT_MODE == auto ]]; then
      certificate_recommendation
      if [[ $DNS_RECOMMENDED == choose ]]; then choose_certificate_mode
      else CERT_MODE=$DNS_RECOMMENDED; put cert-mode "$CERT_MODE"; log OK "自动选择证书方式：$CERT_MODE（免费自动续签）"; fi
    fi
    if ! prepare_cert_args; then choose_certificate_mode; continue; fi
    log RUN '先测试证书验证，再正式申请。'
    if ! run_certbot "$STATE/last-staging.log" "${CERT_ARGS[@]}" --server "$LE_STAGING" --dry-run; then
      cert_hint "$STATE/last-staging.log"
      if rate_limited "$STATE/last-staging.log"; then stop '测试环境也有限额；按 CA 提示等待，已保存进度。'; fi
      if [[ $CERT_MODE == cloudflare || $CERT_MODE == digitalocean ]] && (( dns_retry == 0 )) && grep -Eiq 'incorrect TXT record|no TXT record found|TXT.*not found' "$STATE/last-staging.log"; then
        delay=$(get "delay-$CERT_MODE" 2>/dev/null || true); delay=${delay:-120}
        if [[ $delay == 120 ]]; then
          dns_retry=1; put "delay-$CERT_MODE" 300
          log WARN 'TXT 可能传播缓慢；下次测试自动等待 300 秒。可复用原 Token。'
          continue
        fi
      fi
      choose_certificate_mode; continue
    fi
    log OK '外部 staging 验证通过。'
    if ! production_guard; then retry_menu '等待冷却时间结束后再重试（Q 保留进度退出）。'; continue; fi
    if [[ $force == yes ]]; then extra=(--force-renewal); else extra=(--keep-until-expiring); fi
    put last-production-at "$(date +%s)"
    if run_certbot "$STATE/last-production.log" "${CERT_ARGS[@]}" --server "$LE_PRODUCTION" "${extra[@]}" && certificate_valid && automatic_renewal_config; then
      rm -f "$STATE/last-production-at" "$STATE/rate-limit"; put cert-mode "$CERT_MODE"; log OK '正式证书校验通过。'; return 0
    fi
    failures=$((failures+1)); cert_hint "$STATE/last-production.log"
    if rate_limited "$STATE/last-production.log"; then put rate-limit yes; stop 'CA 限额，保留进度。按日志指定时间等待后再运行。'; fi
    if (( failures >= 2 )); then stop '本次正式签发失败两次；保留进度与冷却记录，避免连续消耗额度。'; fi
    choose_certificate_mode
  done
}
if [[ $PHASE == certificate ]]; then
  STEP=certificate
  # Migrate unfinished installs once to V5.4's automatic-only defaults.
  if ! exists "$STATE/v54-default-set"; then
    if [[ $CERT_MODE == http || $CERT_MODE == manual || $CERT_MODE == existing ]] && ! certificate_valid; then
      certificate_recommendation
      if [[ $DNS_RECOMMENDED != http || $CERT_MODE != http ]]; then CERT_MODE=auto; put cert-mode auto; log OK '旧验证方式已升级为免费自动续签模式；保留安装进度。'; fi
    fi
    put v54-default-set yes
  fi
  issue_certificate no; checkpoint https
fi
https_stage() {
  local nv tls
  if ! certificate_valid; then issue_certificate no || return 1; fi
  nv=$(nginx -v 2>&1 | sed -nE 's/.*nginx\/([0-9.]+).*/\1/p') || return 1
  [[ -n $nv ]] || return 1
  if dpkg --compare-versions "$nv" ge 1.25.1; then tls=$'listen 127.0.0.1:8443 ssl;\n    http2 on;'; else tls='listen 127.0.0.1:8443 ssl http2;'; fi
  cat > "$WORK/https.conf" <<EOF
server {
    ${tls}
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
  render_http_conf > "$WORK/http.conf" || return 1
  cat > "$WORK/redirect.conf" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    root /var/www/personal-site;
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { return 301 https://${DOMAIN}\$request_uri; }
}
EOF
  managed_install "$WORK/https.conf" "$HTTPS" 644 || return 1
  managed_install "$WORK/redirect.conf" "$HTTP" 644 root "$WORK/http.conf" || return 1
  nginx -t && systemctl enable --now nginx && systemctl reload nginx || return 1
  curl -q --noproxy '*' -fsS --max-time 15 --resolve "$DOMAIN:8443:127.0.0.1" "https://$DOMAIN:8443/" >/dev/null || return 1
}
if [[ $PHASE == https ]]; then retry_stage https-nginx https_stage; checkpoint renewal; fi
renewal_stage() {
  local a
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy || return 1
  printf '%s\n' '#!/bin/sh' '/usr/sbin/nginx -t && /usr/bin/systemctl reload nginx' > "$WORK/reload-nginx.sh" || return 1
  managed_install "$WORK/reload-nginx.sh" "$HOOK" 700 || return 1
  while :; do
    if ! automatic_renewal_config; then
      log WARN '现有证书尚未配置受支持的自动续签方式，不能完成 V5.4 验收。'
      confirm_yes '确认通过免费自动验证方式重新签发？'
      choose_certificate_mode; issue_certificate yes || return 1
    fi
    systemctl enable --now certbot.timer && systemctl is-enabled --quiet certbot.timer && systemctl is-active --quiet certbot.timer || return 1
    if certbot renew --cert-name "$DOMAIN" --server "$LE_STAGING" --dry-run; then
      "$HOOK" || return 1
      put auto-renew-tested "$(renew_auth)" || return 1
      log OK '免费自动续签模拟通过：定时器已启用且运行中；续签后自动重载 Nginx。'; return 0
    fi
    while :; do
      ask a '续期失败：R=重试 / M=切换验证方式（测试后正式重签） / D=诊断 / Q=保留进度退出: '
      case ${a,,} in r) break;; d) show_diagnostics;; m) confirm_yes '切换方式可能消耗一次正式签发额度，确认？'; choose_certificate_mode; issue_certificate yes || return 1; "$HOOK" || return 1; break;; *) log WARN '无效输入。';; esac
    done
  done
}
if [[ $ACTION == repair ]]; then
  STEP=certificate-repair
  log RUN '已有证书维护：先尝试原有方式续期；若失败或要换方式，提供证书验证菜单。'
  local_choice=''
  while :; do
    ask local_choice 'R=尝试原方式续期 / M=切换验证方式并重签 / Q=退出: '
    case ${local_choice,,} in
      r) if certbot renew --cert-name "$DOMAIN" && certificate_valid; then break; else log WARN '原方式续期未成功，可选 M 切换。'; fi ;;
      m) confirm_yes '仅在测试成功后正式重签，可能消耗签发额度。确认？'; choose_certificate_mode; issue_certificate yes; break ;;
      *) log WARN '无效输入。';;
    esac
  done
  retry_stage renewal renewal_stage
  "$HOOK"
  curl -q --noproxy '*' -fsS --max-time 15 --resolve "$DOMAIN:8443:127.0.0.1" "https://$DOMAIN:8443/" >/dev/null
  log OK '网站证书维护完成；未改变节点密钥。'; exit 0
fi
if [[ $PHASE == renewal ]]; then retry_stage renewal renewal_stage; checkpoint xray-install; fi
xray_install_stage() {
  # The initial guard rejected pre-existing Xray; only resume our own installation stage.
  if [[ -x $XRAY && -f /etc/systemd/system/xray.service && -s /usr/local/share/xray/geoip.dat && -s /usr/local/etc/xray/config.json ]] && id xray >/dev/null 2>&1 && "$XRAY" version >/dev/null 2>&1; then
    log OK '检测到本次安装的 Xray 程序，复用。'
  else
    if ! curl -q --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 15 --max-time 180 https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh -o "$WORK/install-release.sh"; then
      log WARN '尝试项目官方 GitHub 下载入口。'
      curl -q --proto '=https' --proto-redir '=https' -fL --retry 2 --connect-timeout 15 --max-time 180 https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$WORK/install-release.sh" || return 1
    fi
    [[ -s $WORK/install-release.sh ]] && bash -n "$WORK/install-release.sh" || return 1
    # In case official installation was interrupted after copying the executable, force repair only within this managed phase.
    if [[ -x $XRAY ]]; then
      env -u DAT_PATH -u JSON_PATH -u JSONS_PATH bash "$WORK/install-release.sh" install --force --without-logfiles || return 1
    else
      env -u DAT_PATH -u JSON_PATH -u JSONS_PATH bash "$WORK/install-release.sh" install --without-logfiles || return 1
    fi
  fi
  [[ -x $XRAY ]] && "$XRAY" version && id xray >/dev/null && [[ $(id -u xray) != 0 && $(id -g xray) != 0 ]] || return 1
  systemctl stop xray || return 1
  [[ -z $(ss -H -lnt 'sport = :443') ]] || { log WARN '443 被其他服务占用，不自动停止未知服务。'; return 1; }
  if exists /usr/local/etc/xray/config.json && ! exists "$WORK/official-config.json"; then
    owned_file /usr/local/etc/xray/config.json || return 1
    # Accept only the default empty config from official installer, not an unrelated active config.
    python3 - /usr/local/etc/xray/config.json <<'PY_BASE'
import json,sys,pathlib
c=json.loads(pathlib.Path(sys.argv[1]).read_text())
if not isinstance(c,dict) or c.get('inbounds') or c.get('outbounds'):
    raise SystemExit('STOP: existing nonempty Xray config')
PY_BASE
    [[ $? == 0 ]] || return 1
    install -m 600 /usr/local/etc/xray/config.json "$WORK/official-config.json" || return 1
  fi
  return 0
}
if [[ $PHASE == xray-install ]]; then retry_stage xray-install xray_install_stage; checkpoint configuration; fi
configuration_stage() {
  if ! exists "$WORK/generated-ok"; then
    "$XRAY" uuid > "$WORK/uuid" && "$XRAY" x25519 > "$WORK/keys" && openssl rand -hex 8 > "$WORK/sid" || return 1
    python3 - "$WORK" "$DOMAIN" <<'PY_CONFIG'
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
PY_CONFIG
    [[ $? == 0 ]] || return 1
    "$XRAY" run -test -config "$WORK/config.json" || return 1
    printf '%s\n' yes > "$WORK/generated-ok" || return 1
  fi
  [[ -s $WORK/config.json && -s $WORK/node.txt ]] || return 1
  "$XRAY" run -test -config "$WORK/config.json" || return 1
  managed_install "$WORK/config.json" /usr/local/etc/xray/config.json 640 xray "$WORK/official-config.json" || return 1
  runuser -u xray -- "$XRAY" run -test -config /usr/local/etc/xray/config.json || return 1
  install -d -m 755 /etc/systemd/system/xray.service.d || return 1
  cat > "$WORK/security-xray.conf" <<'EOF'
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
  managed_install "$WORK/security-xray.conf" /etc/systemd/system/xray.service.d/90-security.conf 644 || return 1
  systemctl daemon-reload && systemctl enable xray && systemctl restart xray && systemctl is-active --quiet xray || return 1
  curl -q --noproxy '*' -fsS --max-time 20 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/" >/dev/null || return 1
}
if [[ $PHASE == configuration ]]; then retry_stage xray-configuration configuration_stage; checkpoint selftest; fi
selftest_stage() {
  local test_port test_ip attempt
  stop_test
  systemctl is-active --quiet xray || { systemctl restart xray || return 1; }
  cmp -s "$WORK/config.json" /usr/local/etc/xray/config.json || { log WARN 'Xray 配置已被修改，不导出失配节点。'; return 1; }
  get_public_ip || return 1
  python3 - "$WORK" <<'PY_PORT'
import json,pathlib,socket,sys
p=pathlib.Path(sys.argv[1]); f=p/'client-test.json'; c=json.loads(f.read_text())
with socket.socket() as s:
    s.bind(('127.0.0.1',0)); port=s.getsockname()[1]
c['inbounds'][0]['port']=port
f.write_text(json.dumps(c)+'\n')
(p/'test-port').write_text(str(port))
secret=c['inbounds'][0]['settings']['users'][0]['pass']
(p/'curl-test.conf').write_text(f'proxy = "socks5h://127.0.0.1:{port}"\nproxy-user = "selftest:{secret}"\nnoproxy = ""\n')
PY_PORT
  [[ $? == 0 ]] || return 1
  "$XRAY" run -test -config "$WORK/client-test.json" || return 1
  "$XRAY" run -config "$WORK/client-test.json" > "$WORK/client-test.log" 2>&1 9>&- &
  TEST_PID=$!; test_port=$(cat "$WORK/test-port") || { stop_test; return 1; }
  for attempt in {1..20}; do
    kill -0 "$TEST_PID" 2>/dev/null || { stop_test; return 1; }
    if ss -H -lntp "sport = :$test_port" | grep -Fq "pid=$TEST_PID,"; then break; fi
    sleep 0.25
  done
  if ! ss -H -lntp "sport = :$test_port" | grep -Fq "pid=$TEST_PID,"; then stop_test; return 1; fi
  test_ip=$(curl -q --config "$WORK/curl-test.conf" -fsS --connect-timeout 10 --max-time 25 "$IP_ENDPOINT") || { stop_test; return 1; }
  stop_test
  [[ $test_ip == "$PUBLIC_IP" ]] || { log WARN '本地代理出口 IPv4 不一致。'; return 1; }
  log OK '本地 VLESS 认证与出口验证通过；不是公网可达性测试。'
}
if [[ $PHASE == selftest ]]; then retry_stage xray-selftest selftest_stage; checkpoint bbr; fi
bbr_stage() {
  local q cc
  modprobe tcp_bbr 2>/dev/null || true
  if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then log WARN '内核不支持 BBR，安全跳过，不更换内核。'; put bbr skipped; return 0; fi
  q=$(sysctl -n net.core.default_qdisc) || return 1; cc=$(sysctl -n net.ipv4.tcp_congestion_control) || return 1
  if ! exists /root/xray-network-before.txt; then printf 'net.core.default_qdisc = %s\nnet.ipv4.tcp_congestion_control = %s\n' "$q" "$cc" > /root/xray-network-before.txt || return 1; fi
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' > "$WORK/bbr.conf" || return 1
  managed_install "$WORK/bbr.conf" /etc/sysctl.d/90-xray-bbr.conf 644 || return 1
  if sysctl -p /etc/sysctl.d/90-xray-bbr.conf && [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]; then put bbr enabled; return 0; fi
  log WARN 'BBR 应用失败，恢复原网络参数。'
  if cmp -s "$WORK/bbr.conf" /etc/sysctl.d/90-xray-bbr.conf; then rm -f /etc/sysctl.d/90-xray-bbr.conf || return 1; fi
  sysctl -p /root/xray-network-before.txt || return 1
  put bbr skipped
}
if [[ $PHASE == bbr ]]; then retry_stage bbr bbr_stage; checkpoint finish; fi
finish_stage() {
  systemctl is-active --quiet nginx || { nginx -t && systemctl restart nginx || return 1; }
  systemctl is-active --quiet xray || { systemctl restart xray || return 1; }
  if ! certificate_valid; then issue_certificate no || return 1; "$HOOK" || return 1; fi
  if ! automatic_renewal_config || [[ $(get auto-renew-tested 2>/dev/null || true) != "$(renew_auth || true)" ]]; then
    renewal_stage || return 1
  fi
  systemctl enable --now certbot.timer && systemctl is-enabled --quiet certbot.timer && systemctl is-active --quiet certbot.timer || return 1
  managed_install "$WORK/node.txt" /root/xray-node.txt 600 || return 1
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
D=$(cat /root/vpn-domain.txt)
if ! openssl x509 -in "/etc/letsencrypt/live/$D/fullchain.pem" -noout -checkend 1209600 >/dev/null 2>&1; then
  echo 'WARN: 网站证书不足 14 天或无效；请运行 sudo vless-cert-renew。' >&2
fi
if [[ $(awk -F ' *= *' '$1=="authenticator" {print $2; exit}' "/etc/letsencrypt/renewal/$D.conf" 2>/dev/null || true) == manual ]]; then
  echo 'WARN: 手工 DNS 模式不能自动续期；请定期运行 sudo vless-cert-renew。' >&2
fi
VLESS_COMMAND
  cat > "$WORK/vless-cert-renew" <<'CERT_RENEW_COMMAND'
#!/usr/bin/env bash
set -euo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
[[ $EUID == 0 ]] || { echo '请使用 sudo vless-cert-renew'; exit 1; }
exec 9>/root/.personal-vpn-install.lock
flock -n 9 || { echo '另一安装或证书维护进程正在运行'; exit 1; }
D=$(cat /root/vpn-domain.txt); E=$(cat /root/.personal-vpn-v52/email)
[[ $D =~ ^([a-z0-9-]+\.)+[a-z0-9-]+$ ]] || exit 1
M=$(awk -F ' *= *' '$1=="authenticator" {print $2; exit}' "/etc/letsencrypt/renewal/$D.conf")
if [[ $M == manual ]]; then
  echo '手工 DNS：按照 Certbot 提示添加 TXT 记录。未到续期时间则保留证书。'
  certbot certonly --manual --preferred-challenges dns --agree-tos --email "$E" --cert-name "$D" -d "$D" --keep-until-expiring
else
  certbot renew --cert-name "$D"
fi
nginx -t && systemctl reload nginx
openssl x509 -in "/etc/letsencrypt/live/$D/fullchain.pem" -noout -dates
CERT_RENEW_COMMAND
  bash -n "$WORK/vless" && bash -n "$WORK/vless-cert-renew" || return 1
  managed_install "$WORK/vless" /usr/local/bin/vless 755 && managed_install "$WORK/vless-cert-renew" /usr/local/bin/vless-cert-renew 755 || return 1
  /usr/local/bin/vless >/dev/null || return 1
}
if [[ $PHASE == finish ]]; then retry_stage finish finish_stage; checkpoint complete; fi
rm -f -- "$WORK/uuid" "$WORK/keys" "$WORK/sid" "$WORK/config.json" "$WORK/node.txt" "$WORK/client-test.json" "$WORK/client-test.log" "$WORK/curl-test.conf" "$WORK/official-config.json" "$WORK/test-port" "$WORK/generated-ok"
printf '\n========== V5.4 本机部署完成（公网连通待验收） ==========\nUbuntu: %s\n【域名】%s\n证书模式: %s\nBBR: %s\n' "$VERSION_ID" "$DOMAIN" "$CERT_MODE" "$(get bbr || true)"
printf '%s\n' '获取节点：vless 或 sudo vless。' '证书维护：sudo vless-cert-renew。' '服务器本地自测通过不代表公网可达；请在电脑 PowerShell 执行：'
printf 'Test-NetConnection %s -Port 443\n' "$DOMAIN"
printf '%s\n' '然后导入客户端并完成 TUN、DNS、IPv6、断网保护验收。单台 VPS 无法保证匿名；切勿公开分享凭证。'
log OK 'Let’s Encrypt 免费证书；已启用自动续签与 Nginx 重载。令牌被撤销、过期或域名变更时需更新授权。'
if [[ -e /var/run/reboot-required ]]; then log WARN '系统更新需要计划重启；先验证备用 SSH 登录，不自动重启。'; fi
