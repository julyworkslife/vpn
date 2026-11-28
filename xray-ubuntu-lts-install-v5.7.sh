#!/usr/bin/env bash
# V5.7 — bounded Nginx/Xray readiness and renewal recovery; free no-DNS-API ACME, automatic fallback and renewal; dedicated Ubuntu 22.04/24.04/26.04 x86_64 VPS.
# No embedded domains or credentials. Review before running as root.
set -Eeuo pipefail
umask 077
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
VERSION=5.7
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
ACTION=menu
case ${1:-} in --version) echo 'V5.7 Ubuntu 22.04 / 24.04 / 26.04 LTS (install/uninstall, free ACME, automatic renewal)'; exit 0;; '') ;; --install|--resume|--resume-certificate) ACTION=install;; --uninstall) ACTION=uninstall;; --diagnose) ACTION=diagnose;; --repair-certificate) ACTION=repair;; *) stop '用法：bash 本脚本 [--install|--uninstall|--resume|--diagnose|--repair-certificate|--version]' ;; esac
(( $# <= 1 )) || stop '参数过多。'
[[ $EUID == 0 ]] || stop '请使用 sudo bash。'
[[ -t 0 && -t 1 ]] || stop '请下载脚本再在交互终端执行，不要 curl | bash。'
. /etc/os-release
[[ $ID == ubuntu && $(uname -m) == x86_64 ]] || stop '仅支持 Ubuntu x86_64。'
case $VERSION_ID in 22.04|24.04|26.04) log OK "Ubuntu $VERSION_ID LTS";; *) stop '仅支持 22.04/24.04/26.04 LTS。';; esac
[[ -d /run/systemd/system ]] || stop '需要 systemd。'
log OK 'V5.7：Let’s Encrypt 优先，自动尝试 80、443，再尝试 ZeroSSL 免费 ACME。无需用户提供 DNS API Key/Token。' 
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
certificate_recommendation() {
  printf '【域名】%s | 免费证书顺序：Let’s Encrypt HTTP-01 → Let’s Encrypt TLS-ALPN-01 → ZeroSSL HTTP-01\n' "$DOMAIN"
  return 0
}
# State files contain data only and are never sourced as shell code.
put() { local key=$1; printf '%s\n' "$2" > "$STATE/.$key.new" && mv -fT "$STATE/.$key.new" "$STATE/$key" || stop "无法保存 $key 状态；检查磁盘和权限。"; }
get() { owned_file "$STATE/$1" && cat "$STATE/$1"; }
checkpoint() { put phase "$1" || stop '无法保存阶段，拒绝继续。'; PHASE=$1; }
# Record only paths created/claimed by this installation; never source state as code.
record_file() {
  local f=$1 sum
  [[ -d $STATE && ! -L $STATE && -f $f && ! -L $f ]] || return 1
  sum=$(sha256sum -- "$f" | awk '{print $1}') || return 1
  printf '%s\t%s\n' "$f" "$sum" >> "$STATE/managed-files"
}
package_list() { dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\n' | awk -F '\t' '$2=="installed" {print $1}' | sort -u; }
record_packages() {
  local before=$1 after
  [[ -f $before && -d $STATE ]] || return 0
  after=$(mktemp "$STATE/.packages.XXXXXX") || return 1
  package_list > "$after" || { rm -f "$after"; return 1; }
  comm -13 "$before" "$after" >> "$STATE/packages-added" || { rm -f "$after"; return 1; }
  rm -f "$after"
}
# Save only the original web-port rules, not SSH rules. Never remove SSH access.
record_firewall_before() {
  if ! exists "$STATE/ufw-before"; then
    ufw show added > "$STATE/ufw-before" || return 1
  fi
}
# Never silently overwrite modified or unrelated configuration.
managed_install() {
  local src=$1 dest=$2 mode=$3 group=${4:-root} previous=${5:-} tmp
  if exists "$dest"; then
    owned_file "$dest" || { log WARN "拒绝覆盖不安全的文件 $dest"; return 1; }
    if cmp -s "$src" "$dest"; then chmod "$mode" "$dest" && chown "root:$group" "$dest" && record_file "$dest"; return; fi
    if [[ -z $previous ]] || ! cmp -s "$previous" "$dest"; then log WARN "发现自定义或不明配置 $dest；不自动覆盖。"; return 1; fi
  fi
  tmp=$(mktemp "$(dirname "$dest")/.vpn-v52.XXXXXX") || return 1
  if install -o root -g "$group" -m "$mode" "$src" "$tmp" && mv -fT "$tmp" "$dest"; then record_file "$dest"; return; fi
  rm -f "$tmp"; return 1
}
# Bounded transient retries and repair only recognized dpkg errors.
apt_retry() {
  local i rc=1 tmp before=""
  tmp=$(mktemp /root/.vpn-apt.XXXXXX) || return 1
  if [[ -d $STATE && ! -L $STATE ]]; then before=$(mktemp "$STATE/.packages-before.XXXXXX") || return 1; package_list > "$before" || return 1; fi
  for i in 1 2 3; do
    log RUN "APT 尝试 $i/3：$*（详细输出暂存在 root 临时日志）"
    if DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" > "$tmp" 2>&1; then tail -n 12 "$tmp"; if [[ -n $before ]]; then record_packages "$before" || return 1; rm -f "$before"; fi; rm -f "$tmp"; return 0; else rc=$?; fi
    tail -n 18 "$tmp" >&2
    if grep -Eiq 'dpkg was interrupted|dpkg --configure -a' "$tmp"; then
      log WARN '修复中断的 dpkg 配置（不会删除锁文件）。'; DEBIAN_FRONTEND=noninteractive dpkg --configure -a || true
    elif grep -Eiq 'unmet dependencies|broken packages' "$tmp"; then
      log WARN '尝试修复依赖，不允许自动移除软件包。'; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -y --no-remove -f install || true
    fi
    if (( i < 3 )); then sleep $((3*i)); fi
  done
  if [[ -d $STATE ]]; then install -m 600 "$tmp" "$STATE/last-apt.log" || true; fi
  if [[ -n $before ]]; then record_packages "$before" || return 1; rm -f "$before"; fi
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
  for svc in nginx xray personal-vpn-cert-v55.timer; do printf '%s: ' "$svc"; systemctl is-active "$svc" || true; done
  if command -v nginx >/dev/null; then nginx -t || true; fi
  if valid_domain "$d"; then for p in "/etc/personal-vpn-v55/$d/current/fullchain.pem" "/etc/letsencrypt/live/$d/fullchain.pem"; do if [[ -s $p ]]; then openssl x509 -in "$p" -noout -issuer -dates || true; fi; done; fi
  printf '%s\n' '本机正常不代表公网可达；若外部 TCP 超时，检查供应商安全组、NAT 和端口映射。'
  if valid_domain "$d"; then printf 'Windows PowerShell 外部验证：\nTest-NetConnection %s -Port 80\nTest-NetConnection %s -Port 443\n' "$d" "$d"; fi
  printf '%s\n' '新版证书日志：/root/.personal-vpn-v52/acme-v55/*.log（不要公开原始日志或凭证）。'
}
# Menu and scoped, reversible-as-practical removal. All uninstall paths are fixed or a validated DNS name.
remove_managed_file() {
  local f=$1 expected='' actual template; shift
  exists "$f" || return 0
  if ! owned_file "$f"; then log WARN "保留非普通文件或权限异常的路径：$f"; REMAIN=1; return 0; fi
  if owned_file "$STATE/managed-files"; then
    expected=$(awk -F '\t' -v f="$f" '$1==f{s=$2} END{print s}' "$STATE/managed-files")
  fi
  actual=$(sha256sum -- "$f" | awk '{print $1}') || return 1
  if [[ $expected =~ ^[0-9a-f]{64}$ && $actual == "$expected" ]]; then
    rm -f -- "$f" || return 1; log OK "删除 $f"; return 0
  fi
  # Also handle an interrupted write or a known legacy template.
  for template in "$@"; do
    if owned_file "$template" && cmp -s "$template" "$f"; then rm -f -- "$f" || return 1; log OK "删除 $f"; return 0; fi
  done
  log WARN "保留不匹配安装记录或已经修改的文件：$f"; REMAIN=1
}
remove_private_tree() {
  local d=$1
  exists "$d" || return 0
  if [[ ! -d $d || -L $d || $(stat -c %u "$d") != 0 ]] || mountpoint -q "$d"; then log WARN "保留非普通专用目录：$d"; REMAIN=1; return 0; fi
  rm -rf --one-file-system -- "$d" || return 1
  if exists "$d"; then log WARN "目录未能完全清理：$d"; REMAIN=1; else log OK "删除 $d"; fi
}
stop_owned_unit() {
  local svc=$1 f=$2
  if exists "$f"; then
    if systemctl is-active --quiet "$svc"; then systemctl stop "$svc" || return 1; fi
    systemctl disable "$svc" || return 1
  fi
}
other_nginx_sites() {
  local f
  for f in /etc/nginx/conf.d/* /etc/nginx/sites-enabled/* /etc/nginx/sites-available/*; do
    exists "$f" || continue
    [[ $f == /etc/nginx/sites-enabled/default || $f == /etc/nginx/sites-available/default ]] && continue
    return 0
  done
  return 1
}
other_certbot_certs() {
  local f
  for f in /etc/letsencrypt/renewal/*.conf /etc/letsencrypt/live/*; do
    exists "$f" || continue
    [[ ${f##*/} == README ]] && continue
    return 0
  done
  return 1
}
purge_tracked_packages() {
  # Never infer that legacy or unrelated packages belong to us. Retain core tools and security services.
  local f p base sim removed r allowed=() cur
  owned_file "$STATE/packages-added" || { log WARN '没有可核实的新增软件包记录（旧版本或中断时可能发生），保留公共依赖。'; return 0; }
  cur=$(package_list) || return 1
  while IFS= read -r p; do
    [[ $p =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?$ ]] || continue
    grep -Fxq "$p" <<< "$cur" || continue
    if owned_file "$STATE/packages-baseline" && grep -Fxq "$p" "$STATE/packages-baseline"; then continue; fi
    base=${p%%:*}
    case $base in
      nginx|nginx-common|nginx-core|nginx-full|nginx-light|libnginx-mod-*) other_nginx_sites && continue;;
      certbot|python3-certbot|python3-certbot-*) other_certbot_certs && continue;;
      socat) :;;
      *) continue;;
    esac
    if [[ -n $(dpkg-query -W -f='${Conffiles}\n' "$p" 2>/dev/null | awk '$1 ~ /^\// && $2 ~ /^[0-9a-f]+$/ {print $1, $2}' | while read -r path checksum; do if [[ -f $path ]] && [[ $(md5sum -- "$path" | awk '{print $1}') != "$checksum" ]]; then printf 'changed\n'; fi; done) ]]; then
      log WARN "软件包 $p 有修改过的配置，保留。"; continue
    fi
    allowed+=("$p")
  done < <(sort -u "$STATE/packages-added")
  if (( ${#allowed[@]} == 0 )); then return 0; fi
  # APT simulation must not propose removing any package outside the explicit allowlist.
  sim=$(apt-get -s purge "${allowed[@]}" 2>&1) || { log WARN 'APT 卸载预检失败，保留软件包，不影响系统。'; return 0; }
  if grep -qE '^(Inst|Conf) ' <<< "$sim"; then log WARN 'APT 预检需要其他软件变更，保留公共依赖。'; return 0; fi
  while IFS= read -r r; do
    [[ -z $r ]] && continue
    if ! printf '%s\n' "${allowed[@]}" | grep -Fxq "$r"; then
      log WARN "APT 预检涉及其他软件 $r，拒绝连带卸载。"; return 0
    fi
  done < <(awk '$1=="Remv" || $1=="Purg" {print $2}' <<< "$sim")
  log RUN "卸载记录中可安全移除的应用软件：${allowed[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -y purge "${allowed[@]}" || return 1
  log OK '应用软件卸载完成。不会执行全局 autoremove 或回滚系统安全更新。'
}
uninstall_stage() {
  STEP=uninstall
  local a p d f before after q cc record current
  REMAIN=0
  if ! exists "$STATE"; then log OK '没有发现本工具管理的安装状态，未删除任何系统文件。'; return 0; fi
  [[ -d $STATE && ! -L $STATE && $(stat -c '%u:%a' "$STATE") == 0:700 ]] || stop '状态目录异常，不执行卸载。'
  PHASE=$(get phase) || stop '安装阶段记录缺失，不盲目卸载。'
  DOMAIN=$(get domain) || stop '域名记录缺失，不盲目卸载。'
  valid_domain "$DOMAIN" || stop '保存的域名异常。'
  WORK=$STATE/work
  [[ -d $WORK && ! -L $WORK && $(stat -c '%u:%a' "$WORK") == 0:700 ]] || stop '工作目录异常。'
  if ! exists "$STATE/v55-schema"; then
    case "$PHASE" in setup|certificate|uninstall) :;; *) stop '这是旧版已进入后期配置的部署，没有完整所有权记录；不自动删除旧版完整服务。';; esac
    # Guard older partial installs against unrelated Xray.
    if exists "$XRAY" || exists /etc/systemd/system/xray.service; then stop '旧版存在 Xray，来源无法确认；拒绝自动卸载。'; fi
    log WARN '识别到旧版未完成安装；仅删除可确认的专用文件，不清除来源未知的公共包/证书。'
  fi
  printf '\n【卸载域名】%s\n当前阶段：%s\n' "$DOMAIN" "$PHASE"
  printf '%s\n' '将停止并删除本次部署的 Xray、节点和密钥、证书、续签任务、专用网站及配置。' '系统原有文件、其他网站、其他证书、SSH、公共工具与安全更新保留；不删除云服务器或 DNS 记录。'
  while :; do
    ask a '请输入 UNINSTALL 确认永久卸载（N 取消，Q 退出）：'
    case ${a,,} in uninstall) break;; n|no) log OK '已取消，未修改系统。'; return 0;; *) log WARN '请输入 UNINSTALL、N 或 Q。';; esac
  done
  checkpoint uninstall
  # Remove only timer/helper belonging to this state; stop renewal before proxy to avoid restart race.
  if owned_file "$STATE/v55-schema"; then
    stop_owned_unit personal-vpn-cert-v55.timer /etc/systemd/system/personal-vpn-cert-v55.timer || return 1
    if [[ -f /etc/systemd/system/personal-vpn-cert-v55.service ]]; then systemctl stop personal-vpn-cert-v55.service || return 1; fi
  fi
  if [[ $(get xray-owned || true) == yes ]]; then
    stop_owned_unit xray.service /etc/systemd/system/xray.service || return 1
    if systemctl is-active --quiet xray.service; then log WARN 'Xray 未停止，暂停卸载。'; return 1; fi
    # Dedicated Xray paths were checked absent before this install; never remove generic logrotate units.
    for f in "$XRAY" /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/logrotate.d/xray; do
      if exists "$f"; then rm -f -- "$f" || return 1; log OK "删除 $f"; fi
    done
    for d in /usr/local/etc/xray /usr/local/share/xray /var/log/xray /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do remove_private_tree "$d" || return 1; done
    # New official installer created this non-root service user/group. Do not touch other users.
    if id xray >/dev/null 2>&1; then
      if [[ $(id -u xray) != 0 ]] && ! pgrep -u xray >/dev/null 2>&1; then userdel xray || return 1; else log WARN 'Xray 用户仍有进程或 UID 异常，保留。'; REMAIN=1; fi
    fi
    if getent group xray >/dev/null 2>&1 && ! id xray >/dev/null 2>&1; then groupdel xray || { log WARN 'Xray 组仍被引用，保留。'; REMAIN=1; }; fi
    # Binary/node were created by this installation; the node contains secret credentials.
    remove_managed_file /root/xray-node.txt "$WORK/node.txt" || return 1
    remove_managed_file /usr/local/bin/vless "$WORK/vless" || return 1
    remove_managed_file /usr/local/bin/vless-cert-renew "$WORK/vless-cert-renew" || return 1
  elif exists "$XRAY" || exists /etc/systemd/system/xray.service; then
    log WARN '发现不属于本版安装记录的 Xray，保留，不自动删除。'; REMAIN=1
  fi
  # Remove the website configuration before deleting the certificate it references.
  render_http_conf > "$WORK/uninstall-http.conf" || return 1
  remove_managed_file "$HTTPS" "$WORK/https.conf" || return 1
  remove_managed_file "$HTTP" "$WORK/http.conf" "$WORK/redirect.conf" "$WORK/uninstall-http.conf" || return 1
  if command -v nginx >/dev/null && systemctl is-active --quiet nginx; then
    nginx -t && systemctl reload nginx || { log WARN 'Nginx 其他配置异常，保留证书及状态以便修复。'; return 1; }
  fi
  if ! exists "$HTTPS" && [[ $(get cert-root-owned || true) == yes ]]; then
    remove_private_tree "/etc/personal-vpn-v55/$DOMAIN" || return 1
    rmdir /etc/personal-vpn-v55 2>/dev/null || true
  elif exists "$HTTPS"; then log WARN 'HTTPS 配置被保留，因此保留其证书。'; REMAIN=1
  elif exists "/etc/personal-vpn-v55/$DOMAIN"; then log WARN '证书目录没有本版所有权记录，保留。'; REMAIN=1; fi
  remove_managed_file /etc/systemd/system/personal-vpn-cert-v55.timer "$WORK/personal-vpn-cert-v55.timer" || return 1
  remove_managed_file /etc/systemd/system/personal-vpn-cert-v55.service "$WORK/personal-vpn-cert-v55.service" || return 1
  remove_managed_file /usr/local/sbin/personal-vpn-cert-v55 "$WORK/cert-manager-v55" || return 1
  systemctl daemon-reload || return 1
  # Remove only known generated webpage; preserve any other pages / manually edited files.
  printf '%s\n' '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Personal Website</title><h1>Personal Website</h1><p>A personal space for notes and projects.</p></html>' > "$WORK/uninstall-index.html" || return 1
  remove_managed_file "$WEBROOT/index.html" "$WORK/index.html" "$WORK/uninstall-index.html" || return 1
  if owned_file "$WEBROOT/.well-known/acme-challenge/vpn-http-test.txt" && [[ $(cat "$WEBROOT/.well-known/acme-challenge/vpn-http-test.txt") == ACME-TEST-OK ]]; then rm -f -- "$WEBROOT/.well-known/acme-challenge/vpn-http-test.txt" || return 1; fi
  for d in "$WEBROOT/.well-known/acme-challenge" "$WEBROOT/.well-known" "$WEBROOT"; do rmdir -- "$d" 2>/dev/null || true; done
  # Restore only the two network parameters managed by BBR, and only if not subsequently changed.
  if exists /etc/sysctl.d/90-xray-bbr.conf; then
    if owned_file "$WORK/bbr.conf" && cmp -s "$WORK/bbr.conf" /etc/sysctl.d/90-xray-bbr.conf && owned_file /root/xray-network-before.txt; then
      q=$(sed -nE 's/^net\.core\.default_qdisc = ([A-Za-z0-9_]+)$/\1/p' /root/xray-network-before.txt)
      cc=$(sed -nE 's/^net\.ipv4\.tcp_congestion_control = ([A-Za-z0-9_]+)$/\1/p' /root/xray-network-before.txt)
      if [[ $q =~ ^[A-Za-z0-9_]+$ && $cc =~ ^[A-Za-z0-9_]+$ ]]; then
        if [[ $(sysctl -n net.core.default_qdisc) == fq && $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]; then
          sysctl -w "net.core.default_qdisc=$q" "net.ipv4.tcp_congestion_control=$cc" || return 1
        else log WARN '运行时网络参数已被另行修改，保留当前值。'; fi
        rm -f /etc/sysctl.d/90-xray-bbr.conf /root/xray-network-before.txt || return 1
      else log WARN 'BBR 原始记录异常，保留配置。'; REMAIN=1; fi
    else log WARN 'BBR 配置来源或原始值不明，保留。'; REMAIN=1; fi
  else remove_managed_file /root/xray-network-before.txt || return 1; fi
  # Don't touch other domains' Certbot files or account keys. Remove legacy API files only if no live renewal uses them.
  if ! exists "/etc/letsencrypt/renewal/$DOMAIN.conf" && ! exists "/etc/letsencrypt/live/$DOMAIN"; then
    for p in cloudflare digitalocean; do
      f="/etc/letsencrypt/personal-vpn-credentials/$DOMAIN.$p.ini"
      if owned_file "$f" && [[ $(stat -c %a "$f") == 600 ]]; then rm -f -- "$f" || return 1; log OK '已删除本域名旧版专用 API 凭证。'; fi
    done
    rmdir /etc/letsencrypt/personal-vpn-credentials 2>/dev/null || true
  else log WARN '系统 Certbot 中有既有证书，保留其证书/续签/凭证，避免影响其他服务。'; fi
  printf '%s\n' "$DOMAIN" > "$WORK/uninstall-domain" || return 1
  remove_managed_file /root/vpn-domain.txt "$WORK/domain" "$WORK/uninstall-domain" || return 1
  if owned_file /root/vpn-ssh-port.txt && awk 'NF!=1 || $1!~/^[0-9]+$/ || $1<1 || $1>65535{bad=1} END{exit bad||NR==0}' /root/vpn-ssh-port.txt; then rm -f /root/vpn-ssh-port.txt || return 1; fi
  # Preserve security updates; remove only this script's dedicated APT override (distribution defaults remain).
  printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' 'Unattended-Upgrade::Automatic-Reboot "false";' > "$WORK/uninstall-apt" || return 1
  remove_managed_file /etc/apt/apt.conf.d/52-personal-security "$WORK/apt-security" "$WORK/uninstall-apt" || return 1
  # Restore a pre-installed Nginx service only when it was inactive and no other site was added.
  if owned_file "$STATE/nginx-active-before" && ! other_nginx_sites && ! exists "$HTTP" && ! exists "$HTTPS"; then
    if [[ $(cat "$STATE/nginx-active-before") == inactive ]] && systemctl is-active --quiet nginx; then systemctl stop nginx || return 1; fi
    if [[ $(cat "$STATE/nginx-enabled-before" 2>/dev/null || true) == disabled ]] && systemctl is-enabled --quiet nginx; then systemctl disable nginx || return 1; fi
  fi
  # Only try package purge if no managed files require attention.
  if (( REMAIN == 0 )); then purge_tracked_packages || return 1; fi
  # If Nginx was purged, close script-added 80/443 now, using the original exact rule record.
  if owned_file "$STATE/ufw-before" && owned_file "$STATE/ufw-after" && command -v ufw >/dev/null && ! other_nginx_sites && ! exists "$HTTP" && ! exists "$HTTPS" && ! other_certbot_certs; then
    current=$(ufw show added) || return 1
    if [[ $current == "$(cat "$STATE/ufw-after")" ]]; then
      for p in 80 443; do
        if [[ -z $(ss -H -lnt "sport = :$p") ]] && ! grep -Fxq "ufw allow $p/tcp" "$STATE/ufw-before" && grep -Fxq "ufw allow $p/tcp" "$STATE/ufw-after"; then ufw --force delete allow "$p/tcp" || return 1; ufw show added > "$STATE/ufw-after" || return 1; fi
      done
    else log WARN '防火墙规则已有其他变化，保留现有规则和 SSH 通道。'; fi
  else log WARN '没有可靠的原始规则记录或存在其他服务；保留防火墙和 SSH。'; fi
  if (( REMAIN != 0 )); then log WARN '可确认的内容已清理；部分修改过或来源未知的文件保留。状态保留，可处理后再次选择卸载。'; return 1; fi
  # State includes temporary keys, private ACME account files and logs; remove after all service cleanup succeeds.
  remove_private_tree "$STATE" || return 1
  if exists "$STATE"; then return 1; fi
  log OK '本工具专用部署已卸载。保留 SSH、防火墙、公共系统工具和已安装的安全更新。'
  printf '%s\n' '下载的安装脚本保留，方便重新选择 1 安装。'
}
if [[ $ACTION == menu ]]; then
  while :; do
    printf '\n========== Xray V%s 安装与卸载 ==========%s\n' "$VERSION" ''
    printf '%s\n' '1. 安装 / 继续安装' '2. 完整卸载本工具部署' '3. 查看诊断' '0. 退出'
    ask selection '请选择操作：'
    case $selection in
      1) ACTION=install; break;; 2) ACTION=uninstall; break;; 3) ACTION=diagnose; break;; 0) exit 0;; *) log WARN '输入错误，请重新选择 1、2、3 或 0。';;
    esac
  done
