#!/usr/bin/env bash
# REALITY 伪装目标每日健康巡检与 Telegram 告警。请在【节点服务器】上运行。
# Daily health monitor & Telegram alerter for REALITY camouflage targets. Run on your proxy node.
#
# 检查项 / Checks:
#   1. 域名能否解析、节点能否连上 443（连不上 = 客户端无法连接该节点）
#   2. 是否仍支持 TLS 1.3 + X25519 + H2，证书链与主机名是否有效
#   3. 证书剩余有效期（默认少于 14 天告警）
#   4. 首页 GET 是否成功，首跳是否留在同站
#   5. 域名解析 IP 是否发生变化（变化可能失去「同网段」伪装优势）
#
# 用法 / Usage:
#   bash reality_target_monitor.sh --install 域名1 [域名2 ...]   安装配置 + 每天 09:00 自动巡检
#   bash reality_target_monitor.sh                               按配置巡检一次（供定时任务调用）
#   bash reality_target_monitor.sh --check 域名1 [域名2 ...]     临时单次检查指定域名（不改配置、不发 TG）
#   bash reality_target_monitor.sh --test                        巡检一次并发送测试消息，确认 Telegram 可达
#   bash reality_target_monitor.sh --uninstall                   移除定时任务
#   bash reality_target_monitor.sh --en [...]                    英文输出 / English mode
# Avoid tracing or exporting secrets loaded later, even under bash -x / -a.
set +x +a
set -u
umask 077
export LC_ALL=C
unset TG_TOKEN TG_CHAT

CONF=${REALITY_MONITOR_CONF:-/etc/reality-monitor.conf}
STATE_DIR=${REALITY_MONITOR_STATE:-/var/lib/reality-monitor}
LOG=${REALITY_MONITOR_LOG:-/var/log/reality-monitor.log}
OPENSSL_EXPLICIT=${OPENSSL:+1}
O=${OPENSSL:-openssl}
TO=${TIMEOUT:-8}
CA_FILE=${SSL_CERT_FILE:-}
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
SELF=$(readlink -f "$0" 2>/dev/null || perl -MCwd=abs_path -e 'print abs_path($ARGV[0])' "$0" 2>/dev/null || echo "$0")

TARGETS=""; TG_TOKEN=""; TG_CHAT=""; NODE_NAME="$(hostname)"; WARN_DAYS=14; UI_LANG=${UI_LANG:-zh}
CLI_LANG=""
CN_CHECK=0
CLI_CN=""
CN_HELPER="$(dirname "$SELF")/reality_cn.pl"
ACTION="run"
ARGS=()

msg() { if [ "$UI_LANG" = "en" ]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }
die() { printf '%s\n' "$*" >&2; exit 1; }

valid_domain() {
  local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
  local pattern="^${label}(\.${label})*$"
  [[ ${#1} -le 253 && "$1" =~ $pattern ]]
}

parse_domain() {
  local pattern='^(https?://)?([A-Za-z0-9.-]+)(:[0-9]{1,5})?([/?#][^[:space:]]*)?$'
  local domain
  [[ "$1" =~ $pattern ]] || return 1
  domain=${BASH_REMATCH[2]%.}
  valid_domain "$domain" || return 1
  printf '%s\n' "$domain"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --en) CLI_LANG="en" ;;
    --zh) CLI_LANG="zh" ;;
    --cn) CLI_CN=1 ;;
    --no-cn) CLI_CN=0 ;;
    --install) ACTION="install" ;;
    --uninstall) ACTION="uninstall" ;;
    --test) ACTION="test" ;;
    --check) ACTION="check" ;;
    -h|--help) ACTION="help" ;;
    -*)
      printf 'Unknown option / 未知参数: %s\n' "$1" >&2; exit 1 ;;
    *)
      clean_d=$(parse_domain "$1") || die "$(msg '无效的域名' 'Invalid domain')"
      ARGS+=("$clean_d") ;;
  esac
  shift
