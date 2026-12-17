#!/usr/bin/env bash
# REALITY 伪装目标每日健康巡检与 Telegram 告警。请在【节点服务器】上运行。
# Daily health monitor & Telegram alerter for REALITY camouflage targets. Run on your proxy node.
#
# 检查项 / Checks:
#   1. 域名能否解析、节点能否连上 443（连不上 = 客户端无法连接该节点）
#   2. 是否仍支持 TLS 1.3 + X25519 + H2，证书链与主机名是否有效
#   3. 证书剩余有效期（默认少于 14 天告警）
#   4. 首页是否开始跳转到其他主域名（防域名易主/停放/维护页跳转）
#   5. 域名解析 IP 是否发生变化（变化可能失去「同网段」伪装优势）
#
# 用法 / Usage:
#   bash reality_target_monitor.sh --install 域名1 [域名2 ...]   安装配置 + 每天 09:00 自动巡检
#   bash reality_target_monitor.sh                               按配置巡检一次（供定时任务调用）
#   bash reality_target_monitor.sh --check 域名1 [域名2 ...]     临时单次检查指定域名（不改配置、不发 TG）
#   bash reality_target_monitor.sh --test                        巡检一次并发送测试消息，确认 Telegram 可达
#   bash reality_target_monitor.sh --uninstall                   移除定时任务
#   bash reality_target_monitor.sh --en [...]                    英文输出 / English mode
set -u
export LC_NUMERIC=C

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
ACTION="run"
ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --en) CLI_LANG="en" ;;
    --zh) CLI_LANG="zh" ;;
    --install) ACTION="install" ;;
    --uninstall) ACTION="uninstall" ;;
    --test) ACTION="test" ;;
    --check) ACTION="check" ;;
    -h|--help) ACTION="help" ;;
    -*)
      printf 'Unknown option / 未知参数: %s\n' "$1" >&2; exit 1 ;;
    *)
      clean_d=${1#https://}; clean_d=${clean_d#http://}; clean_d=${clean_d%%/*}; clean_d=${clean_d%%:*}
      [ -n "$clean_d" ] && ARGS+=("$clean_d") ;;
  esac
  shift
done

# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
[ -n "$CLI_LANG" ] && UI_LANG="$CLI_LANG"

msg() { if [ "$UI_LANG" = "en" ]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }
die() { printf '%s\n' "$*" >&2; exit 1; }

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

Config file (/etc/reality-monitor.conf):
  TARGETS="www.cisco.com"    Space-separated camouflage domains monitored on this node
  NODE_NAME="US-LAX-01"      Node label shown in alerts
  TG_TOKEN=""  TG_CHAT=""    Optional Telegram Bot token & chat_id (logs only if empty)
  WARN_DAYS=14               Alert when certificate expires in fewer than WARN_DAYS days
  UI_LANG="en"               Alert language ("zh" or "en")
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

配置文件 /etc/reality-monitor.conf（--install 会自动生成，可手动编辑）：
  TARGETS="www.cisco.com"          本节点在用的伪装目标（多个用空格分隔）
  NODE_NAME="US-LAX-REALITY-01"    告警消息中显示的节点名称
  TG_TOKEN=""  TG_CHAT=""          Telegram 机器人 token 与接收方 chat_id（留空则仅写日志）
  WARN_DAYS=14                     证书剩余天数少于该值时提前告警
  UI_LANG="zh"                     告警语言（zh 或 en）
EOF
  fi
}

[ "$ACTION" = "help" ] && { show_help; exit 0; }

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
  command -v "$O" >/dev/null 2>&1 || die "$(msg "缺少 $O，请先安装 openssl" "Missing $O; please install OpenSSL 1.1.1+")"
  ver=$("$O" version 2>/dev/null || true)
  case "$ver" in
    LibreSSL*) die "$(msg "检测到 $ver，请安装 OpenSSL 1.1.1+（macOS 可用 brew install openssl）" "Detected $ver; please install OpenSSL 1.1.1+ (e.g. brew install openssl)")" ;;
    "OpenSSL 0."*|"OpenSSL 1.0."*) die "$(msg "OpenSSL 版本过旧（$ver），需 1.1.1+" "OpenSSL too old ($ver); 1.1.1+ required")" ;;
  esac
  if [ -z "$CA_FILE" ]; then
    for cand in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
      if [ -s "$cand" ]; then CA_FILE="$cand"; break; fi
    done
  fi
}