fi
if [[ $ACTION == uninstall ]]; then
  uninstall_stage || stop '卸载尚未全部完成；已保留进度，请根据上方提示再次运行并选择 2。'
  exit 0
fi

if [[ $ACTION == diagnose ]]; then
  DOMAIN=''; if owned_file /root/vpn-domain.txt; then DOMAIN=$(cat /root/vpn-domain.txt); fi
  if [[ -d $STATE && ! -L $STATE ]] && owned_file "$STATE/phase"; then PHASE=$(cat "$STATE/phase"); fi
  show_diagnostics; exit 0
fi
if exists "$STATE"; then
  [[ -d $STATE && ! -L $STATE && $(stat -c '%u:%a' "$STATE") == 0:700 ]] || stop '状态目录权限异常。'
  PHASE=$(get phase) || stop '状态文件缺失。'; DOMAIN=$(get domain) || stop '域名状态缺失。'; EMAIL=$(get email) || stop '邮箱状态缺失。'
  valid_domain "$DOMAIN" && valid_email "$EMAIL" || stop '保存的域名或邮箱异常。'
  case $PHASE in setup|certificate|https|renewal|xray-install|configuration|selftest|bbr|finish|complete) ;; uninstall) stop '上次卸载未完成，请重新运行选择 2 完成卸载。';; *) stop '未知阶段。';; esac
  if exists /root/vpn-domain.txt; then owned_file /root/vpn-domain.txt && [[ $(cat /root/vpn-domain.txt) == "$DOMAIN" ]] || stop '域名与保存状态不一致。'; fi
  log OK "检测到已保存阶段：$PHASE；【域名】$DOMAIN"
  if [[ $PHASE == complete && $ACTION != repair ]]; then show_diagnostics; printf '%s\n' '已有完整部署，不重复安装。获取链接：sudo vless；证书维护：sudo vless-cert-renew；旧证书若不是自动续期模式，请重新执行本脚本 --repair-certificate。'; exit 0; fi
  WORK=$STATE/work
  [[ -d $WORK && ! -L $WORK && $(stat -c '%u:%a' "$WORK") == 0:700 ]] || stop '工作目录异常。'
  if ! exists "$STATE/v55-schema"; then
    case "$PHASE" in setup|certificate)
      [[ $ACTION != repair && ! -e $HTTPS && ! -e $XRAY ]] || stop '旧版本已有 HTTPS/Xray 配置，拒绝覆盖；保留原部署。'
      log OK '接续旧版未完成的证书阶段：忽略旧 DNS API 模式，不读取旧 Token。'
      printf '%s\n' '备用 ZeroSSL 服务条款：https://zerossl.com/terms/'
      put legacy-adopted yes
      put cert-mode auto
      put v55-schema 1
      ;;
    *) stop '旧版已进入 HTTPS/Xray 阶段；本版不自动迁移已配置证书目录，请保留原部署。';;
    esac
  fi
  [[ $(get v55-schema) == 1 ]] || stop 'V5.5 状态版本异常。'
  if [[ $ACTION == repair ]]; then
    [[ $PHASE == complete ]] || stop '安装未完成，请直接重新运行安装脚本。'
  fi