done

# Read the legacy KEY="value" format as data. Never source or eval a config.
load_config() {
  local line key value
  local skip='^[[:space:]]*(#.*)?$'
  local entry='^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$'
  local quoted='^"([^"]*)"[[:space:]]*(#.*)?$'
  local single="^'([^']*)'[[:space:]]*(#.*)?$"
  local bare='^([^[:space:]]*)[[:space:]]*(#.*)?$'
  [ ! -L "$CONF" ] || return 1
  [ -e "$CONF" ] || return 0
  [ -f "$CONF" ] && [ -r "$CONF" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ $skip ]] && continue
    [[ "$line" =~ $entry ]] || return 1
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if [[ "$value" =~ $quoted || "$value" =~ $single || "$value" =~ $bare ]]; then
      value=${BASH_REMATCH[1]}
    else
      return 1
    fi
    case "$key" in
      TARGETS) TARGETS=$value ;;
      NODE_NAME) NODE_NAME=$value ;;
      TG_TOKEN) TG_TOKEN=$value ;;
      TG_CHAT) TG_CHAT=$value ;;
      WARN_DAYS) WARN_DAYS=$value ;;
      UI_LANG) UI_LANG=$value ;;
      CN_CHECK) CN_CHECK=$value ;;
      *) return 1 ;;
    esac
  done < "$CONF"
  [[ -z "$TG_TOKEN" || "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || return 1
  [[ -z "$TG_CHAT" || "$TG_CHAT" =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]] || return 1
  [[ "$WARN_DAYS" =~ ^[0-9]{1,6}$ ]] || return 1
  [[ "$CN_CHECK" = 0 || "$CN_CHECK" = 1 ]] || return 1
  [[ "$UI_LANG" = zh || "$UI_LANG" = en ]]
}

case "$ACTION" in
  help|check|uninstall) ;;
  *) load_config || die "$(msg '配置文件无效或无法读取' 'Invalid or unreadable configuration')" ;;
esac
[ -n "$CLI_LANG" ] && UI_LANG="$CLI_LANG"
[ -z "$CLI_CN" ] || CN_CHECK=$CLI_CN

show_help() {
  if [ "$UI_LANG" = "en" ]; then
    cat <<'EOF'
Usage:
  bash reality_target_monitor.sh --install d1.com [d2.com ...]  Install config & daily 09:00 cron job (requires root)
  bash reality_target_monitor.sh                                Run check once using /etc/reality-monitor.conf
  bash reality_target_monitor.sh --check d1.com [d2.com ...]    One-off check without root/config/Telegram
  bash reality_target_monitor.sh --test                         Run check once & send a test Telegram alert
  bash reality_target_monitor.sh --uninstall                    Remove cron job
  bash reality_target_monitor.sh --en | --zh                    Switch English / Chinese output
  bash reality_target_monitor.sh --cn | --no-cn                 Include / disable public China evidence (sends names to GreatFire)

Config file (/etc/reality-monitor.conf):
  TARGETS="www.cisco.com"    Space-separated camouflage domains monitored on this node
  NODE_NAME="US-LAX-01"      Node label shown in alerts
  TG_TOKEN=""  TG_CHAT=""    Optional Telegram Bot token & chat_id (logs only if empty)
  WARN_DAYS=14               Alert when certificate expires in fewer than WARN_DAYS days
  UI_LANG="en"               Alert language ("zh" or "en")
  CN_CHECK=0                 Optional GreatFire and GFWList lookup (0 or 1)
EOF
  else
    cat <<'EOF'
用法：
  bash reality_target_monitor.sh --install 域名1 [域名2 ...]   安装配置 + 每天 09:00 自动检查（需 root）
  bash reality_target_monitor.sh                               按配置文件巡检一次（定时任务默认调用）
  bash reality_target_monitor.sh --check 域名1 [域名2 ...]     单次临时检查指定域名（无需 root，不改配置）
  bash reality_target_monitor.sh --test                        检查一次并发送测试提醒，确认 Telegram 可收到
  bash reality_target_monitor.sh --uninstall                   删除定时任务
  bash reality_target_monitor.sh --en | --zh                   切换英文 / 中文输出
  bash reality_target_monitor.sh --cn | --no-cn                开启 / 关闭大陆可达性参考（将域名发送至 GreatFire）

配置文件 /etc/reality-monitor.conf（--install 会自动生成，可手动编辑）：
  TARGETS="www.cisco.com"          本节点在用的伪装目标（多个用空格分隔）
  NODE_NAME="US-LAX-REALITY-01"    告警消息中显示的节点名称
  TG_TOKEN=""  TG_CHAT=""          Telegram 机器人 token 与接收方 chat_id（留空则仅写日志）
  WARN_DAYS=14                     证书剩余天数少于该值时提前告警
  UI_LANG="zh"                     告警语言（zh 或 en）
  CN_CHECK=0                       是否查询 GreatFire 和 GFWList（1 开启）
EOF
  fi
}

