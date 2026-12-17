# reality_target_check.sh 使用说明

脚本检查 Xray / sing-box REALITY 候选域名，列出通过检查的站点和连接耗时。可以在本地电脑上先检查指定域名。若需了解节点到目标的延迟，在节点上复测同一批域名即可。

**本地和管道运行都默认只检查内置清单**，等同于 `--builtin-only`。如果旧版自动化依赖无参数运行时的 `/24` 扫描，请先确认授权和服务商政策，再显式传入 `--scan`。

> [!WARNING]
> **机房端口扫描风险**
>
> 只有显式传入 `--scan` 或 `--wide` 才会探测网段内的 TCP 443 端口。`--scan` 对应 `/24`（通常 253 个 IP），`--wide` 对应 `/22`（约 1016 个 IP）。集中访问可能引发 Abuse 工单、IP 封锁或停机。
>
> 使用 Hetzner、Netcup、DigitalOcean、Vultr、AWS 等服务前，请核对相应产品的使用条款。例如 [Hetzner 专用服务器协议](https://www.hetzner.com/legal/dedicated-server/)禁止扫描他人的网络或 IP。只有在目标网段已授权且服务商允许时才可扫描。降低 `--jobs` 仍有风险。**不确定时用 `--builtin-only` 或直接传入域名。**

## 环境准备

检查脚本无需 root。需要 Bash、OpenSSL 1.1.1+、支持 HTTP/2 和 TLS 的 curl、Perl、支持 `-P` 的 xargs、常用 Unix 工具和系统 CA 证书。建议使用支持 TLS 1.3 的 curl。

```bash
# Debian / Ubuntu
sudo apt install bash openssl perl curl ca-certificates findutils

# Rocky Linux
sudo dnf install bash openssl perl curl ca-certificates findutils
```

macOS 自带的 `/usr/bin/openssl` 可能是 LibreSSL，参数和输出与 OpenSSL 有差异。启动时脚本会检查版本。检测到 LibreSSL 时会查找 Homebrew 或 MacPorts 安装的 OpenSSL，并在标准错误中说明选用的路径。手动设置的 `OPENSSL` 优先，指向不兼容版本时会报错退出。

```bash
openssl version
curl -V

# macOS 如需安装并指定 OpenSSL 3
brew install openssl@3
OPENSSL="$(brew --prefix openssl@3)/bin/openssl" bash reality_target_check.sh www.example.org
```

脚本始终用 OpenSSL 强制验证 TLS 1.3。部分 macOS 自带的 curl 无法显式指定 `--tlsv1.3`。检测到 curl 使用 LibreSSL 或 Secure Transport 时，脚本会提示并将首页请求与测速的[最低 TLS 版本](https://curl.se/docs/manpage.html#--tlsv12)设为 1.2，仍可协商 1.3。此时耗时反映 curl 实际协商的协议版本。

## 运行方式

### 一键运行

以下命令会直接执行 GitHub 上的[主脚本](./reality_target_check.sh)。建议先审阅脚本，如需固定版本，可将 URL 中的 `main` 替换为已审阅的完整提交 SHA。

```bash
# 默认只检查内置清单
curl -fsSL https://raw.githubusercontent.com/steadyllm/reality_domain/main/reality_target_check.sh | bash -s -- --builtin-only

# 用 bash -s -- 传入参数
curl -fsSL https://raw.githubusercontent.com/steadyllm/reality_domain/main/reality_target_check.sh | bash -s -- --builtin-only --jobs 2 --json
curl -fsSL https://raw.githubusercontent.com/steadyllm/reality_domain/main/reality_target_check.sh | bash -s -- www.example.org www.example.net
```

### 运行本地文件

| 运行方式 | 检查对象 | 网段扫描 |
| --- | --- | --- |
| 无参数、`--builtin-only` 或 `--no-scan` | 内置清单 | 跳过 |
| 传入一个或多个域名 | 仅指定域名 | 跳过 |
| `--scan` | 网段候选域名和内置清单 | `/24` |
| `--wide` | 网段候选域名和内置清单 | `/22` |

指定域名优先级最高，其次是 `--builtin-only` 和 `--no-scan`。这些用法即使与 `--scan` 或 `--wide` 同时出现也不会扫描或查询公网 IP。两个扫描选项同时出现时，`--wide` 优先。以上规则与参数顺序无关。

单独设置 `--ip`、`--jobs`、`--json` 或语言选项不会开启扫描。跳过扫描仍会解析域名并连接对应站点。

```bash
# 默认只检查内置域名
bash reality_target_check.sh

# 只检查指定域名。粘贴 URL 时只取主机名，统一检查 HTTPS 首页
bash reality_target_check.sh www.example.org https://www.example.net/path

# 限制并发并输出 JSON，仍然只检查内置域名
bash reality_target_check.sh --jobs 2 --json

# 指定参考 IP 以标记同网段，仍然只检查指定域名
bash reality_target_check.sh --ip 192.0.2.10 www.example.org

# 查看中英文帮助
bash reality_target_check.sh --help
bash reality_target_check.sh --en --help
```

开启网段扫描时，脚本先向标准错误输出警告。默认通过本机路由识别 IPv4，无法识别或识别到内网地址时可能访问 `https://api.ipify.org`。可用 `--ip` 明确指定参考 IPv4。公网出口地址本身不能证明你有权扫描相邻地址。

### 并发与环境变量

`--jobs N` 覆盖 `JOBS`。两个阶段依次运行，域名检查的实际并发取 `CHECK_JOBS` 和 `JOBS` 中的较小值。两项均接受 1–64 的整数。并发上限控制同时运行的任务数，不能保证每秒请求数。

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `JOBS` | `16` | 并发上限 |
| `CHECK_JOBS` | `4` | 域名验证和测速阶段的并发上限 |
| `TIMEOUT` | `5` | 单次 TLS 检查或首页请求的超时秒数，取正整数 |
| `OPENSSL` | `openssl` | 指定 OpenSSL 可执行文件路径 |
| `SSL_CERT_FILE` | 自动探测 | 指定 CA 证书包路径 |
| `UI_LANG` | `zh` | 输出语言，可用 `--zh` 或 `--en` 覆盖 |

## 检查内容与限制

1. **TLS 协商**。脚本解析域名并选取一个 IPv4，要求 TLS 1.3、X25519 和 HTTP/2（ALPN 为 `h2`）。
2. **证书**。证书链与主机名验证必须通过，且证书剩余有效期超过 30 天。
3. **首页首跳**。curl 使用浏览器 User-Agent 和 `--resolve` 对同一 IP 发起 GET。接受 2xx 和可识别的同站 3xx，排除跨站、缺少跳转地址、403、405 和连接失败等情况。只判断首个 HTTP 响应，不跟随跳转，也不执行 JavaScript。比较时忽略大小写、末尾的点和 `www.`，并允许父子域名之间的跳转。该规则未使用公共后缀表。
4. **连接耗时**。复用 GET 的计时，再用两次 HEAD 采样。三次请求都直连同一个目标 IP，忽略 curl 的代理环境变量和个人配置文件。HEAD 仅用于计时。脚本分别取各项的最小值，短时测量不代表长期表现。

网段模式还会从证书的 SAN 提取候选域名，按内置规则过滤通配符、公共 CDN、面板、测试站点等，再正向解析并按以上步骤检查。过滤规则只用于初筛，不能保证站点归属和稳定性。使用前请从实际客户端网络确认目标是否可达。

## 结果解读

表格只列通过检查的域名。每组优先列出标记为同网段的结果，再按 TLS 握手和 TCP 建连耗时升序排列。每组前三项标为“推荐”。

`--json` 将结果写入标准输出，进度和警告写入标准错误。下面是指定域名模式的示例数据。

```json
{
  "mode": "domains",
  "node_ip": "",
  "domains": [
    {
      "domain": "www.example.org",
      "ip": "192.0.2.41",
      "rtt_ms": 6,
      "tls_handshake_ms": 12,
      "same_subnet": false,
      "recommended": true
    }
  ]
}
```

- `rtt_ms` 是 TCP 建连时间的近似值，`tls_handshake_ms` 由 curl 的 `time_appconnect` 减去 `time_connect` 得到。
- `same_subnet` 比较解析地址与参考 IP 的 `/24` 前缀，扩大扫描时比较 `/22`。同一前缀不能证明物理位置相同。未提供参考 IP 且跳过扫描时，`node_ip` 为空，`same_subnet` 为 `false`。
- 内置清单和网段模式使用 `mode: "auto"`，结果分别在 `builtin` 和 `neighbors` 中。仅检查内置清单时 `scan_skipped` 为 `true`，`scan_range` 为空，`neighbors` 为 `[]`。

## 服务端配置示例

下方使用保留示例域名 `www.example.org`。请替换为实际验证的域名，只合并相关字段，并保留自己生成的密钥和短 ID。以下片段不能单独作为完整服务端配置启动。

### Xray-core

在入站的 `streamSettings` 下配置 [REALITY](https://xtls.github.io/config/transports/reality.html)。`dest` 和 `target` 是同一字段的别名，选用其中一个。客户端的 `serverName` 应匹配服务端 `serverNames` 中的一个名称。

```json
{
  "security": "reality",
  "realitySettings": {
    "dest": "www.example.org:443",
    "serverNames": ["www.example.org"]
  }
}
```

### sing-box

在入站的 [TLS 配置](https://sing-box.sagernet.org/en/docs/configuration/shared/tls/)中使用 `tls.reality.handshake`，将目标主机和端口分别写入 `server` 和 `server_port`。客户端的 `tls.server_name` 填写相应域名。

```json
{
  "tls": {
    "enabled": true,
    "server_name": "www.example.org",
    "reality": {
      "enabled": true,
      "handshake": {
        "server": "www.example.org",
        "server_port": 443
      }
    }
  }
}
```

## 后续巡检

同目录的 [reality_target_monitor.sh](./reality_target_monitor.sh) 可单独检查已选目标。使用 `--check` 无需 root，也不会发送 Telegram 消息。定时安装和卸载方法见 [README](./README.md)。

```bash
bash reality_target_monitor.sh --check www.example.org
```