else
  [[ $ACTION != repair ]] || stop '未发现已完成的 V5.2 安装状态。'
  for p in /usr/local/sbin/personal-vpn-cert-v55 /etc/systemd/system/personal-vpn-cert-v55.timer /etc/systemd/system/personal-vpn-cert-v55.service /usr/local/bin/vless /usr/local/bin/vless-cert-renew /usr/local/bin/xray /usr/local/etc/xray /etc/systemd/system/xray.service /etc/systemd/system/xray.service.d /root/xray-node.txt /root/xray-network-before.txt "$HTTPS" "$HOOK" /etc/sysctl.d/90-xray-bbr.conf; do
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
  printf '%s\n' '证书服务条款：https://letsencrypt.org/repository/ 与 https://zerossl.com/terms/；输入邮箱即同意按需自动注册免费 ACME 账户并签发。'
  ask_email; choose_ssh_ports
  printf '\n【域名】%s\nSSH：%s\n' "$DOMAIN" "${SSH_PORTS[*]}"
  printf '%s\n' '确保域名归你管理、供应商允许部署私人网络；证书条款：https://letsencrypt.org/repository/'
  # Publish the state directory atomically; a power interruption cannot leave a half-created live state.
  STAGED=$(mktemp -d /root/.personal-vpn-v52.new.XXXXXX)
  mkdir -m 700 "$STAGED/work"
  printf '%s\n' "$DOMAIN" > "$STAGED/domain"; printf '%s\n' "$EMAIL" > "$STAGED/email"; printf '%s\n' "$ADOPT" > "$STAGED/adopted"; printf '%s\n' auto > "$STAGED/cert-mode"; printf '%s\n' setup > "$STAGED/phase"; printf '%s\n' 1 > "$STAGED/v55-schema"
  printf '%s\n' "$ADOPT" > "$STAGED/legacy-adopted"
  package_list > "$STAGED/packages-baseline" || stop '无法记录安装前的软件包。'
  if [[ $ADOPT == no ]]; then
    systemctl is-active nginx > "$STAGED/nginx-active-before" 2>/dev/null || true
    systemctl is-enabled nginx > "$STAGED/nginx-enabled-before" 2>/dev/null || true
  fi
  mv -T "$STAGED" "$STATE"; WORK=$STATE/work; PHASE=setup