[ "$ACTION" = "help" ] && { show_help; exit 0; }
[[ "$TO" =~ ^[1-9][0-9]*$ ]] || die "$(msg 'TIMEOUT 必须为正整数' 'TIMEOUT must be a positive integer')"
[[ "$UI_LANG" = zh || "$UI_LANG" = en ]] || die 'Invalid UI_LANG'

setup_openssl() {
  local ver cand
  if [ -z "${OPENSSL_EXPLICIT:-}" ] && command -v "$O" >/dev/null 2>&1; then
    ver=$("$O" version 2>/dev/null || true)
    case "$ver" in
      LibreSSL*)
        for cand in /opt/homebrew/opt/openssl/bin/openssl /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl /opt/local/bin/openssl; do
          if [ -x "$cand" ] && "$cand" version 2>/dev/null | grep -q '^OpenSSL '; then O="$cand"; break; fi
        done ;;
    esac
  fi
  command -v "$O" >/dev/null 2>&1 || die "$(msg "缺少 ${O}，请先安装 openssl" "Missing $O; please install OpenSSL 1.1.1+")"
  ver=$("$O" version 2>/dev/null || true)
  case "$ver" in
    "OpenSSL 1.1.1"*|"OpenSSL "[3-9].*) ;;
    *) die "$(msg "需要 OpenSSL 1.1.1+（当前 ${ver}）" "OpenSSL 1.1.1+ required ($ver)")" ;;
  esac
  if [ -z "$CA_FILE" ]; then
    for cand in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
      if [ -s "$cand" ]; then CA_FILE="$cand"; break; fi
    done
  fi
}

for c in perl curl; do
  command -v "$c" >/dev/null 2>&1 || die "$(msg "缺少 ${c}，请先安装" "Missing required command: $c")"
done
setup_openssl
CURL_TLS=--tlsv1.3
if [[ "$OSTYPE" == darwin* ]] && curl -q -V | head -1 | grep -Eq ' LibreSSL/| SecureTransport'; then
  CURL_TLS=--tlsv1.2
fi

