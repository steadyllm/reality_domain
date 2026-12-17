#!/usr/bin/env bash
# 检查 Xray / sing-box REALITY 目标。仅在已获授权且服务商允许的网段上扫描。
# Check REALITY targets. Only scan authorized networks where your provider permits it.
#
# 用法 / Usage:
#   bash reality_target_check.sh                   默认只检查内置清单（同 --builtin-only 或 --no-scan）
#   bash reality_target_check.sh --scan            显式扫描 /24，再检查内置清单
#   bash reality_target_check.sh --wide            显式扫描 /22，可能触发 Abuse 告警或停机
#   bash reality_target_check.sh --jobs 2          限制并发，默认网段 16、域名 4
#   bash reality_target_check.sh --ip 1.2.3.4      手动指定节点公网 IP（NAT / 多出口时使用）
#   bash reality_target_check.sh --json [...]      输出 JSON（便于自动化脚本集成）
#   bash reality_target_check.sh --cn [域名...]    附加 GreatFire 与 GFWList 公开记录
#   bash reality_target_check.sh --cn-only [域名...]  仅查询记录，不连接目标
#   bash reality_target_check.sh --en [...]        英文输出 / English output
#   bash reality_target_check.sh 域名1 域名2 ...   只检查指定域名 / Check specific domains only
#
# 合格标准：TLS 1.3 + X25519 + H2 + 证书有效且剩余 >30 天 + 首页不跳转到其他主域名。
# 需要：bash、openssl（1.1.1+，非 LibreSSL）、perl、curl。
set -u
export LC_NUMERIC=C

OPENSSL_EXPLICIT=${OPENSSL:+1}
O=${OPENSSL:-openssl}
JOBS=${JOBS:-16}
CHECK_JOBS=${CHECK_JOBS:-4}   # 检查阶段并发小一些，延迟才测得准
TO=${TIMEOUT:-5}
UI_LANG=${UI_LANG:-zh}
SCAN_REQUESTED=0
WIDE=0
NO_SCAN=0
JSON_OUT=0
CN_MODE=off
NODE_IP=""
CA_FILE=${SSL_CERT_FILE:-}
DOMAINS=()
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'

# 内置候选清单（覆盖北美、欧洲、英国、香港、新加坡、日本常见大区，自动模式下按节点握手耗时从低到高排序）
BUILTIN=(
  www.cisco.com www.amd.com www.oracle.com www.ucla.edu
  www.sap.com www.mercedes-benz.com www.bmw.de www.siemens.com
  www.cam.ac.uk www.rolls-royce.com
  www.hku.hk www.hkust.edu.hk
  www.nus.edu.sg www.singaporeair.com
  www.yahoo.co.jp www.sony.com
)

# 扫描结果里要排除的：被用烂的大厂/CDN 域名、政府和银行、明显的面板或测试域名
EXCLUDE='(microsoft|apple|icloud|google|gstatic|youtube|cloudflare|amazon|aws|cloudfront|akamai|fastly|azure|windows|github|facebook|\.gov|\.mil|bank|panel|cpanel|plesk|webmail|test|staging|traefik|\.default$|^[0-9a-f]{16,}\.|localhost|\.local$|\.internal$|\.arpa$|\.cn$)'
# 小众/垃圾域名：廉价后缀、赌博色情关键词、含连续 4 位以上数字的随机域名（常被墙且易失效）
JUNK='(\.(xyz|vip|top|club|icu|buzz|site|online|fun|win|bet|cyou|shop|loan|work|click|link|live|pw|tk|ml|ga|cf|gq)$|casino|poker|slot|lottery|porn|sex|xxx|bet[0-9]|[0-9]win|win[0-9]|[0-9]{4,})'

msg() { if [ "$UI_LANG" = "en" ]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }
out() { if [ "$JSON_OUT" = 1 ]; then printf '%s\n' "$*" >&2; else printf '%s\n' "$*"; fi; }
die() { printf '%s\n' "$*" >&2; exit 1; }