fi
ADOPT=$(get adopted) || stop '缺少来源状态。'
CERT_MODE=$(get cert-mode) || stop '缺少验证方式。'
case $CERT_MODE in auto|le-http|le-alpn|zero-http) ;; *) stop '未知 V5.5 验证方式。';; esac
CERT_ROOT=/etc/personal-vpn-v55/$DOMAIN
CERT_DIR=$CERT_ROOT/current
CERT_MANAGER=/usr/local/sbin/personal-vpn-cert-v55
CERT_TIMER=personal-vpn-cert-v55.timer
if [[ $PHASE == setup ]]; then
  retry_stage prerequisites apt_retry update
  retry_stage dns-tools apt_retry -y install curl ca-certificates dnsutils
fi
while ! check_dns; do
  if [[ $PHASE == setup && $ADOPT == no && ! -e $HTTP && ! -e /root/vpn-domain.txt ]]; then
    ask a 'R=重新检查 / D=重新输入域名 / Q=退出: '
    case ${a,,} in r) ;; d) ask_domain; put domain "$DOMAIN"; CERT_ROOT=/etc/personal-vpn-v55/$DOMAIN; CERT_DIR=$CERT_ROOT/current;; *) log WARN '输入无效。';; esac
  else retry_menu '【域名】修正 DNS 后重试。'; fi