tmo() { if command -v timeout >/dev/null 2>&1; then timeout "$TO" "$@"; else perl -e 'alarm shift; exec @ARGV' "$TO" "$@"; fi; }
log() {
  local line
  line="$(date '+%F %T') $*"
  if [ "$ACTION" = "check" ]; then
    printf '%s\n' "$line"
  else
    printf '%s\n' "$line" | tee -a "$LOG" 2>/dev/null || printf '%s\n' "$line"
  fi
}
resolve4() {
  local ip=""
  if command -v getent >/dev/null 2>&1; then ip=$(getent ahostsv4 "$1" 2>/dev/null | awk 'NR==1{print $1}'); fi
  if [ -z "$ip" ] && command -v dig >/dev/null 2>&1; then ip=$(dig +short A "$1" 2>/dev/null | grep -E '^[0-9.]+$' | head -1); fi
  if [ -z "$ip" ]; then ip=$(perl -MSocket -e '$a=inet_aton($ARGV[0]); print inet_ntoa($a) if $a' "$1" 2>/dev/null); fi
  echo "$ip"
}
is_same_site() {
  local d=${1#www.} h=${2#www.}
  d=${d%.}; h=${h%.}
  [ "$h" = "$d" ] && return 0
  case "$d" in *.*) [[ "$h" == *".$d" ]] && return 0 ;; esac
  case "$h" in *.*) [[ "$d" == *".$h" ]] && return 0 ;; esac
  return 1
}
cert_days_left() {
  perl -MTime::Local -e '
    my %m=(Jan=>0,Feb=>1,Mar=>2,Apr=>3,May=>4,Jun=>5,Jul=>6,Aug=>7,Sep=>8,Oct=>9,Nov=>10,Dec=>11);
    if ($ARGV[0] =~ /([A-Z][a-z]{2})\s+(\d+)\s+(\d+):(\d+):(\d+)\s+(\d{4})/) {
      print int((timegm($5,$4,$3,$2,$m{$1},$6-1900) - time()) / 86400);
    }' "$1" 2>/dev/null || true
}
send_telegram() {
  local text="[$NODE_NAME] $1" response
  # Only validated token/chat fields enter curl's config. The message is separate
  # data, never a config directive. Nothing sensitive is passed in argv.
  response=$(curl -q -fsS -m 15 --config - --data-urlencode 'text@/dev/fd/3' 3<<<"$text" 2>/dev/null <<EOF
url = "https://api.telegram.org/bot${TG_TOKEN}/sendMessage"
data-urlencode = "chat_id=${TG_CHAT}"
EOF
  ) || return 1
  printf '%s' "$response" | perl -MJSON::PP -0777 -e '
    my $reply = decode_json(scalar <STDIN>);
    exit(ref($reply) eq "HASH" && JSON::PP::is_bool($reply->{ok}) && $reply->{ok} ? 0 : 1);
  ' 2>/dev/null
}

notify() {
  log "$(msg '告警：' 'ALERT: ')$1"
  [ "$ACTION" != check ] || return 0
  if [ -z "$TG_TOKEN" ] && [ -z "$TG_CHAT" ] && [ "$ACTION" != test ]; then
    return 0
  fi
  if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ] || ! send_telegram "$1"; then
    log "$(msg 'Telegram 发送失败，请检查配置及网络' 'Telegram delivery failed; check configuration and network')"
    return 2
  fi
}

# Check the actual GET response, including sites where HEAD returns a different
# status. A capped body is fine once the response headers have been received.
check_homepage() {
  local d=$1 ip=$2 meta code url host rc=0
  local redirect='^https?://([a-z0-9.-]+)(:[0-9]+)?([/?#].*)?$'
  meta=$(curl -q -sS -A "$UA" -o /dev/null -m "$TO" --http2 "$CURL_TLS" \
    --noproxy '*' --resolve "$d:443:$ip" --max-filesize 65536 \
    -w '%{http_code}|%{redirect_url}' "https://$d/" 2>&1) || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 63 ] && \
      ! { [ "$rc" = 56 ] && [[ "$meta" == *"Maximum file size exceeded"* ]]; }; then
    msg '首页请求失败' 'Homepage request failed'
    return 1
  fi
  IFS='|' read -r code url <<<"${meta##*$'\n'}"
  case "$code" in
    2[0-9][0-9]) return 0 ;;
    3[0-9][0-9])
      url=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
      if [[ "$url" =~ $redirect ]]; then
        host=${BASH_REMATCH[1]}
        if valid_domain "${host%.}"; then
          is_same_site "$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')" "$host" && return 0
          msg "首页跳转到其他域名 ${host}" "Homepage redirects to external domain ${host}"
          return 1
        fi
      fi
      msg '首页跳转地址无效' 'Invalid homepage redirect' ;;
    [0-9][0-9][0-9]) msg "首页返回 HTTP ${code}" "Homepage returned HTTP ${code}" ;;
    *) msg '未收到有效 HTTP 响应' 'Invalid HTTP response' ;;
  esac
  return 1
}

