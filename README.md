# REALITY Target Scout & Monitor

用 [reality_target_check.sh](./reality_target_check.sh) 检查 Xray / sing-box REALITY 目标的 TLS、证书与首页跳转，测量 TCP 建连和 TLS 握手耗时。配套脚本支持每日巡检和 Telegram 告警。

Check REALITY targets, measure connection times, and monitor selected domains with optional Telegram alerts.

**默认只检查内置域名。** 本地和管道运行均等同于 `--builtin-only`，不会扫描网段或查询公网 IP。传入域名时只检查指定域名。

> [!WARNING]
> **机房端口扫描风险 / Port scanning can trigger abuse reports**
>
> 只有显式传入 `--scan`（`/24`，通常 253 个 IP）或 `--wide`（`/22`，约 1016 个 IP）才会探测网段内的 TCP 443 端口。短时间内向大量地址发起连接可能触发 Abuse 工单、IP 封锁或停机。
>
> 在 Hetzner、Netcup、DigitalOcean、Vultr、AWS 等平台上，请先核对服务条款。例如 [Hetzner 的专用服务器协议](https://www.hetzner.com/legal/dedicated-server/)明确禁止扫描他人的网络或 IP。**同一网段不代表已获授权。** 仅在获得目标网段授权且服务商允许时扫描。降低并发仍有风险。
>
> Both local and piped runs check built-ins by default. Only `--scan` (/24) or `--wide` (/22) enables subnet scanning. Only scan authorized networks where your provider permits it.

## 快速开始 / Quick start

需要 Bash、OpenSSL 1.1.1+、支持 HTTP/2 和 TLS 的 curl、Perl、支持 `-P` 的 xargs 和系统 CA 证书。macOS 如使用 LibreSSL，请参阅[环境准备](./reality_target_check.md#环境准备)。

### 一键运行 / Run from a URL

在 Linux 服务器上复制下方命令即可检查内置域名。命令固定到已审阅的[主脚本版本](https://github.com/steadyllm/reality_domain/blob/e151d868f298d8bde2c92af7f77fcf2d7c3dbb81/reality_target_check.sh)，下载成功且 `sha256sum` 校验通过后才运行，退出时清理临时文件。无需 root。

```bash
(f=$(mktemp) || exit 1; trap 'rm -f "$f"' EXIT; curl -qfsS https://raw.githubusercontent.com/steadyllm/reality_domain/e151d868f298d8bde2c92af7f77fcf2d7c3dbb81/reality_target_check.sh -o "$f" && printf '%s  %s\n' dd8930bf5c3280599ff8da21f4b969cd70be11798604c679e19622559f91a38d "$f" | sha256sum -c - >&2 && bash "$f" --builtin-only)
```

只检查指定域名并输出 JSON 时，将末尾的 `--builtin-only` 换为 `--json www.example.org`。升级主脚本时需同时更新提交 SHA 和文件校验值。

### 从本地文件运行 / Run a local copy

```bash
# 等同于 --builtin-only 或 --no-scan / Built-ins only
bash reality_target_check.sh

# 只检查指定域名，最多同时检查两个 / Check supplied domains only
bash reality_target_check.sh --jobs 2 www.example.org www.example.net

# 英文进度写入 stderr，JSON 写入 stdout / English logs and JSON results
bash reality_target_check.sh --en --json

bash reality_target_check.sh --help
```

指定域名、`--builtin-only` 或 `--no-scan` 均优先于扫描选项。`--ip`、`--jobs`、`--json` 等选项本身不会开启扫描。

`--jobs N` 限制同时执行的任务数，取值为 1–64。网段扫描默认并发 16，域名检查默认并发 4，两个阶段都受该上限约束。并发数不能保证每秒请求数。

### 结果与配置 / Results and configuration

- 检查 TLS 1.3、X25519、HTTP/2、证书链与主机名、证书剩余有效期（超过 30 天），以及首页 GET 的首跳。
- 同一域名的三次采样直连相同的 IPv4 地址，忽略 curl 代理环境变量和个人配置，分别取 TCP 建连和 TLS 握手耗时的最小值。
- [使用手册](./reality_target_check.md)包含 JSON 字段说明、网段标记规则及 Xray `realitySettings` 和 sing-box `tls.reality` 配置示例。

### 每日健康巡检 / Daily monitoring

[巡检脚本](./reality_target_monitor.sh)独立运行。先用自己的域名替换示例域名。安装定时任务需要 root 和 cron。

```bash
# 单次检查，无需 root，不读取配置、不推送 / One-off check
bash reality_target_monitor.sh --check www.example.org

# 安装每日 09:00 巡检 / Install the daily cron job
sudo bash reality_target_monitor.sh --install www.example.org

# 在服务器上设置 /etc/reality-monitor.conf 中的 TG_TOKEN 与 TG_CHAT 后测试推送
sudo bash reality_target_monitor.sh --test

# 卸载定时任务 / Remove the cron job
sudo bash reality_target_monitor.sh --uninstall
```

配置文件仅支持 `TARGETS`、`NODE_NAME`、`TG_TOKEN`、`TG_CHAT`、`WARN_DAYS` 和 `UI_LANG`。每行一个 `KEY="值"`，不执行 Shell 表达式。请保持权限为 `600`，真实凭据只保存在服务器上。Telegram 推送需要 Perl 的 `JSON::PP` 模块。

首页检查使用 GET，接受 2xx 和有效的同站 3xx。检查成功返回 `0`，目标异常或配置错误返回 `1`，通知发送失败返回 `2`。不配置 Telegram 时只记日志，`--test` 则要求两个 Telegram 字段都已配置。

## 开发与检查

在仓库根目录运行 `python3 -B -m unittest discover -s tests -v`。测试通过临时目录模拟网络、Telegram 和 cron，不需要真实密钥或 root 权限。

提交前运行 `.githooks/pre-commit` 检查 Git 暂存区。要在当前仓库自动运行，可在确认没有其他自定义钩子后执行 `git config --local core.hooksPath .githooks`。检查会拦截被忽略的文件和部分常见凭据格式，仍需人工核对提交内容。

## License

MIT License