show_help() {
  if [ "$UI_LANG" = "en" ]; then
    cat <<'EOF'
Usage:
  bash reality_target_check.sh                   Check built-ins only by default, locally or when piped
  bash reality_target_check.sh --builtin-only    Skip scanning even with --scan or --wide (alias: --no-scan)
  bash reality_target_check.sh --scan            Scan /24 on port 443, then check built-ins
  bash reality_target_check.sh --wide            Scan /22 (~1016 IPs). Risk of abuse reports or suspension!
  bash reality_target_check.sh --jobs 2          Cap concurrency at 1-64 (defaults: 16 for scanning, 4 for domain checks)
  bash reality_target_check.sh --ip 1.2.3.4      Specify node public IPv4 manually (for NAT / multi-homed servers)
  bash reality_target_check.sh --json [...]      Output structured JSON to stdout (progress logs go to stderr)
  bash reality_target_check.sh --cn [domains]   Add China evidence (sends explicit or built-in hostnames to GreatFire)
  bash reality_target_check.sh --cn-only [...]  Only query GreatFire and GFWList, no direct target checks
  bash reality_target_check.sh --en | --zh       Force English or Chinese UI
  bash reality_target_check.sh d1.com d2.com     Validate and benchmark specific domains only

Criteria: TLS 1.3 + X25519 + HTTP/2 (h2) + valid cert (>30 days remaining) + no cross-domain redirect.
Only scan authorized ranges if your provider permits it. Lower concurrency does not remove this risk.
Env vars: TIMEOUT=5  JOBS=16  CHECK_JOBS=4  OPENSSL=/path/to/openssl
EOF
  else
    cat <<'EOF'
用法：
  bash reality_target_check.sh                   本地和管道运行默认都只检查内置清单
  bash reality_target_check.sh --builtin-only    跳过扫描（同 --no-scan，优先于 --scan 和 --wide）
  bash reality_target_check.sh --scan            扫描 /24 的 443 端口，再检查内置清单
  bash reality_target_check.sh --wide            扩大到 /22（约 1016 个 IP），可能触发 Abuse 工单或停机！
  bash reality_target_check.sh --jobs 2          设置并发上限 1–64（默认网段扫描 16、域名检查 4）
  bash reality_target_check.sh --ip 1.2.3.4      手动指定节点公网 IP（NAT 或多出口机器自动识别不准时使用）
  bash reality_target_check.sh --json [...]      以 JSON 格式输出结果（进度信息输出到 stderr）
  bash reality_target_check.sh --cn [域名...]    附加大陆可达性证据（将指定或内置域名发送到 GreatFire）
  bash reality_target_check.sh --cn-only [...]  只查 GreatFire 和 GFWList，不直接连接目标
  bash reality_target_check.sh --en | --zh       切换英文 / 中文输出
  bash reality_target_check.sh 域名1 域名2 ...   只检查你指定的域名

合格标准：TLS 1.3 + X25519 + H2 + 证书有效且剩余 >30 天 + 首页不跳转到其他主域名。
仅扫描已获授权且服务商允许的网段。降低并发仍有风险。
环境变量：TIMEOUT=5  JOBS=16  CHECK_JOBS=4  OPENSSL=/path/to/openssl
EOF
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --scan) SCAN_REQUESTED=1 ;;
    --wide) SCAN_REQUESTED=1; WIDE=1 ;;
    --no-scan|--builtin-only) NO_SCAN=1 ;;
    --json) JSON_OUT=1 ;;
    --cn) [ "$CN_MODE" = only ] || CN_MODE=on ;;
    --cn-only) CN_MODE=only; NO_SCAN=1 ;;
    --en) UI_LANG="en" ;;
    --zh) UI_LANG="zh" ;;
    --ip)
      shift; [ -n "${1:-}" ] || die "$(msg '错误：--ip 需要提供 IPv4 地址' 'Error: --ip requires an IPv4 address')"
      NODE_IP="$1" ;;
    --jobs)
      shift; [ $# -gt 0 ] || die "$(msg '错误：--jobs 需要提供正整数' 'Error: --jobs requires a positive integer')"
      JOBS="$1" ;;
    -h|--help) show_help; exit 0 ;;
    -*)
      die "$(msg "未知参数：$1（用 --help 查看用法）" "Unknown option: $1 (use --help for usage)")" ;;
    *)
      clean_d=${1#https://}; clean_d=${clean_d#http://}; clean_d=${clean_d%%[/:?#]*}
      [[ "$clean_d" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "$(msg '错误：无效的域名' 'Error: invalid domain')"
      DOMAINS+=("$clean_d") ;;
  esac
  shift
done

# xargs -P 0 在部分系统上不限并发。命令行和环境变量走同一套校验。
for limit in "$JOBS" "$CHECK_JOBS"; do
  [[ "$limit" =~ ^[1-9][0-9]?$ ]] && [ "$limit" -le 64 ] ||
    die "$(msg '错误：--jobs、JOBS 和 CHECK_JOBS 必须为 1–64 的整数' 'Error: --jobs, JOBS and CHECK_JOBS must be integers from 1 to 64')"
done
if [ "$CHECK_JOBS" -gt "$JOBS" ]; then CHECK_JOBS=$JOBS; fi
[[ "$TO" =~ ^[1-9][0-9]*$ ]] || die "$(msg '错误：TIMEOUT 必须为正整数' 'Error: TIMEOUT must be a positive integer')"

valid_ipv4() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  local pattern="^${octet}(\.${octet}){3}$"
  [[ "$1" =~ $pattern ]]
}
[ -z "$NODE_IP" ] || valid_ipv4 "$NODE_IP" || die "$(msg '错误：--ip 需要有效的 IPv4 地址' 'Error: --ip requires a valid IPv4 address')"

# Independent evidence for requested names, even if they fail local checks.
# Never upload targets discovered by a subnet scan.
CN_FIELD=""
CN_TABLE=""
if [ "$CN_MODE" != off ]; then
  [ -n "${BASH_SOURCE[0]:-}" ] || die 'Run --cn from a file alongside reality_cn.pl'
  helper="$(dirname "${BASH_SOURCE[0]}")/reality_cn.pl"
  [ -f "$helper" ] || die "$(msg '请将 reality_cn.pl 与检查脚本放在同一目录' 'Place reality_cn.pl next to the checker')"
  if [ ${#DOMAINS[@]} -gt 0 ]; then
    names=("${DOMAINS[@]}")
  else
    names=("${BUILTIN[@]}")
  fi
  format=table
  [ "$JSON_OUT" = 0 ] || format=json
  msg '查询 GreatFire 和 GFWList 公开记录，SNI 封锁仅可推测。' \
      'Checking GreatFire and GFWList. SNI interference is an inference only.' >&2
  evidence=$(perl "$helper" "$format" "$UI_LANG" "${names[@]}") || die "$(msg '无法运行大陆可达性检查' 'Cannot run China evidence check')"
  if [ "$CN_MODE" = only ]; then
    if [ "$JSON_OUT" = 1 ]; then
      printf '{"mode":"cn","china":%s}\n' "$evidence"
    else
      printf '%s\n' "$evidence"
    fi
    exit 0
  fi
  if [ "$JSON_OUT" = 1 ]; then
    CN_FIELD=$(printf ',\n  "china": %s' "$evidence")
  else
    CN_TABLE=$evidence
  fi
fi

# 仅 --scan 或 --wide 可启用扫描。指定域名或显式跳过扫描始终优先，与参数顺序无关。
if [ "$SCAN_REQUESTED" = 0 ] || [ "$NO_SCAN" = 1 ] || [ ${#DOMAINS[@]} -gt 0 ]; then
  NO_SCAN=1
  WIDE=0
else
  scope='--scan /24'; count=253
  if [ "$WIDE" = 1 ]; then scope='--wide /22'; count=1016; fi
  msg "【机房风控警告】${scope} 将探测约 $count 个 IP 的 TCP 443 端口，可能触发 Abuse 工单、IP 封锁或停机。" \
      "WARNING: $scope probes about $count IPs on TCP 443. This may trigger abuse reports, IP blocks or suspension." >&2
  if [ "$WIDE" = 1 ]; then
    msg '使用 Hetzner、Netcup、DigitalOcean、Vultr、AWS 等服务前，请核对相应的出站扫描政策。' \
        'Check outbound scanning policies on Hetzner, Netcup, DigitalOcean, Vultr, AWS and other providers.' >&2
  fi
  msg '仅在已获授权且服务商允许时扫描。降低并发仍有风险。可用 --builtin-only 跳过扫描。' \
      'Scan only with authorization and provider permission. Lower concurrency still carries risk. Use --builtin-only to skip scanning.' >&2
fi

setup_openssl() {
  local ver cand
  if [ -z "${OPENSSL_EXPLICIT:-}" ] && command -v "$O" >/dev/null 2>&1; then
    ver=$("$O" version 2>/dev/null || true)
    case "$ver" in
      LibreSSL*)
        for cand in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl \
                    /opt/homebrew/opt/openssl/bin/openssl /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl /opt/local/bin/openssl; do
          if [ -x "$cand" ] && "$cand" version 2>/dev/null | grep -q '^OpenSSL '; then
            O="$cand"
            msg "检测到 ${ver}，改用 ${O}。" "Detected $ver. Using $O instead." >&2
            break
          fi
        done ;;
    esac
  fi
  command -v "$O" >/dev/null 2>&1 || die "$(msg "缺少 ${O}，请先安装 openssl" "Missing $O; please install OpenSSL 1.1.1+")"
  ver=$("$O" version 2>/dev/null || true)
  case "$ver" in
    LibreSSL*)
      die "$(msg "检测到 ${ver}，无法可靠检查 -groups X25519。macOS 可执行 brew install openssl@3，或用 OPENSSL=/path/to/openssl 指定 OpenSSL 1.1.1+。" \
                 "Detected $ver. The -groups X25519 check requires OpenSSL 1.1.1+. On macOS run 'brew install openssl@3' or set OPENSSL=/path/to/openssl.")" ;;
    "OpenSSL 1.1.1"*|"OpenSSL "[3-9].*) ;;
    *) die "$(msg "无法使用 ${O}（${ver}），需要 OpenSSL 1.1.1+。" "Cannot use $O ($ver). OpenSSL 1.1.1+ is required.")" ;;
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

# 部分 macOS curl 支持协商 TLS 1.3，但无法显式设置最低版本为 1.3。
# 仅调整 curl 的协商下限，目标仍须先通过 OpenSSL 的 TLS 1.3 强制检查。
CURL_TLS=--tlsv1.3
if [[ "$OSTYPE" == darwin* ]] && curl -q -V | head -1 | grep -Eq ' LibreSSL/| SecureTransport'; then
  CURL_TLS=--tlsv1.2
  msg 'macOS curl 将协商 TLS 1.2 或更高版本。OpenSSL 仍严格检查 TLS 1.3。' \
      'macOS curl will negotiate TLS 1.2 or later. OpenSSL still requires TLS 1.3.' >&2
fi

tmo() { if command -v timeout >/dev/null 2>&1; then timeout "$TO" "$@"; else perl -e "alarm $TO; exec @ARGV" "$@"; fi; }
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

# 扫描一个 IP：不带 SNI 握手，要求 TLS1.3 + X25519 + h2，从证书 SAN 里取出域名并过滤黑名单
probe_ip() {
  local ip=$1 res
  res=$(echo | tmo "$O" s_client ${CA_FILE:+-CAfile "$CA_FILE"} -connect "$ip:443" -tls1_3 -groups X25519 -alpn h2 2>/dev/null | tr -d '\000') || return 0
  echo "$res" | grep -q "TLSv1.3" || return 0
  echo "$res" | grep -q "ALPN protocol: h2" || return 0
  echo "$res" | "$O" x509 -noout -ext subjectAltName 2>/dev/null \
    | grep -oE 'DNS:[^, ]+' | sed 's/^DNS://' | grep -vE '^\*|^[0-9.]+$' \
    | grep -viE "$EXCLUDE" | grep -viE "$JUNK" \
    | while read -r d; do echo "$d $ip"; done
}

# 检查一个域名：正向解析 + 严格握手校验 + >30天证书余量 + 首页不跨域跳转 + 3次采样测 TCP 往返与 TLS 握手耗时
check_domain() {
  local d=$1 ip res meta code c1 a1 rurl d_lc tm rtt hs c a pair
  local redirect_pattern='^https?://([a-z0-9.-]+)(:[0-9]+)?([/?#].*)?$'
  [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]] || return 0
  ip=$(resolve4 "$d"); [ -n "$ip" ] || return 0
  res=$(echo | tmo "$O" s_client ${CA_FILE:+-CAfile "$CA_FILE"} -connect "$ip:443" -servername "$d" -tls1_3 -groups X25519 -alpn h2 -verify_hostname "$d" 2>&1 | tr -d '\000') || true
  echo "$res" | grep -q "TLSv1.3" || return 0
  echo "$res" | grep -qi "X25519" || return 0
  echo "$res" | grep -q "ALPN protocol: h2" || return 0
  echo "$res" | grep -q "Verify return code: 0 (ok)" || return 0
  # 证书剩余有效期不足 30 天的淘汰（快过期的站点容易断签）
  echo "$res" | "$O" x509 -noout -checkend 2592000 >/dev/null 2>&1 || return 0

  # 以首次 GET 判断跳转。-q 禁用 .curlrc 中可能隐含的 -L，三个请求均直连同一个 IP。
  local -a opts=(-q -s -o /dev/null -m "$TO" --http2 "$CURL_TLS" -A "$UA" --noproxy '*' --resolve "$d:443:$ip")
  # 正文超限后仍可使用响应头。部分 macOS curl 会返回 56 而非 63。
  local rc=0
  meta=$(curl "${opts[@]}" -S --max-filesize 65536 \
    -w '%{http_code}|%{time_connect}|%{time_appconnect}|%{redirect_url}' "https://$d/" 2>&1) || rc=$?
  case "$rc" in
    0|63) ;;
    56) [[ "$meta" == *"Maximum file size exceeded"* ]] || return 0 ;;
    *) return 0 ;;
  esac
  meta=${meta##*$'\n'}
  IFS='|' read -r code c1 a1 rurl <<<"$meta"
  case "$code" in
    2[0-9][0-9]) ;;
    3[0-9][0-9])
      rurl=$(printf '%s' "$rurl" | tr '[:upper:]' '[:lower:]')
      d_lc=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')
      [[ "$rurl" =~ $redirect_pattern ]] || return 0
      is_same_site "$d_lc" "${BASH_REMATCH[1]}" || return 0
      ;;
    *) return 0 ;;
  esac

  # 测 3 次取最小值（第 1 次复用上面连接结果，再补测 2 次轻量 HEAD），消除偶发抖动
  rtt=""; hs=""
  for pair in "${c1:-} ${a1:-}" \
    "$(curl "${opts[@]}" -I -w '%{time_connect} %{time_appconnect}' "https://$d/" 2>/dev/null || true)" \
    "$(curl "${opts[@]}" -I -w '%{time_connect} %{time_appconnect}' "https://$d/" 2>/dev/null || true)"; do
    read -r c a <<<"$pair"
    [ -n "${c:-}" ] && [ -n "${a:-}" ] || continue
    tm=$(awk -v c="$c" -v a="$a" 'BEGIN{ if (a+0 > 0 && a+0 >= c+0) printf "%d %d", c*1000+0.5, (a-c)*1000+0.5 }')
    [ -n "$tm" ] || continue
    read -r c a <<<"$tm"
    if [ -z "$rtt" ] || [ "$c" -lt "$rtt" ]; then rtt=$c; fi
    if [ -z "$hs" ] || [ "$a" -lt "$hs" ]; then hs=$a; fi
  done
  [ -n "$hs" ] || return 0
  echo "$hs $rtt $d $ip"
}
export -f probe_ip check_domain tmo resolve4 is_same_site
export O TO EXCLUDE JUNK CA_FILE UA CURL_TLS