check_one() {
  local d=$1 track_state=${2:-1} ip res end_s days="" homepage_issue last
  local problems=()
  ip=$(resolve4 "$d")
  if [ -z "$ip" ]; then
    msg "${d}：域名解析失败，客户端可能无法连接该节点，请立即更换伪装目标" \
        "$d: DNS resolution failed; clients may fail to connect — replace target immediately"
    return 1
  fi

  # 先不强制 -tls1_3，以便区分「完全连不上 443」与「协议降级」；再用 -groups X25519 单独验证密钥交换
  res=$(echo | tmo "$O" s_client ${CA_FILE:+-CAfile "$CA_FILE"} -connect "$ip:443" -servername "$d" -alpn h2 -verify_hostname "$d" 2>&1 | tr -d '\000') || true
  if ! echo "$res" | grep -qE "BEGIN CERTIFICATE|Server certificate"; then
    msg "${d}（${ip}）：节点无法连接该网站 443 端口，请立即更换伪装目标" \
        "$d ($ip): Cannot connect to port 443 from node — replace target immediately"
    return 1
  fi
  echo "$res" | grep -q "TLSv1.3" || problems+=("$(msg '不再支持 TLS 1.3' 'TLS 1.3 no longer supported')")
  if ! echo | tmo "$O" s_client ${CA_FILE:+-CAfile "$CA_FILE"} -connect "$ip:443" -servername "$d" -tls1_3 -groups X25519 -alpn h2 2>&1 | tr -d '\000' | grep -qi "X25519"; then
    problems+=("$(msg '不再支持 X25519' 'X25519 no longer supported')")
  fi
  echo "$res" | grep -q "ALPN protocol: h2" || problems+=("$(msg '不再支持 H2' 'HTTP/2 (h2) no longer supported')")
  echo "$res" | grep -q "Verify return code: 0 (ok)" || problems+=("$(msg '证书无效或已过期' 'Certificate invalid or expired')")

  end_s=$(echo "$res" | "$O" x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  if [ -n "$end_s" ]; then
    days=$(cert_days_left "$end_s")
    if [ -n "$days" ] && [ "$days" -lt "$WARN_DAYS" ]; then
      problems+=("$(msg "证书仅剩 ${days} 天到期" "Certificate expires in ${days} day(s)")")
    fi
  fi

  homepage_issue=$(check_homepage "$d" "$ip") || problems+=("$homepage_issue")

  if [ "$track_state" = 1 ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    last=$(cat "$STATE_DIR/$d.ip" 2>/dev/null || true)
    if [ -n "$last" ] && [ "$last" != "$ip" ]; then
      problems+=("$(msg "解析 IP 变化：$last -> ${ip}（若原为同网段，请确认是否仍同网段）" "Resolved IP changed: $last -> $ip (verify same-subnet status)")")
    fi
    printf '%s\n' "$ip" > "$STATE_DIR/$d.ip" 2>/dev/null || true
  fi

  if [ ${#problems[@]} -gt 0 ]; then
    local joined sep
    sep=$(msg '；' '; ')
    joined=$(printf "%s${sep}" "${problems[@]}")
    joined=${joined%"$sep"}
    msg "${d}（${ip}）：$joined" "$d ($ip): $joined"
    return 1
  elif [ "$track_state" = 0 ]; then
    msg "正常：${d}（${ip}），证书剩余 ${days:-?} 天" "OK: $d ($ip), cert ${days:-?} days remaining"
  fi
  return 0
}

# Third-party observations are independent from local uptime. Preserve the last
# usable observation on outages and retry changes after delivery failures.
check_cn_changes() {
  local track=$1 rows host state summary path previous
  local status=0
  shift
  if ! rows=$(perl "$CN_HELPER" monitor "$UI_LANG" "$@"); then
    log "$(msg '大陆可达性检查不可用' 'China evidence check unavailable')"
    return 0
  fi
  while IFS=$'\t' read -r host state summary; do
    valid_domain "$host" || continue
    log "$summary"
    [ "$track" = 1 ] && [ "$state" != unknown ] || continue
    path="$STATE_DIR/$host.cn"
    mkdir -p "$STATE_DIR" || continue
    previous=$(cat "$path" 2>/dev/null || true)
    [ "$state" != "$previous" ] || continue
    if [ "$state" != reachable ] || [ -n "$previous" ]; then
      if ! notify "$(msg '大陆可达性记录变化' 'China evidence changed') — $summary"; then
        status=2
        continue
      fi
    fi
    printf '%s\n' "$state" > "$path"
  done <<<"$rows"
  return "$status"
}

run_check() {
  local list=${1:-$TARGETS} track=${2:-1}
  [ -n "$list" ] || die "$(msg '未配置伪装目标：请先运行 --install 域名（或用 --check 域名 临时检查）' 'No targets configured: run --install <domain> first (or --check <domain>)')"
  local d item all="" status=0
  local domains=()
  read -r -a domains <<<"$list"
  [ "${#domains[@]}" -gt 0 ] || die "$(msg '未配置伪装目标' 'No targets configured')"
  for d in "${domains[@]}"; do
    valid_domain "$d" || die "$(msg '配置中有无效的域名' 'Invalid domain in configuration')"
  done
  for d in "${domains[@]}"; do
    if item=$(check_one "$d" "$track"); then
      [ -z "$item" ] || log "$item"
    else
      all="${all}${item:-$d}"$'\n'
    fi
  done
  if [ -n "$all" ]; then
    status=1
    notify "$(msg '伪装目标异常：' 'REALITY target issue(s):')"$'\n'"${all%$'\n'}" || status=2
  else
    log "$(msg "本机检查全部正常：$list" "All targets healthy (local): $list")"
  fi
  if [ "$CN_CHECK" = 1 ]; then
    check_cn_changes "$track" "${domains[@]}" || status=2
  fi
  return "$status"
}

save_config() (
  local tmp_conf
  tmp_conf=$(mktemp "${CONF}.tmp.XXXXXX") || exit 1
  trap 'rm -f -- "$tmp_conf"' EXIT
  trap 'exit 1' HUP INT TERM
  chmod 600 "$tmp_conf" || exit 1
  if [ ! -f "$CONF" ]; then
    cat > "$tmp_conf" <<EOF
# REALITY 伪装目标监控配置 / REALITY Target Monitor Config
TARGETS="$TARGETS"
NODE_NAME="$NODE_NAME"
# Telegram 提醒（可选）：找 @BotFather 创建机器人获取 token；找 @userinfobot 查询 chat_id
TG_TOKEN=""
TG_CHAT=""
WARN_DAYS=14
UI_LANG="$UI_LANG"
CN_CHECK=$CN_CHECK
EOF
  else
    awk -v t="$TARGETS" -v l="$UI_LANG" -v c="$CN_CHECK" '
      /^[[:space:]]*TARGETS[[:space:]]*=/ { print "TARGETS=\"" t "\""; st=1; next }
      /^[[:space:]]*UI_LANG[[:space:]]*=/ { print "UI_LANG=\"" l "\""; sl=1; next }
      /^[[:space:]]*CN_CHECK[[:space:]]*=/ { print "CN_CHECK=" c; sc=1; next }
      { print }
      END {
        if (!st) print "TARGETS=\"" t "\""
        if (!sl) print "UI_LANG=\"" l "\""
        if (!sc) print "CN_CHECK=" c
      }' "$CONF" > "$tmp_conf"
  fi || exit 1
  mv -f "$tmp_conf" "$CONF"
)

update_cron() {
  local current line
  local job='0 9 * * * /usr/local/bin/reality-target-monitor >/dev/null 2>&1'
  if ! current=$(crontab -l 2>&1); then
    case "$current" in
      *"no crontab for "*) current="" ;;
      *) return 1 ;;
    esac
  fi
  {
    if [ -n "$current" ]; then
      while IFS= read -r line; do
        [ "$line" = "$job" ] || printf '%s\n' "$line"
      done <<<"$current"
    fi
    if [ "$ACTION" = install ]; then
      printf '%s\n' "$job"
    fi
  } | crontab -
}

case "$ACTION" in
  check)
    [ ${#ARGS[@]} -gt 0 ] || die "$(msg '用法：--check 域名1 [域名2 ...]' 'Usage: --check domain1 [domain2 ...]')"
    run_check "${ARGS[*]}" 0
    ;;
  install)
    [ ${#ARGS[@]} -gt 0 ] || die "$(msg '用法：--install 域名1 [域名2 ...]' 'Usage: --install domain1 [domain2 ...]')"
    [ "$(id -u)" = 0 ] || die "$(msg '安装定时任务需要 root 权限（临时测试请用 --check）' 'Root privileges required for --install (use --check for non-root testing)')"
    TARGETS="${ARGS[*]}"
    if [ "$CN_CHECK" = 1 ]; then
      [ -f "$CN_HELPER" ] || die "$(msg '缺少同目录的 reality_cn.pl' 'Missing reality_cn.pl next to monitor')"
      if [ "$CN_HELPER" != /usr/local/bin/reality_cn.pl ]; then
        install -m 644 "$CN_HELPER" /usr/local/bin/reality_cn.pl || die 'Cannot install reality_cn.pl'
      fi
    fi
    save_config || die "$(msg '无法安全写入配置文件' 'Could not save configuration securely')"
    install -m 755 "$SELF" /usr/local/bin/reality-target-monitor || die "$(msg '安装脚本失败' 'Script installation failed')"
    update_cron || die "$(msg '安装定时任务失败' 'Cron installation failed')"
    msg "已安装：每天 09:00 自动检查 $TARGETS" "Installed: checking $TARGETS daily at 09:00"
    msg "配置文件：${CONF}（填入 TG_TOKEN 和 TG_CHAT 即可启用 Telegram 告警）" "Config: $CONF (set TG_TOKEN and TG_CHAT to enable Telegram alerts)"
    msg "日志文件：$LOG" "Log file: $LOG"
    msg "立即执行首次检查：" "Running initial check now:"
    run_check "$TARGETS" 1
    ;;
  uninstall)
    [ "$(id -u)" = 0 ] || die "$(msg '删除定时任务需要 root 权限' 'Root privileges required for --uninstall')"
    update_cron || die "$(msg '删除定时任务失败' 'Cron removal failed')"
    msg "已删除定时任务（配置文件 $CONF 与日志已保留，可按需手动删除）" \
        "Removed cron job (config $CONF and logs kept; delete manually if unneeded)"
    ;;
  test)
    if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ]; then
      msg '请先配置 TG_TOKEN 和 TG_CHAT' 'Configure TG_TOKEN and TG_CHAT first' >&2
      exit 2
    fi
    status=0
    run_check "$TARGETS" 1 || status=$?
    notify "$(msg "测试消息。当前监控：$TARGETS" "Test alert. Monitoring: $TARGETS")" || exit 2
    exit "$status"
    ;;
  run)
    if [ ${#ARGS[@]} -gt 0 ]; then
      run_check "${ARGS[*]}" 0
    else
      run_check "$TARGETS" 1
    fi
    ;;
esac