done
# Local readiness is independent from DNS and public reachability. Never disable TLS verification.
nginx_probe_ready() {
  local port=$1 budget=$2 path=${3:-/} expected=${4:-} scheme authority rows response rc
  case $port in
    80) scheme=http; authority=$DOMAIN;;
    8443) scheme=https; authority=$DOMAIN:8443;;
    *) NGINX_READY_REASON='不支持的本机探测端口'; return 1;;
  esac
  NGINX_READY_REASON='Nginx 服务尚未 active'
  systemctl is-active --quiet nginx || return 1
  NGINX_READY_REASON="TCP $port 尚未由 Nginx 监听"
  rows=$(ss -H -lntp "sport = :$port" 2>/dev/null) || return 1
  if [[ $port == 8443 ]]; then
    if ! awk '$4=="127.0.0.1:8443" && /"nginx"/ {ok=1} END{exit !ok}' <<< "$rows"; then return 1; fi
    # This deployment reserves 8443 for loopback only, not a public listener.
    if ! awk 'NF && $4!="127.0.0.1:8443" {bad=1} END{exit bad}' <<< "$rows"; then
      NGINX_READY_REASON='8443 出现非本机监听，拒绝将其判定为安全就绪'; return 1
    fi
  else
    [[ $rows == *'"nginx"'* ]] || return 1
  fi
  local args=(-q --noproxy '*' -4fsS --connect-timeout 2 --max-time "$budget" --resolve "$DOMAIN:$port:127.0.0.1")
  if [[ -n $expected ]]; then
    if response=$(curl "${args[@]}" "$scheme://$authority$path" 2>/dev/null); then
      if [[ $response == "$expected" ]]; then NGINX_READY_REASON=''; return 0; fi
      NGINX_READY_REASON='HTTP 验证文件内容不匹配'
    else rc=$?; NGINX_READY_REASON="本机 HTTP 验证请求失败（curl=$rc）"; fi
  else
    if response=$(curl "${args[@]}" -o /dev/null -w '%{http_code}' "$scheme://$authority$path" 2>/dev/null); then
      if [[ $response =~ ^2[0-9][0-9]$ ]]; then NGINX_READY_REASON=''; return 0; fi
      NGINX_READY_REASON="本机网站返回非 2xx：$response"
    else rc=$?; NGINX_READY_REASON="本机网站尚未就绪（curl=$rc）"; fi
  fi
  return 1
}
wait_nginx_ready() {
  local port=$1 timeout_s=${2:-30} path=${3:-/} expected=${4:-} deadline remaining budget attempt=0 last_reason=''
  deadline=$((SECONDS + timeout_s))
  printf '[RUN] 等待 Nginx TCP %s 本机网站就绪（最长约 %s 秒）\n' "$port" "$timeout_s"
  while (( SECONDS < deadline )); do
    remaining=$((deadline - SECONDS)); (( remaining > 0 )) || break
    budget=$remaining; if (( budget > 4 )); then budget=4; fi
    attempt=$((attempt + 1))
    if nginx_probe_ready "$port" "$budget" "$path" "$expected"; then
      printf '[OK] Nginx TCP %s 本机验证通过（第 %s 次；未证明公网可达）\n' "$port" "$attempt"
      return 0
    fi
    if [[ $NGINX_READY_REASON != "$last_reason" ]]; then
      printf '[RUN] %s；自动等待，不重复重启或重载。\n' "$NGINX_READY_REASON"
      last_reason=$NGINX_READY_REASON
    fi
    if (( SECONDS < deadline )); then sleep 1; fi
  done
  printf '[WARN] Nginx TCP %s 本机检测超时：%s。保留进度。\n' "$port" "${NGINX_READY_REASON:-未知原因}" >&2
  systemctl show nginx -p ActiveState -p SubState -p MainPID -p Result 2>/dev/null || true
  ss -lntp "sport = :$port" || true
  return 1
}
setup_stage() {
  local avail
  avail=$(df -Pk / | awk 'NR==2{print $4}') || return 1
  if [[ $avail =~ ^[0-9]+$ ]] && (( avail < 1048576 )); then log WARN '根分区剩余不到 1GB，先在服务商面板扩容或清理自己的无用文件；脚本不会自动删除用户数据。'; return 1; fi
  apt_retry update || return 1
  apt_retry -y install nginx certbot ufw curl ca-certificates unzip openssl dnsutils iproute2 python3 unattended-upgrades socat || return 1
  choose_ssh_ports
  local p
  record_firewall_before || return 1
  for p in "${SSH_PORTS[@]}"; do ufw allow "$p/tcp" || return 1; done
  ufw allow 80/tcp && ufw allow 443/tcp || return 1
  if ! ufw status | grep -q '^Status: active'; then
    log WARN '将开启 UFW；已识别并放行所有实际 SSH 端口。遇到异常请通过供应商控制台恢复。'
    ufw default deny incoming && ufw default allow outgoing && ufw --force enable || return 1
  fi
  ufw status verbose || return 1
  ufw show added > "$STATE/ufw-after" || return 1
  printf '%s\n' 'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' 'Unattended-Upgrade::Automatic-Reboot "false";' > "$WORK/apt-security" || return 1
  managed_install "$WORK/apt-security" /etc/apt/apt.conf.d/52-personal-security 644 || return 1
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer || return 1
  printf '%s\n' "$DOMAIN" > "$WORK/domain" || return 1
  managed_install "$WORK/domain" /root/vpn-domain.txt 600 || return 1
  printf '%s\n' "${SSH_PORTS[@]}" > /root/vpn-ssh-port.txt && chmod 600 /root/vpn-ssh-port.txt && record_file /root/vpn-ssh-port.txt || return 1
  install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge" || return 1
  if ! exists "$WEBROOT/index.html"; then
    printf '%s\n' '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Personal Website</title><h1>Personal Website</h1><p>A personal space for notes and projects.</p></html>' > "$WORK/index.html" || return 1
    managed_install "$WORK/index.html" "$WEBROOT/index.html" 644 || return 1
  else owned_file "$WEBROOT/index.html" || return 1; fi
  render_http_conf > "$WORK/http.conf" || return 1
  managed_install "$WORK/http.conf" "$HTTP" 644 || return 1
  nginx -t && systemctl enable --now nginx && systemctl reload nginx || return 1
  wait_nginx_ready 80 30 || return 1
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || true) != yes ]]; then timedatectl set-ntp true 2>/dev/null || true; log WARN '时间同步未确认；TLS 错误时检查系统时间。'; fi
  return 0
}
if [[ $PHASE == setup ]]; then retry_stage setup setup_stage; checkpoint certificate; fi
certificate_valid() {
  local a b
  [[ -s $CERT_DIR/fullchain.pem && -s $CERT_DIR/privkey.pem && -s $CERT_DIR/cert.pem && -s $CERT_DIR/chain.pem ]] || return 1
  openssl x509 -in "$CERT_DIR/cert.pem" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -untrusted "$CERT_DIR/chain.pem" "$CERT_DIR/cert.pem" >/dev/null 2>&1 || return 1
  a=$(openssl x509 -in "$CERT_DIR/fullchain.pem" -pubkey -noout 2>/dev/null) || return 1
  b=$(openssl pkey -in "$CERT_DIR/privkey.pem" -pubout 2>/dev/null) || return 1
  [[ -n $a && $a == "$b" ]]
}
install_cert_manager() {
  local path previous='' existing_hash
  if ! exists "$STATE/cert-root-owned"; then
    if exists "$CERT_ROOT" || exists "$CERT_MANAGER" || exists /etc/systemd/system/personal-vpn-cert-v55.timer || exists /etc/systemd/system/personal-vpn-cert-v55.service; then
      log WARN '发现既有证书管理目录或服务，拒绝覆盖。'; return 1
    fi
    put cert-root-owned yes || return 1
  fi
  for path in "$STATE/acme-v55" /etc/personal-vpn-v55 "$CERT_ROOT"; do
    if exists "$path"; then [[ -d $path && ! -L $path && $(stat -c '%u:%a' "$path") == 0:700 ]] || return 1
    else mkdir -m 700 "$path" || return 1; fi
  done
  cat > "$WORK/cert-manager-v55" <<'CERT_MANAGER_V55'
#!/usr/bin/env bash
# Managed certificate lifecycle, V5.7. No user-supplied API secrets.
set -u -o pipefail
umask 077
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
STATE=/root/.personal-vpn-v52
BASE=$STATE/acme-v55
CLIENT=$BASE/acme.sh
WEBROOT=/var/www/personal-site
LE=https://acme-v02.api.letsencrypt.org/directory
STAGING=https://acme-staging-v02.api.letsencrypt.org/directory
ZERO=https://acme.zerossl.com/v2/DV90
MARKER=$BASE/restart-xray
ACTION=${1:-renew}
log(){ printf '[证书] %s\n' "$*"; }
owned_dir(){ [[ -d $1 && ! -L $1 && $(stat -c '%u:%a' "$1") == 0:700 ]]; }
owned_file(){ [[ -f $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]]; }
state_write(){ local key=$1; printf '%s\n' "$2" > "$BASE/.$key.tmp" && mv -fT "$BASE/.$key.tmp" "$BASE/$key"; }
wait_xray_listener(){
  local deadline=$((SECONDS+30)) pid rows
  while (( SECONDS < deadline )); do
    if systemctl is-active --quiet xray && pid=$(systemctl show xray -p MainPID --value 2>/dev/null) && [[ $pid =~ ^[1-9][0-9]*$ ]] && rows=$(ss -H -lntp 'sport = :443' 2>/dev/null) && [[ $rows == *"pid=$pid,"* ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}
restore_xray(){
  if [[ -f $MARKER ]]; then
    log '恢复本次验证前运行的 Xray。'
    if systemctl start xray && wait_xray_listener; then rm -f "$MARKER"; else log 'ERROR: Xray 恢复失败，保留恢复标记。'; return 1; fi
  fi
}
[[ $EUID == 0 ]] || { echo '请使用 sudo。'; exit 1; }
if [[ $ACTION == restore ]]; then restore_xray; exit $?; fi
case "$ACTION" in obtain-under-lock|renew|renew-under-lock) ;; *) exit 2;; esac
owned_dir "$STATE" && owned_dir "$BASE" && owned_file "$STATE/domain" && owned_file "$STATE/email" && owned_file "$STATE/v55-schema" || { log '状态目录或权限异常。'; exit 1; }
DOMAIN=$(cat "$STATE/domain"); EMAIL=$(cat "$STATE/email")
[[ ${#DOMAIN} -le 253 && $DOMAIN =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ && $EMAIL =~ ^[A-Za-z0-9._%+!-]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,63}$ ]] || { log '域名或邮箱状态异常。'; exit 1; }
ROOT=/etc/personal-vpn-v55/$DOMAIN
CURRENT=$ROOT/current
if [[ $ACTION == renew ]]; then
  exec 9>/root/.personal-vpn-install.lock
  flock -n 9 || { log '另一安装/续签任务运行中，本次跳过。'; exit 0; }
fi
owned_dir "$ROOT" || { log '证书存放目录权限异常。'; exit 1; }
TMP=''; PROBE=''; OLD_LINK=''; PUBLISHED=0
cleanup(){
  local rc=$?
  [[ -z $PROBE ]] || rm -f -- "$PROBE"
  [[ -z $TMP ]] || rm -f -- "$TMP"
  if ! restore_xray; then rc=1; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
restore_xray || exit 1
# Validate complete trusted chain, hostname, remaining validity and corresponding key.
valid_cert(){
  local d=$1 sec=${2:-86400} a b
  for f in cert.pem chain.pem fullchain.pem privkey.pem; do [[ -s $d/$f ]] || return 1; done
  openssl x509 -in "$d/cert.pem" -noout -checkend "$sec" >/dev/null 2>&1 || return 1
  openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -untrusted "$d/chain.pem" "$d/cert.pem" >/dev/null 2>&1 || return 1
  a=$(openssl x509 -in "$d/fullchain.pem" -pubkey -noout 2>/dev/null) || return 1
  b=$(openssl pkey -in "$d/privkey.pem" -pubout 2>/dev/null) || return 1
  [[ -n $a && $a == "$b" ]] || return 1
  [[ $(openssl x509 -in "$d/cert.pem" -noout -fingerprint -sha256) == "$(openssl x509 -in "$d/fullchain.pem" -noout -fingerprint -sha256)" ]]
}
# Renew at one third of actual lifetime remaining, capped at 30 days, minimum 3 days.
renew_margin(){
  local from to span margin
  from=$(openssl x509 -in "$CURRENT/cert.pem" -noout -startdate | cut -d= -f2-) || return 1
  to=$(openssl x509 -in "$CURRENT/cert.pem" -noout -enddate | cut -d= -f2-) || return 1
  from=$(date -d "$from" +%s) || return 1; to=$(date -d "$to" +%s) || return 1
  span=$((to-from)); ((span>0)) || return 1
  margin=$((span/3)); ((margin<=2592000)) || margin=2592000; ((margin>=259200)) || margin=259200
  printf '%s\n' "$margin"
}
mode_current(){ [[ -L $CURRENT ]] && cat "$CURRENT/method" 2>/dev/null; }
# A running HTTPS vhost must present the actual new certificate before publication is accepted.
wait_served_certificate(){
  local conf=/etc/nginx/conf.d/personal-https.conf expected got deadline remaining budget
  [[ -e $conf ]] || return 0
  grep -Fq "ssl_certificate $CURRENT/fullchain.pem;" "$conf" || { log '现有 HTTPS 证书路径不属于本工具，不自动确认新证书。'; return 1; }
  expected=$(openssl x509 -in "$CURRENT/cert.pem" -noout -fingerprint -sha256) || return 1
  deadline=$((SECONDS+30))
  while (( SECONDS < deadline )); do
    remaining=$((deadline-SECONDS)); (( remaining > 0 )) || break
    budget=$remaining; if ((budget>4)); then budget=4; fi
    if got=$(timeout "$budget" openssl s_client -connect 127.0.0.1:8443 -servername "$DOMAIN" -verify_hostname "$DOMAIN" -verify_return_error -CApath /etc/ssl/certs </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null) && [[ $got == "$expected" ]]; then
      log '本机 HTTPS 已实际提供新证书。'; return 0
    fi
    if (( SECONDS < deadline )); then sleep 1; fi
  done
  log '新证书未在本机 8443 上及时生效。'; return 1
}
# Copy only validated production files. Switch an atomic symlink; rollback if nginx rejects them.
publish(){
  local source=$1 mode=$2 gen old='' f
  valid_cert "$source" || { log '证书信任链、域名、私钥或有效期检查失败。'; return 1; }
  gen=$(mktemp -d "$ROOT/gen.XXXXXXXX") || return 1
  for f in cert.pem chain.pem fullchain.pem privkey.pem; do install -m 600 "$source/$f" "$gen/$f" || return 1; done
  printf '%s\n' "$mode" > "$gen/method" || return 1
  valid_cert "$gen" || return 1
  if [[ -e $CURRENT || -L $CURRENT ]]; then
    [[ -L $CURRENT ]] || { log '拒绝覆盖未知证书目录。'; return 1; }
    old=$(readlink "$CURRENT") || return 1
    [[ $old =~ ^gen\.[A-Za-z0-9]+$ && -d $ROOT/$old ]] || return 1
  fi
  TMP="$ROOT/.current.$$"; ln -s "${gen##*/}" "$TMP" && mv -Tf "$TMP" "$CURRENT" || return 1; TMP=''
  if ! nginx -t || ! systemctl reload nginx || ! wait_served_certificate; then
    log 'Nginx 加载新证书失败，恢复原证书链接。'
    if [[ -n $old ]]; then ln -s "$old" "$ROOT/.rollback.$$" && mv -Tf "$ROOT/.rollback.$$" "$CURRENT" || return 1; else rm -f "$CURRENT"; fi
    nginx -t && systemctl reload nginx || true
    return 1
  fi
  log "已安装可信证书：$mode；Nginx 已加载。"
  openssl x509 -in "$CURRENT/cert.pem" -noout -issuer -enddate
  return 0
}
# Do not repeatedly send production orders after errors. Separate limit per CA.
can_attempt(){
  local slot=$1 wait=$2 prev=0 now
  if owned_file "$BASE/attempt-$slot"; then prev=$(cat "$BASE/attempt-$slot"); fi
  [[ $prev =~ ^[0-9]{1,12}$ ]] || return 1
  now=$(date +%s)
  if (( now - prev < wait )); then log "$slot 冷却保护：暂不重复提交。"; return 1; fi
  return 0
}
stamp(){ state_write "attempt-$1" "$(date +%s)"; }
rate_limit(){ grep -Eiq 'rate.?limit|too many (failed|certificates|requests|new orders)|retry.after|urn:ietf:params:acme:error:rateLimited' "$1"; }
# Run bounded external clients; root-only logs. Avoid insecure TLS flags.
run_logged(){ local name=$1; shift; timeout -k 10s 240s "$@" > "$BASE/$name.log" 2>&1; local rc=$?; if ((rc!=0)); then tail -n 12 "$BASE/$name.log" >&2; fi; return "$rc"; }
# Local readiness is independent from DNS and public reachability. Never disable TLS verification.
nginx_probe_ready() {
  local port=$1 budget=$2 path=${3:-/} expected=${4:-} scheme authority rows response rc
  case $port in
    80) scheme=http; authority=$DOMAIN;;
    8443) scheme=https; authority=$DOMAIN:8443;;
    *) NGINX_READY_REASON='不支持的本机探测端口'; return 1;;
  esac
  NGINX_READY_REASON='Nginx 服务尚未 active'
  systemctl is-active --quiet nginx || return 1
  NGINX_READY_REASON="TCP $port 尚未由 Nginx 监听"
  rows=$(ss -H -lntp "sport = :$port" 2>/dev/null) || return 1
  if [[ $port == 8443 ]]; then
    if ! awk '$4=="127.0.0.1:8443" && /"nginx"/ {ok=1} END{exit !ok}' <<< "$rows"; then return 1; fi
    # This deployment reserves 8443 for loopback only, not a public listener.
    if ! awk 'NF && $4!="127.0.0.1:8443" {bad=1} END{exit bad}' <<< "$rows"; then
      NGINX_READY_REASON='8443 出现非本机监听，拒绝将其判定为安全就绪'; return 1
    fi
  else
    [[ $rows == *'"nginx"'* ]] || return 1
  fi
  local args=(-q --noproxy '*' -4fsS --connect-timeout 2 --max-time "$budget" --resolve "$DOMAIN:$port:127.0.0.1")
  if [[ -n $expected ]]; then
    if response=$(curl "${args[@]}" "$scheme://$authority$path" 2>/dev/null); then
      if [[ $response == "$expected" ]]; then NGINX_READY_REASON=''; return 0; fi
      NGINX_READY_REASON='HTTP 验证文件内容不匹配'
    else rc=$?; NGINX_READY_REASON="本机 HTTP 验证请求失败（curl=$rc）"; fi
  else
    if response=$(curl "${args[@]}" -o /dev/null -w '%{http_code}' "$scheme://$authority$path" 2>/dev/null); then
      if [[ $response =~ ^2[0-9][0-9]$ ]]; then NGINX_READY_REASON=''; return 0; fi
      NGINX_READY_REASON="本机网站返回非 2xx：$response"
    else rc=$?; NGINX_READY_REASON="本机网站尚未就绪（curl=$rc）"; fi
  fi
  return 1
}
wait_nginx_ready() {
  local port=$1 timeout_s=${2:-30} path=${3:-/} expected=${4:-} deadline remaining budget attempt=0 last_reason=''
  deadline=$((SECONDS + timeout_s))
  printf '[RUN] 等待 Nginx TCP %s 本机网站就绪（最长约 %s 秒）\n' "$port" "$timeout_s"
  while (( SECONDS < deadline )); do
    remaining=$((deadline - SECONDS)); (( remaining > 0 )) || break
    budget=$remaining; if (( budget > 4 )); then budget=4; fi
    attempt=$((attempt + 1))
    if nginx_probe_ready "$port" "$budget" "$path" "$expected"; then
      printf '[OK] Nginx TCP %s 本机验证通过（第 %s 次；未证明公网可达）\n' "$port" "$attempt"
      return 0
    fi
    if [[ $NGINX_READY_REASON != "$last_reason" ]]; then
      printf '[RUN] %s；自动等待，不重复重启或重载。\n' "$NGINX_READY_REASON"
      last_reason=$NGINX_READY_REASON
    fi
    if (( SECONDS < deadline )); then sleep 1; fi
  done
  printf '[WARN] Nginx TCP %s 本机检测超时：%s。保留进度。\n' "$port" "${NGINX_READY_REASON:-未知原因}" >&2
  systemctl show nginx -p ActiveState -p SubState -p MainPID -p Result 2>/dev/null || true
  ss -lntp "sport = :$port" || true
  return 1
}
http_probe(){
  local name value rc=0
  ufw allow 80/tcp >/dev/null || return 1
  nginx -t && systemctl start nginx && systemctl reload nginx || return 1
  install -d -m 755 "$WEBROOT/.well-known/acme-challenge" || return 1
  name="vpn-v55-$(openssl rand -hex 12)"; value=$(openssl rand -hex 16)
  PROBE="$WEBROOT/.well-known/acme-challenge/$name"
  printf '%s\n' "$value" > "$PROBE" && chmod 644 "$PROBE" || return 1
  wait_nginx_ready 80 30 "/.well-known/acme-challenge/$name" "$value" || rc=$?
  rm -f -- "$PROBE" || return 1
  PROBE=''; return "$rc"
}
prepare_acme(){
  command -v socat >/dev/null || { log '缺少 socat，请重新运行安装程序。'; return 1; }
  if ! owned_file "$CLIENT" || ! [[ -s $CLIENT && -x $CLIENT ]]; then
    TMP=$(mktemp "$BASE/.acme.XXXXXXXX") || return 1
    # Fixed official release tag; HTTPS and syntax/version check, not a signature verification.
    curl -q -fL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 10 --max-time 60 https://raw.githubusercontent.com/acmesh-official/acme.sh/3.1.7/acme.sh -o "$TMP" || return 1
    sh -n "$TMP" && grep -qx 'VER=3.1.7' "$TMP" && install -m 700 "$TMP" "$CLIENT" || return 1
    rm -f "$TMP"; TMP=''
  fi
  sh -n "$CLIENT" && grep -qx 'VER=3.1.7' "$CLIENT"
}
# ALPN validation must own port 443. Never stop another service; restart managed Xray even on failure.
release_443(){
  local lines pid row
  ufw allow 443/tcp >/dev/null || return 1
  lines=$(ss -H -lntp 'sport = :443') || return 1
  [[ -n $lines ]] || return 0
  systemctl is-active --quiet xray && owned_file "$STATE/xray-managed-sha256" && owned_file /usr/local/etc/xray/config.json || { log '443 已被未知服务占用；不会自动停止。'; return 1; }
  [[ $(sha256sum /usr/local/etc/xray/config.json | awk '{print $1}') == "$(cat "$STATE/xray-managed-sha256")" ]] || { log 'Xray 配置被修改，拒绝自动停机。'; return 1; }
  pid=$(systemctl show xray -p MainPID --value) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  while IFS= read -r row; do [[ $row == *"pid=$pid,"* ]] || { log '443 还有其他进程；不停止。'; return 1; }; done <<< "$lines"
  printf 'yes\n' > "$MARKER" || return 1
  log 'TLS-ALPN-01 续签：暂时停止本次安装的 Xray；验证结束自动恢复。'
  systemctl stop xray || { restore_xray; return 1; }
  [[ -z $(ss -H -lnt 'sport = :443') ]] || { restore_xray; return 1; }
}
# Use separate certbot directories, leaving existing system certificates and timers untouched.
certbot_http(){
  local dir=$BASE/certbot out args=()
  out=$dir/config/live/$DOMAIN
  if valid_cert "$out" 2592000 && [[ ! -L $CURRENT || $(mode_current || true) != le-http || ! -s $CURRENT/cert.pem ]]; then publish "$out" le-http; return $?; fi
  http_probe || { log '本机 HTTP 验证路径失败。'; return 1; }
  install -d -m 700 "$dir/config" "$dir/work" "$dir/logs" || return 1
  args=(certonly --non-interactive --agree-tos --email "$EMAIL" --webroot -w "$WEBROOT" -d "$DOMAIN" --cert-name "$DOMAIN" --config-dir "$dir/config" --work-dir "$dir/work" --logs-dir "$dir/logs")
  can_attempt le-http-test 300 && stamp le-http-test || return 1
  log '优先方案 1/3：Let’s Encrypt HTTP-01 (80)，先测试环境。'
  if ! run_logged le-http-test certbot "${args[@]}" --server "$STAGING" --dry-run; then return 1; fi
  can_attempt le-production 86400 && stamp le-production || return 1
  log 'HTTP 测试通过，申请正式免费证书。'
  if [[ -s $out/cert.pem ]]; then args+=(--force-renewal); else args+=(--keep-until-expiring); fi
  run_logged le-http-production certbot "${args[@]}" --server "$LE" || return 1
  publish "$out" le-http
}
# Run acme.sh using isolated config/certificate homes; no cron or profile modifications.
acme_cmd(){
  local dir=$1; shift
  install -d -m 700 "$dir" "$dir/config" "$dir/certs" || return 1
  timeout -k 10s 240s "$CLIENT" --home "$BASE" --config-home "$dir/config" --cert-home "$dir/certs" "$@"
}
acme_export(){
  local dir=$1 out=$2
  install -d -m 700 "$out" || return 1
  acme_cmd "$dir" --install-cert -d "$DOMAIN" --ecc --cert-file "$out/cert.pem" --ca-file "$out/chain.pem" --key-file "$out/privkey.pem" --fullchain-file "$out/fullchain.pem" --reloadcmd true >/dev/null 2>&1
}
acme_alpn(){
  local dir=$BASE/le-alpn stage=$BASE/le-alpn-stage rc=0
  prepare_acme || return 1
  if acme_export "$dir" "$dir/export" && valid_cert "$dir/export" 2592000 && [[ $(mode_current || true) != le-alpn ]]; then publish "$dir/export" le-alpn; return $?; fi
  can_attempt le-alpn-test 300 && can_attempt le-production 86400 || return 1
  # Register the CA accounts before interrupting service.
  acme_cmd "$stage" --register-account --server "$STAGING" -m "$EMAIL" > "$BASE/le-alpn-stage-account.log" 2>&1 || return 1
  acme_cmd "$dir" --register-account --server "$LE" -m "$EMAIL" > "$BASE/le-alpn-account.log" 2>&1 || return 1
  release_443 || return 1
  stamp le-alpn-test || { restore_xray; return 1; }
  log '优先方案 2/3：Let’s Encrypt TLS-ALPN-01 (443)，先测试环境。'
  if ! acme_cmd "$stage" --issue --server "$STAGING" --alpn -d "$DOMAIN" --keylength ec-256 --force > "$BASE/le-alpn-test.log" 2>&1; then
    tail -n 12 "$BASE/le-alpn-test.log" >&2; restore_xray; return 1
  fi
  stamp le-production || { restore_xray; return 1; }
  log '443 测试通过，申请正式免费证书。'
  acme_cmd "$dir" --issue --server "$LE" --alpn -d "$DOMAIN" --keylength ec-256 --force > "$BASE/le-alpn-production.log" 2>&1 || rc=$?
  restore_xray || return 1
  if ((rc!=0)); then tail -n 12 "$BASE/le-alpn-production.log" >&2; return 1; fi
  acme_export "$dir" "$dir/export" && publish "$dir/export" le-alpn
}
zerossl_http(){
  local dir=$BASE/zero-http
  prepare_acme || return 1
  if acme_export "$dir" "$dir/export" && valid_cert "$dir/export" 2592000 && [[ $(mode_current || true) != zero-http ]]; then publish "$dir/export" zero-http; return $?; fi
  http_probe || return 1
  can_attempt zero-production 86400 && stamp zero-production || return 1
  log '备用方案 3/3：ZeroSSL 免费 ACME (HTTP-01)，邮箱自动注册；无需手工 EAB/Key。'
  if ! acme_cmd "$dir" --register-account --server "$ZERO" -m "$EMAIL" > "$BASE/zero-account.log" 2>&1; then tail -n 12 "$BASE/zero-account.log" >&2; return 1; fi
  if ! acme_cmd "$dir" --issue --server "$ZERO" -w "$WEBROOT" -d "$DOMAIN" --keylength ec-256 --force > "$BASE/zero-http-production.log" 2>&1; then tail -n 12 "$BASE/zero-http-production.log" >&2; return 1; fi
  acme_export "$dir" "$dir/export" && publish "$dir/export" zero-http
}
# Successful method is preferred on renewal; initial priority always LE HTTP then LE ALPN then ZeroSSL.
margin=2592000
if [[ $ACTION == obtain-under-lock ]] && valid_cert "$CURRENT"; then log '复用本版已经签发的可信证书。'; exit 0; fi
if [[ $ACTION != obtain-under-lock ]] && valid_cert "$CURRENT"; then
  margin=$(renew_margin) || margin=1209600
  if valid_cert "$CURRENT" "$margin"; then log '证书尚未进入续签窗口，无需申请。'; exit 0; fi
fi
methods=(le-http le-alpn zero-http)
if [[ $ACTION != obtain-under-lock ]]; then
  case $(mode_current || true) in le-alpn) methods=(le-alpn le-http zero-http);; zero-http) methods=(zero-http le-http le-alpn);; esac