for c in perl curl; do
  command -v "$c" >/dev/null 2>&1 || die "$(msg "缺少 $c，请先安装" "Missing required command: $c")"
done
setup_openssl

tmo() { if command -v timeout >/dev/null 2>&1; then timeout "$TO" "$@"; else perl -e "alarm $TO; exec @ARGV" "$@"; fi; }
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
notify() {
  local text="[$NODE_NAME] $1"
  log "$(msg '告警：' 'ALERT: ')$1"
  if [ "$ACTION" != "check" ] && [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ]; then
    curl -fsS -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
      --data-urlencode "chat_id=${TG_CHAT}" --data-urlencode "text=${text}" >/dev/null 2>&1 \
      || log "$(msg 'Telegram 发送失败' 'Failed to send Telegram alert')"
  fi
}

check_one() {
  local d=$1 track_state=${2:-1} ip res end_s days meta code rurl rurl_g host d_lc last
  local problems=()
  ip=$(resolve4 "$d")
  if [ -z "$ip" ]; then
    msg "$d：域名解析失败，客户端可能无法连接该节点，请立即更换伪装目标" \
        "$d: DNS resolution failed; clients may fail to connect — replace target immediately"
    return
  fi

  # 先不强制 -tls1_3，以便区分「完全连不上 443」与「协议降级」；再用 -groups X25519 单独验证密钥交换
  res=$(echo | tmo "$O" s_client ${CA_FILE:+-CAfile "$CA_FILE"} -connect "$ip:443" -servername "$d" -alpn h2 -verify_hostname "$d" 2>&1 | tr -d '\000') || true
  if ! echo "$res" | grep -qE "BEGIN CERTIFICATE|Server certificate"; then
    msg "$d（$ip）：节点无法连接该网站 443 端口，请立即更换伪装目标" \
        "$d ($ip): Cannot connect to port 443 from node — replace target immediately"
    return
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

  meta=$(curl -A "$UA" -sI -o /dev/null -m "$TO" --http2 --tlsv1.3 --resolve "$d:443:$ip" \
    -w '%{http_code}|%{redirect_url}' "https://$d/" 2>/dev/null || true)
  IFS='|' read -r code rurl <<<"$meta"
  case "${code:-}" in
    403|405|501|000|"")
      rurl_g=$(curl -A "$UA" -s -o /dev/null -r 0-0 --max-filesize 65536 -m "$TO" --http2 --tlsv1.3 --resolve "$d:443:$ip" \
        -w '%{redirect_url}' "https://$d/" 2>/dev/null || true)
      [ -n "${rurl_g:-}" ] && rurl=$rurl_g ;;
  esac
  if [ -n "${rurl:-}" ]; then
    host=$(printf '%s' "$rurl" | tr '[:upper:]' '[:lower:]' | sed -nE 's#^https?://([^/:?]+).*#\1#p')
    d_lc=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')
    if [ -n "$host" ] && ! is_same_site "$d_lc" "$host"; then
      problems+=("$(msg "首页跳转到其他域名 ${host}" "Homepage redirects to external domain ${host}")")
    fi
  fi

  if [ "$track_state" = 1 ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    last=$(cat "$STATE_DIR/$d.ip" 2>/dev/null || true)
    if [ -n "$last" ] && [ "$last" != "$ip" ]; then
      problems+=("$(msg "解析 IP 变化：$last -> $ip（若原为同网段，请确认是否仍同网段）" "Resolved IP changed: $last -> $ip (verify same-subnet status)")")
    fi
    printf '%s\n' "$ip" > "$STATE_DIR/$d.ip" 2>/dev/null || true
  fi

  if [ ${#problems[@]} -gt 0 ]; then
    local joined sep
    sep=$(msg '；' '; ')
    joined=$(printf "%s${sep}" "${problems[@]}")
    joined=${joined%"$sep"}
    msg "$d（$ip）：$joined" "$d ($ip): $joined"
  elif [ "$track_state" = 0 ]; then
    log "$(msg "正常：$d（$ip），证书剩余 ${days:-?} 天" "OK: $d ($ip), cert ${days:-?} days remaining")"
  fi
}

run_check() {
  local list=${1:-$TARGETS} track=${2:-1}
  [ -n "$list" ] || die "$(msg '未配置伪装目标：请先运行 --install 域名（或用 --check 域名 临时检查）' 'No targets configured: run --install <domain> first (or --check <domain>)')"
  local d item all=""
  for d in $list; do
    item=$(check_one "$d" "$track")
    if [ -n "$item" ]; then all="${all}${item}"$'\n'; fi
  done
  if [ -n "$all" ]; then
    notify "$(msg '伪装目标异常：' 'REALITY target issue(s):')"$'\n'"${all%$'\n'}"
    return 1
  else
    log "$(msg "全部正常：$list" "All targets healthy: $list")"
    return 0
  fi
}

case "$ACTION" in
  check)
    [ ${#ARGS[@]} -gt 0 ] || die "$(msg '用法：--check 域名1 [域名2 ...]' 'Usage: --check domain1 [domain2 ...]')"
    run_check "${ARGS[*]}" 0
    ;;
  install)
    [ ${#ARGS[@]} -gt 0 ] || die "$(msg '用法：--install 域名1 [域名2 ...]' 'Usage: --install domain1 [domain2 ...]')"
    [ "$(id -u)" = 0 ] || die "$(msg '安装定时任务需要 root 权限（临时测试请用 --check）' 'Root privileges required for --install (use --check for non-root testing)')"
    NEW_TARGETS="${ARGS[*]}"
    if [ ! -f "$CONF" ]; then
      cat > "$CONF" <<EOF
# REALITY 伪装目标监控配置 / REALITY Target Monitor Config
TARGETS="$NEW_TARGETS"
NODE_NAME="$(hostname)"
# Telegram 提醒（可选）：找 @BotFather 创建机器人获取 token；找 @userinfobot 查询 chat_id
TG_TOKEN=""
TG_CHAT=""
WARN_DAYS=14
UI_LANG="$UI_LANG"
EOF
      chmod 600 "$CONF"
    else
      tmp_conf="${CONF}.tmp.$$"
      awk -v t="$NEW_TARGETS" -v l="$UI_LANG" '
        BEGIN { st=0; sl=0 }
        /^TARGETS=/ { print "TARGETS=\"" t "\""; st=1; next }
        /^UI_LANG=/ { print "UI_LANG=\"" l "\""; sl=1; next }
        { print }
        END {
          if (!st) print "TARGETS=\"" t "\""
          if (!sl) print "UI_LANG=\"" l "\""
        }' "$CONF" > "$tmp_conf" && mv "$tmp_conf" "$CONF" && chmod 600 "$CONF"
    fi
    TARGETS="$NEW_TARGETS"
    install -m 755 "$SELF" /usr/local/bin/reality-target-monitor
    ( crontab -l 2>/dev/null | grep -v '/usr/local/bin/reality-target-monitor' || true
      echo "0 9 * * * /usr/local/bin/reality-target-monitor >/dev/null 2>&1" ) | crontab -
    msg "已安装：每天 09:00 自动检查 $TARGETS" "Installed: checking $TARGETS daily at 09:00"
    msg "配置文件：$CONF（填入 TG_TOKEN 和 TG_CHAT 即可启用 Telegram 告警）" "Config: $CONF (set TG_TOKEN and TG_CHAT to enable Telegram alerts)"
    msg "日志文件：$LOG" "Log file: $LOG"
    msg "立即执行首次检查：" "Running initial check now:"
    run_check "$TARGETS" 1 || true
    ;;
  uninstall)
    [ "$(id -u)" = 0 ] || die "$(msg '删除定时任务需要 root 权限' 'Root privileges required for --uninstall')"
    ( crontab -l 2>/dev/null | grep -v '/usr/local/bin/reality-target-monitor' || true ) | crontab -
    msg "已删除定时任务（配置文件 $CONF 与日志已保留，可按需手动删除）" \
        "Removed cron job (config $CONF and logs kept; delete manually if unneeded)"
    ;;
  test)
    run_check "$TARGETS" 1 || true
    notify "$(msg "测试消息：收到此条通知说明 Telegram 配置正常。当前监控：$TARGETS" \
                  "Test alert: Telegram integration works. Monitoring: $TARGETS")"
    ;;
  run)
    if [ ${#ARGS[@]} -gt 0 ]; then
      run_check "${ARGS[*]}" 0
    else
      run_check "$TARGETS" 1
    fi
    ;;
esac