rank_rows() {  # 输出排序后行：same(0/1) hs rtt domain ip
  awk -v node="$NODE_IP" -v wide="$WIDE" '
    NF>=4 {
      same = 1
      if (node != "") {
        split($4,a,"."); split(node,b,".")
        if (a[1]==b[1] && a[2]==b[2] && (a[3]==b[3] || (wide==1 && int(a[3]/4)==int(b[3]/4)))) same = 0
      }
      print same, $1, $2, $3, $4
    }' | sort -k1,1n -k2,2n -k3,3n
}

rows_to_json() {
  awk '
    BEGIN { printf "[" }
    NF>=5 {
      if (n++ > 0) printf ","
      rec = (n <= 3 ? "true" : "false")
      same = ($1 == 0 ? "true" : "false")
      printf "\n    {\"domain\":\"%s\",\"ip\":\"%s\",\"rtt_ms\":%d,\"tls_handshake_ms\":%d,\"same_subnet\":%s,\"recommended\":%s}", $4, $5, $3, $2, same, rec
    }
    END { if (n > 0) printf "\n  "; printf "]" }'
}

print_table() {  # 输入每行：握手毫秒 往返毫秒 域名 IP；同网段优先，再按握手耗时升序，前 3 个标「推荐」
  local tag=$1
  rank_rows | awk -v tag="$tag" -v lang="$UI_LANG" '
    BEGIN {
      if (lang == "en") print "  Rank  Domain                                  RTT     TLS-HS  IP               Note"
      else print "       域名" sprintf("%33s", "") "    往返  TLS握手  IP"
    }
    {
      if (lang == "en") {
        rec = (NR<=3 ? "TOP" : "")
        sub_tag = ($1==0 ? "same-subnet" : "")
        printf "  %-4s  %-36s %5dms %7dms  %-15s  %s\n", rec, $4, $3, $2, $5, sub_tag
      } else {
        rec = (NR<=3 ? "推荐" : "")
        sub_tag = ($1==0 ? "同网段" : "")
        printf "  %-4s %-36s %6dms %6dms  %-15s %s\n", rec, $4, $3, $2, $5, sub_tag
      }
      n++
    }
    END {
      if (n==0) {
        if (lang == "en") print "  (No qualified " tag " found)"
        else print "  （没有找到合格的" tag "）"
      }
    }'
}