fi
for mode in "${methods[@]}"; do
  case $mode in le-http) certbot_http && exit 0;; le-alpn) acme_alpn && exit 0;; zero-http) zerossl_http && exit 0;; esac
  if [[ -f $MARKER ]]; then restore_xray || exit 1; fi
  log "$mode 未成功，自动尝试剩余免费方式。"
done
log 'STOP: 所有无 DNS Key 的验证方式均未成功。不会创建自签证书冒充可信证书，也不会删除现有证书。'
log "请核对域名 $DOMAIN 的公网 A 记录、CAA、系统时间以及 TCP 80/443 入站；若两个端口均不可达，不能只靠域名和邮箱完成公网信任验证。"
log "诊断日志仅 root 可读：$BASE/*.log；保存进度。"
exit 1
CERT_MANAGER_V55
  bash -n "$WORK/cert-manager-v55" || return 1
  if owned_file "$CERT_MANAGER" && ! cmp -s "$WORK/cert-manager-v55" "$CERT_MANAGER"; then
    existing_hash=$(sha256sum -- "$CERT_MANAGER" | awk '{print $1}') || return 1
    if [[ $existing_hash == b76762f75f3dc774b86aff14c905d05ef70bb6532d2cc68c2bdc2367e8c362f9 ]]; then
      previous="$WORK/cert-manager-before-v57"
      install -m 600 "$CERT_MANAGER" "$previous" || return 1
      log OK '识别旧版原始证书管理程序，安全升级；现有证书及续签状态保留。'
    else
      log WARN '旧证书管理程序已修改或版本未知，拒绝覆盖。'; return 1
    fi
  fi
  managed_install "$WORK/cert-manager-v55" "$CERT_MANAGER" 700 root "$previous" || return 1
  if [[ -n $previous ]]; then rm -f -- "$previous" || return 1; fi
  if ! command -v socat >/dev/null; then apt_retry -y install socat || return 1; fi
  return 0
}
issue_certificate() {
  install_cert_manager || return 1
  "$CERT_MANAGER" obtain-under-lock || return 1
  certificate_valid || return 1
  CERT_MODE=$(cat "$CERT_DIR/method") || return 1
  case $CERT_MODE in le-http|le-alpn|zero-http) ;; *) return 1;; esac
  put cert-mode "$CERT_MODE"
}
if [[ $PHASE == certificate ]]; then
  STEP=certificate
  certificate_recommendation
  if ! issue_certificate; then stop '免费验证方式未完成。保存进度；不要重装或重复提交正式申请。查看证书诊断日志后重新运行。'; fi
  checkpoint https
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
  wait_nginx_ready 8443 30 || return 1
}
if [[ $PHASE == https ]]; then retry_stage https-nginx https_stage; checkpoint renewal; fi
renewal_stage() {
  install_cert_manager || return 1
  certificate_valid || return 1
  cat > "$WORK/personal-vpn-cert-v55.service" <<'UNIT'
[Unit]
Description=Personal VPN free ACME certificate renewal and fallback
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
UMask=0077
ExecStart=/usr/local/sbin/personal-vpn-cert-v55 renew
ExecStopPost=/usr/local/sbin/personal-vpn-cert-v55 restore
TimeoutStartSec=40min
TimeoutStopSec=60s
UNIT
  cat > "$WORK/personal-vpn-cert-v55.timer" <<'UNIT'
[Unit]
Description=Daily free ACME renewal check
[Timer]
OnCalendar=*-*-* 03:35:00
RandomizedDelaySec=20min
Persistent=true
OnBootSec=15min
[Install]
WantedBy=timers.target
UNIT
  managed_install "$WORK/personal-vpn-cert-v55.service" /etc/systemd/system/personal-vpn-cert-v55.service 644 || return 1
  managed_install "$WORK/personal-vpn-cert-v55.timer" /etc/systemd/system/personal-vpn-cert-v55.timer 644 || return 1
  systemctl daemon-reload && systemctl enable --now "$CERT_TIMER" && systemctl is-enabled --quiet "$CERT_TIMER" && systemctl is-active --quiet "$CERT_TIMER" || return 1
  # A production issuance proves validation worked once; the scheduled job uses the same paths.
  # Do not force a fresh production renewal just to test the timer.
  "$CERT_MANAGER" renew-under-lock || return 1
  log OK '免费自动续签定时器已启用；已运行到期检查。真实未来续签仍取决于域名和公网。'
}
if [[ $ACTION == repair ]]; then
  STEP=certificate-repair
  install_cert_manager || stop '证书维护程序安装失败。'
  "$CERT_MANAGER" renew-under-lock || stop '证书维护失败；已有证书保留。'
  retry_stage renewal renewal_stage
  wait_nginx_ready 8443 30 || stop '证书维护后的本机 HTTPS 检测未通过。'
  log OK '证书维护完成；未改变节点凭证。'; exit 0
fi
if [[ $PHASE == renewal ]]; then retry_stage renewal renewal_stage; checkpoint xray-install; fi
xray_install_stage() {
  local p before
  if ! exists "$STATE/xray-owned"; then
    for p in "$XRAY" /usr/local/etc/xray /usr/local/share/xray /var/log/xray /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d /etc/logrotate.d/xray; do
      if exists "$p"; then log WARN "发现既有 Xray 文件 $p，拒绝接管。"; return 1; fi
    done
    if id xray >/dev/null 2>&1 || getent group xray >/dev/null 2>&1; then log WARN '已存在 Xray 用户/组，不自动接管。'; return 1; fi
    put xray-owned yes || return 1
  fi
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
# V5.7 readiness fix: systemd active is not proof that the listening socket is ready.
# No DNS routing or TLS verification is bypassed; tests below are explicitly loopback-only.
xray_probe_ready() {
  local budget=${1:-4} pid listeners http_code rc
  XRAY_READY_REASON='Xray 服务尚未进入 active 状态'
  systemctl is-active --quiet xray || return 1
  XRAY_READY_REASON='尚未获取 Xray 服务主进程 PID'
  pid=$(systemctl show xray -p MainPID --value 2>/dev/null) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  XRAY_READY_REASON='TCP 443 尚未由当前 Xray 主进程监听'
  listeners=$(ss -H -lntp 'sport = :443' 2>/dev/null) || return 1
  [[ $listeners == *"pid=$pid,"* ]] || return 1
  # Test the normal local HTTPS path. The separate authenticated VLESS selftest remains mandatory.
  if http_code=$(curl -q --noproxy '*' -4fsS --connect-timeout 2 --max-time "$budget" --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$DOMAIN/" 2>/dev/null); then
    if [[ $http_code =~ ^2[0-9][0-9]$ ]]; then XRAY_READY_REASON=''; return 0; fi
    XRAY_READY_REASON="本地 HTTPS 返回非 2xx 状态：$http_code"
  else
    rc=$?
    XRAY_READY_REASON="本地 HTTPS 尚未就绪（curl=$rc）"
  fi
  return 1
}
wait_xray_ready() {
  local timeout_s=${1:-30} deadline remaining budget attempt=0 last_reason=''
  deadline=$((SECONDS + timeout_s))
  log RUN "等待 Xray 本地 TCP 443 与 HTTPS 就绪（最长约 ${timeout_s} 秒）"
  while (( SECONDS < deadline )); do
    remaining=$((deadline - SECONDS)); (( remaining > 0 )) || break
    budget=$remaining; if (( budget > 4 )); then budget=4; fi
    attempt=$((attempt + 1))
    if xray_probe_ready "$budget"; then
      log OK "Xray 443 实际监听且本地 HTTPS 验证通过（第 $attempt 次检测；尚未证明公网可达）"
      return 0
    fi
    if [[ $XRAY_READY_REASON != "$last_reason" ]]; then
      log RUN "$XRAY_READY_REASON；自动等待重试，不重启服务。"
      last_reason=$XRAY_READY_REASON
    fi
    if (( SECONDS < deadline )); then sleep 1; fi
  done
  log WARN "Xray 本地就绪检查超时：${XRAY_READY_REASON:-未知原因}。保留证书和节点参数，不进入下一阶段。"
  systemctl show xray -p ActiveState -p SubState -p MainPID -p Result 2>/dev/null || true
  ss -lntp '( sport = :443 or sport = :8443 )' || true
  if curl -q --noproxy '*' -4fsS --connect-timeout 2 --max-time 5 --resolve "$DOMAIN:8443:127.0.0.1" "https://$DOMAIN:8443/" >/dev/null; then
    log WARN 'Nginx 8443 本地 HTTPS 正常；请检查 Xray 的监听和转发服务日志。'
  else
    log WARN 'Nginx 8443 本地 HTTPS 也未通过；请检查 Nginx 服务、证书和监听。'
  fi
  return 1
}
ensure_xray_ready() {
  if ! systemctl is-active --quiet xray; then
    systemctl start xray || return 1
  fi
  wait_xray_ready 30
}
configuration_stage() {
  local config_unchanged=no security_unchanged=no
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
  if cmp -s "$WORK/config.json" /usr/local/etc/xray/config.json; then config_unchanged=yes; fi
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
  if cmp -s "$WORK/security-xray.conf" /etc/systemd/system/xray.service.d/90-security.conf; then security_unchanged=yes; fi
  managed_install "$WORK/security-xray.conf" /etc/systemd/system/xray.service.d/90-security.conf 644 || return 1
  systemctl daemon-reload && systemctl enable xray || return 1
  if [[ $config_unchanged == yes && $security_unchanged == yes ]] && xray_probe_ready 4; then
    log OK '已有配置未改变且 Xray 本地 HTTPS 正常，复用运行中的服务，不重复重启。'
  else
    systemctl restart xray || return 1
  fi
  put xray-managed-sha256 "$(sha256sum /usr/local/etc/xray/config.json | awk '{print $1}')" || return 1
  wait_xray_ready 30 || return 1
}
if [[ $PHASE == configuration ]]; then retry_stage xray-configuration configuration_stage; checkpoint selftest; fi
selftest_stage() {
  local test_port test_ip attempt deadline rc
  stop_test
  ensure_xray_ready || return 1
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
  deadline=$((SECONDS+30))
  while (( SECONDS < deadline )); do
    kill -0 "$TEST_PID" 2>/dev/null || { stop_test; return 1; }
    if ss -H -lntp "sport = :$test_port" | grep -Fq "pid=$TEST_PID,"; then break; fi
    sleep 1
  done
  if ! ss -H -lntp "sport = :$test_port" | grep -Fq "pid=$TEST_PID,"; then stop_test; return 1; fi
  for attempt in 1 2 3; do
    if test_ip=$(curl -q --config "$WORK/curl-test.conf" -fsS --connect-timeout 10 --max-time 25 "$IP_ENDPOINT"); then rc=0; break; else rc=$?; fi
    # Do not retry certificate validation errors as if they were harmless network failures.
    case $rc in 5|6|7|28|35|52|55|56|97) ;; *) break;; esac
    log WARN "本地代理自检暂未通过（curl=$rc，第 $attempt/3 次）。"
    if (( attempt < 3 )); then sleep 2; fi
  done
  stop_test
  (( rc == 0 )) || return 1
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
  record_file /root/xray-network-before.txt || return 1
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
  if ! certificate_valid; then "$CERT_MANAGER" renew-under-lock || return 1; fi
  renewal_stage || return 1
  CERT_MODE=$(cat "$CERT_DIR/method") || return 1
  put cert-mode "$CERT_MODE" || return 1
  wait_nginx_ready 8443 30 || return 1
  ensure_xray_ready || return 1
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
if ! openssl x509 -in "/etc/personal-vpn-v55/$D/current/fullchain.pem" -noout -checkend 1209600 >/dev/null 2>&1; then
  echo 'WARN: 网站证书不足 14 天或无效；请运行 sudo vless-cert-renew。' >&2
fi
VLESS_COMMAND
  cat > "$WORK/vless-cert-renew" <<'CERT_RENEW_COMMAND'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo '请使用 sudo vless-cert-renew'; exit 1; }