# ---------- 指定域名模式 ----------
if [ ${#DOMAINS[@]} -gt 0 ]; then
  out "$(msg '检查指定域名，仅列出通过检查的结果。' 'Checking specified domains. Only qualified results are listed.')"
  RES=$(printf '%s\n' "${DOMAINS[@]}" | xargs -P "$CHECK_JOBS" -I{} bash -c 'check_domain "$@"' _ {})
  if [ "$JSON_OUT" = 1 ]; then
    ITEMS=$(printf '%s\n' "$RES" | rank_rows | rows_to_json)
    printf '{\n  "mode": "domains",\n  "node_ip": "%s",\n  "domains": %s%s\n}\n' "$NODE_IP" "$ITEMS" "$CN_FIELD"
  else
    printf '%s\n' "$RES" | print_table "$(msg '域名' 'domains')"
    [ -z "$CN_TABLE" ] || printf '\n%s\n' "$CN_TABLE"
  fi
  exit 0
fi

# ---------- 自动模式 ----------
if [ "$NO_SCAN" = 0 ] && [ -z "$NODE_IP" ]; then
  NODE_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}')
  case "$NODE_IP" in
    ""|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
      NODE_IP=$(curl -q -fsS4 -m 8 https://api.ipify.org 2>/dev/null || true) ;;
  esac
  valid_ipv4 "$NODE_IP" || die "$(msg '识别不到节点公网 IP，请用 --ip 指定（或加 --builtin-only 跳过扫描）' 'Cannot detect node public IPv4. Specify --ip <IP> or use --builtin-only.')"
fi

RANGE=""
NEIGHBORS=""
if [ "$NO_SCAN" = 0 ]; then
  IFS=. read -r o1 o2 o3 _ <<<"$NODE_IP"
  if [ "$WIDE" = 1 ]; then
    base3=$(( o3 / 4 * 4 ))
    RANGE="$o1.$o2.$base3.0/22"
    IPS=$(for c in $(seq "$base3" $((base3 + 3))); do for d in $(seq 1 254); do echo "$o1.$o2.$c.$d"; done; done)
  else
    RANGE="$o1.$o2.$o3.0/24"
    IPS=$(for d in $(seq 1 254); do echo "$o1.$o2.$o3.$d"; done)
  fi
  # 测试用：SCAN_LIST="ip1 ip2" 只扫指定的几个 IP
  [ -n "${SCAN_LIST:-}" ] && { IPS=$(printf '%s\n' $SCAN_LIST); RANGE="custom"; }

  out "$(msg "节点 IP：$NODE_IP" "Node IP: $NODE_IP")"
  out "$(msg "第 1 步：扫描 $RANGE 里开着 443、支持 TLS1.3 + H2 的网站（并发 ${JOBS}）……" \
             "Step 1: Scanning $RANGE on port 443 for TLS 1.3 + H2 sites (concurrency $JOBS)...")"
  FOUND=$(echo "$IPS" | grep -vx "$NODE_IP" | xargs -P "$JOBS" -I{} bash -c 'probe_ip "$@"' _ {} | sort -u)
  CANDS=$(echo "$FOUND" | awk 'NF{print $1}' | sort -u | head -80)
  CAND_COUNT=$(printf '%s\n' "$CANDS" | awk 'NF{n++} END{print n+0}')
  out "$(msg "  扫到 ${CAND_COUNT} 个候选域名，逐个验证证书、跳转与握手延迟……" \
             "  Found ${CAND_COUNT} candidate domain(s); verifying certs, redirects, and handshake latency...")"
  if [ "$CAND_COUNT" -gt 0 ]; then
    NEIGHBORS=$(printf '%s\n' "$CANDS" | xargs -P "$CHECK_JOBS" -I{} bash -c 'check_domain "$@"' _ {})
  fi
  if [ "$JSON_OUT" = 0 ]; then
    out ""
    out "$(msg '【网段扫描结果】标记为「同网段」的域名解析到了当前网段。' \
               '[Subnet Scan Results] Domains marked "same-subnet" resolve to this subnet.')"
    if [ -n "$NEIGHBORS" ]; then
      printf '%s\n' "$NEIGHBORS" | print_table "$(msg '同网段网站' 'subnet sites')"
    else
      out "$(msg '  （当前网段没有找到合格网站，请查看下方内置清单）' \
                 '  (No qualified sites found in this subnet. See the built-in list below.)')"
    fi
  fi
else
  out "$(msg '已跳过网段扫描和公网 IP 查询。' 'Skipping subnet scanning and public IP lookup.')"
fi

out ""
out "$(msg '检查内置候选清单……' 'Checking built-in candidate list...')"
BUILTIN_RES=$(printf '%s\n' "${BUILTIN[@]}" | xargs -P "$CHECK_JOBS" -I{} bash -c 'check_domain "$@"' _ {})

if [ "$JSON_OUT" = 1 ]; then
  N_JSON=$(printf '%s\n' "$NEIGHBORS" | rank_rows | rows_to_json)
  B_JSON=$(printf '%s\n' "$BUILTIN_RES" | rank_rows | rows_to_json)
  SCAN_SKIP=$([ "$NO_SCAN" = 1 ] && echo "true" || echo "false")
  printf '{\n  "mode": "auto",\n  "node_ip": "%s",\n  "scan_range": "%s",\n  "scan_skipped": %s,\n  "neighbors": %s,\n  "builtin": %s%s\n}\n' \
    "$NODE_IP" "$RANGE" "$SCAN_SKIP" "$N_JSON" "$B_JSON" "$CN_FIELD"
  exit 0
fi

out ""
out "$(msg '【内置候选清单】' '[Built-in Candidates]')"
printf '%s\n' "$BUILTIN_RES" | print_table "$(msg '内置域名' 'built-in domains')"
[ -z "$CN_TABLE" ] || printf '\n%s\n' "$CN_TABLE"

out ""
msg '耗时反映当前机器的网络状况。使用前请在节点上复测所选域名，并从客户端网络确认可达性。' \
    'Timings reflect this machine’s network. Recheck selected domains on your node and verify reachability from the client network.'