/usr/local/sbin/personal-vpn-cert-v55 renew
D=$(cat /root/vpn-domain.txt)
openssl x509 -in "/etc/personal-vpn-v55/$D/current/fullchain.pem" -noout -issuer -dates
CERT_RENEW_COMMAND
  bash -n "$WORK/vless" && bash -n "$WORK/vless-cert-renew" || return 1
  managed_install "$WORK/vless" /usr/local/bin/vless 755 && managed_install "$WORK/vless-cert-renew" /usr/local/bin/vless-cert-renew 755 || return 1
  /usr/local/bin/vless >/dev/null || return 1
  return 0
}
if [[ $PHASE == finish ]]; then retry_stage finish finish_stage; checkpoint complete; fi
rm -f -- "$WORK/uuid" "$WORK/keys" "$WORK/sid" "$WORK/config.json" "$WORK/node.txt" "$WORK/client-test.json" "$WORK/client-test.log" "$WORK/curl-test.conf" "$WORK/official-config.json" "$WORK/test-port" "$WORK/generated-ok"
printf '\n========== V5.7 本机部署完成（公网连通待验收） ==========\nUbuntu: %s\n【域名】%s\n证书模式: %s\nBBR: %s\n' "$VERSION_ID" "$DOMAIN" "$CERT_MODE" "$(get bbr || true)"
printf '%s\n' '获取节点：vless 或 sudo vless。' '证书维护：sudo vless-cert-renew。' '服务器本地自测通过不代表公网可达；请在电脑 PowerShell 执行：'
printf 'Test-NetConnection %s -Port 443\n' "$DOMAIN"
printf '%s\n' '然后导入客户端并完成 TUN、DNS、IPv6、断网保护验收。单台 VPS 无法保证匿名；切勿公开分享凭证。'
log OK '免费证书；已启用自动续签与 Nginx 重载。ALPN 续签可能短暂中断 Xray。'
printf '%s\n' '卸载或管理：重新运行本安装脚本，选 2 卸载；或使用 --uninstall。'
if [[ -e /var/run/reboot-required ]]; then log WARN '系统更新需要计划重启；先验证备用 SSH 登录，不自动重启。'; fi
