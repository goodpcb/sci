# Sing-Box + Caddy v5.4.0-preview 部署套件

面向个人 VPS 的交互部署脚本。默认选择 **Reality + Hysteria 2**，也可选择仅 Reality 或仅 HY2。包含 Reality 时会询问是否启用系统 BBR，默认关闭。网站提供 API 风格首页及 JSON 健康接口，H2 和 gRPC 放在高级选项。通过 Cloudflare Worker `sci.zdxq.xyz` 分发安装、卸载脚本。

本分支为 **v5.4.0-preview**，新增独立可选 Swap 管理，等待 GCP 实机验证。默认分发 `main` 暂时保留 v5.3.2；已有固定标签保持不变。默认 Sing-Box 仍为 `1.14.3`。

## 可选 Swap 管理（GCP 验证分支）

Swap 用于缓解内存压力，默认不创建，不直接提高代理速度。可在已有旧版节点或未安装节点的 VPS 上单独运行，不要求重新部署或重启节点服务。所有操作需要 root；支持前述 Debian/Ubuntu 版本、systemd，文件系统限定为 ext4/XFS。Btrfs、网络文件系统和文件级加密 Swap 暂不自动配置。

先下载本分支脚本并查看状态：

```bash
curl -fL https://raw.githubusercontent.com/goodpcb/sci/feat/optional-swap/install.sh -o install-swap.sh && sudo bash install-swap.sh swap status
```

运行 `sudo bash install-swap.sh swap` 打开菜单。支持以下独立命令，创建、调整、删除及恢复默认都会询问确认：

```bash
sudo bash install-swap.sh swap status
sudo bash install-swap.sh swap add --size 1G
sudo bash install-swap.sh swap resize --size 2G
sudo bash install-swap.sh swap remove
sudo bash install-swap.sh swap recover
```

大小使用整数 `M` / `G`（也支持 MiB/GiB），范围 128M—64G。`--yes` 可显式跳过变更确认。通过本分支完成节点安装后也可以使用 `sudo sb-v52 swap`；旧部署可一直使用下载的脚本管理 Swap，不必更新原管理程序。

- 状态展示物理内存、可用内存、全部活动 Swap 的大小/使用量/优先级及本脚本操作状态。
- 只管理 `/var/lib/sb-v52-swap/swapfile`，元数据在同目录 `state.json`；其他 Swap、节点配置和 `vm.swappiness` 保持原样。只读状态不创建管理目录。
- 创建使用实际写入的文件块、0600 文件权限及 0700 管理目录，通过 `swapon` 在线启用，并添加带专属标记的 `/etc/fstab` 条目。只调用 systemd daemon-reload，不重启服务或主机。
- 创建和调整需在新文件之外保留至少 512MiB 磁盘余量。调整或删除活动 Swap 前，可用内存至少需覆盖该 Swap 已用量加 128MiB 余量；会在 swapoff 前再次检查。这是保守的即时预检，不能保证并发负载不再增长；swapoff 返回失败时不强删文件。
- 调整时暂存原文件于 `swapfile.previous`，新 Swap 成功启用后再清理。大小相同不会重新创建。其他程序替换文件、文件权限/归属异常、符号链接/硬链接或 fstab 条目被改动时拒绝操作。
- 中断状态写入独立日志元数据；`swap recover` 恢复原文件和运行状态，或撤销未完成创建。不能确认文件归属时保留现场并提示人工检查。fstab 只增删本脚本的标记条目，不覆盖其他条目；变更时检测并发修改。
- 节点卸载和节点回滚均保留独立 Swap。需要删除时仍可使用下载的脚本执行 `swap remove`；不要求先卸载节点。

本分支通过 98 项 Python 回归检查（含 36 项 Swap 检查）、7 项 Worker 检查，以及安装/卸载 Shell 语法和内嵌代码一致性检查。Swap 检查采用隔离的命令/内核状态模拟和文件事务测试，Windows 上未实际启用内核 Swap。GCP 仍需验证：创建→确认在线生效及文件权限→增大/缩小→低内存拒绝→删除并保留原有 Swap；开机自动启用在计划重启时验证，正常操作不要求重启。

## 下载版本选择

默认下载跟随 `main` 分支的最新版。使用 URL 的 `version` 参数可选择固定 Git 标签，安装与卸载入口均支持。

| 选择 | 安装脚本 | 卸载脚本 |
| --- | --- | --- |
| 最新版 | `https://sci.zdxq.xyz/` | `https://sci.zdxq.xyz/uninstall` |
| 固定 v5.2 | `https://sci.zdxq.xyz/?version=v5.2` | `https://sci.zdxq.xyz/uninstall?version=v5.2` |
| 固定 v5.3 | `https://sci.zdxq.xyz/?version=v5.3` | `https://sci.zdxq.xyz/uninstall?version=v5.3` |
| 固定 v5.3.1 | `https://sci.zdxq.xyz/?version=v5.3.1` | `https://sci.zdxq.xyz/uninstall?version=v5.3.1` |
| 固定 v5.3.2 | `https://sci.zdxq.xyz/?version=v5.3.2` | `https://sci.zdxq.xyz/uninstall?version=v5.3.2` |

`version=5.2` 与 `version=v5.2` 等效，`version=latest` 选择最新版。不存在的版本返回 404，非法版本格式或重复版本参数返回 400。响应头 `X-Script-Ref` 显示选择的分支或标签。

`v5.2` 标签保存本次发布前的原始仓库快照，其中安装脚本标记为 5.2.1，独立卸载脚本标记为 5.2。既有版本标签保持固定，后续修改通过新的版本号发布。

下载时的 URL `version` 参数选择本项目脚本版本。执行 `install.sh --version 1.14.3` 则选择 Sing-Box 核心版本。

若分发域名触发 Cloudflare 人机验证，可从公开 GitHub 仓库直接下载。

```bash
# 最新版
curl --proto '=https' --tlsv1.2 -fSL --retry 2 https://raw.githubusercontent.com/goodpcb/sci/main/install.sh -o install.sh
# 固定旧版
curl --proto '=https' --tlsv1.2 -fSL --retry 2 https://raw.githubusercontent.com/goodpcb/sci/v5.2/install.sh -o install-v5.2.sh
```

已有 VPS 更新到所下载版本时，执行 `bash -n install.sh && sudo bash install.sh install`，按提示保留原域名和端口。下载新版后运行安装命令会更新服务器上的管理程序及配置，已运行的部署按用户执行时机更新。

## v5.3.2 Ubuntu 26.04 支持

增加 Ubuntu `26.04` LTS 的发行版识别，覆盖 `/etc/os-release` 中 `VERSION_ID="26.04"` 的 26.04.1 等点版本。保留 root、systemd、CPU 架构、配置归属与服务 override 检查，不自动放行其他新版本或衍生发行版。未知系统报错会显示实际发行版名称。

已核对 Ubuntu 官方 [26.04 Python 3](https://packages.ubuntu.com/resolute/python3) 和 [Caddy 软件包](https://packages.ubuntu.com/resolute/caddy) 信息。Caddy 位于 universe，VPS 的现有 APT 源需要启用该组件；本脚本不会自动增加软件源。新增版本识别和保护条件回归测试，Ubuntu 26.04 的完整安装、证书与协议实连仍需 VPS 验证。

## v5.3.1 安装可靠性修复

- APT 安装等待 dpkg 锁，更新索引单独对列表锁冲突重试，锁等待最多 300 秒。不会删除锁文件、终止系统更新，软件源/签名等非锁错误不会按锁占用重试。
- APT 操作完整输出保存在 `/var/log/sb-v52/` 的独立日志中，失败后展示原因、日志末尾与文件位置。日志包含系统软件源信息，仅 root 可读；卸载及回滚保留日志。
- 在备份和软件安装之前检查域名 A、AAAA，展示系统解析器返回的全部地址，逐个与本机公网接口地址比较。无记录、明确不匹配、错误 AAAA 或查询失败时提前退出。查询最多 15 秒；系统解析结果不等于证书机构看到的 DNS 传播结果。
- NAT、路由附加 IP 等特殊环境可重复使用 `--expected-ip IP`，按 IPv4/IPv6 分别覆盖该族的预期地址。无法取得接口地址时尝试通过 `api4.ipify.org` / `api6.ipify.org` 识别公网出口，每次最多 5 秒；出口地址不能证明入站映射，无法确认时会明确警告，不凭猜测拒绝 IPv4 部署。
- IPv4 正确不会掩盖错误 AAAA；存在 AAAA 而本机没有可识别公网 IPv6、也未取得 IPv6 出口时提前退出，特殊 IPv6 映射使用 `--expected-ip` 明确指定。
- 证书申请保留 180 秒上限，Caddy 停止时提前报错；失败摘要包含本次等待期间最近的 Caddy 日志，便于排查端口、域名和 CA 错误。DNS 预检不能证明公网 TCP 80/443 入站可达。
- 回滚跳过不存在的 unit，检查停止、启用及启动操作与最终服务状态。真实恢复失败会报告原始错误和备份位置，不输出恢复成功。已安装的软件包及新建账户仍保留，重跑可复用。

特殊网络示例，填写你实际控制并已映射到 VPS 的公网地址：

```bash
sudo bash install.sh install --expected-ip 你的公网IPv4 --expected-ip 你的公网IPv6
```

默认仍使用交互 SSH 安装；本次未增加 cloud-init/Ansible 非交互部署入口。`--yes` 仍仅用于卸载确认。

## v5.3 部署选项

首次安装的交互流程如下。

```text
部署方式
  1) Reality + HY2（默认）
  2) 仅 Reality
  3) 仅 HY2

选择包含 Reality → 是否启用系统 BBR（默认 n）→ Reality 地址、端口与握手目标
选择包含 HY2     → HY2 UDP 端口
高级协议        → 按需展开 H2/gRPC，默认 n
```

菜单选择后会询问网站/HY2 域名。三种方式均部署 Caddy HTTPS 网站，因此均需该域名及 TCP 80/443。仅 HY2 模式跳过 Reality 与 BBR 提问。关闭的协议会从监听配置、节点链接、端口提示和健康检查中移除。再次配置时默认保留原协议组合、已有凭证和本脚本 BBR 选择。

BBR 使用系统内核已有支持，必要时尝试加载系统自带 `tcp_bbr` 模块。内核缺少 BBR 时会显示原因并跳过优化。启用后影响本机新建 TCP 连接，效果取决于线路。HY2 的客户端到服务器 QUIC 链路使用程序自身的拥塞控制。

BBR 原始算法保存在状态文件，持久化配置位于 `/etc/sysctl.d/90-sb-v52-bbr.conf`。关闭本脚本 BBR、切换为仅 HY2、卸载或回滚时恢复记录的设置。已有系统 BBR 会被记录为原值，退出本脚本管理后仍保持原有 BBR。人工修改的运行时算法会保留，人工修改的同名配置文件会触发检查提示。其他系统调优工具可能覆盖持久化配置，重启后可用 `sb-v52 health` 检查当前值。

默认网页展示 API 接口说明、请求示例和响应示例。`GET /healthz` 返回 HTTP 200、`Content-Type: application/json` 及 `{"status":"ok","service":"api-gateway"}`，用于检查 HTTP 入口是否响应。实际代理协议通过客户端分别验收。重新配置会升级旧的默认个人网站首页，人工修改过的首页会保留。`/healthz` 为保留路径。

## v5.2 的主要变化

| 项目 | 当前行为 |
| --- | --- |
| 交互输入 | 分别打开终端读、写流，修复 `File or stream is not seekable` 错误 |
| 协议选择 | 可选 Reality + HY2、仅 Reality、仅 HY2；H2/gRPC 置于高级选项 |
| 凭证保留 | 可识别的 v5.1 配置迁移或重复配置时，保留已有 UUID、密码、Reality 密钥和 short ID |
| 下载检查 | 仅从官方 GitHub 下载 Sing-Box，执行前校验 SHA256；不使用第三方下载镜像 |
| 证书处理 | 等待受信任正式证书约 180 秒；失败则回滚，不生成跳过 TLS 验证的链接 |
| 证书同步 | 每 30 分钟检查 Caddy 证书；验证域名、有效期、信任链和密钥匹配后同步 |
| 服务权限 | Sing-Box 使用独立非 root 账户，配置与私钥限制读取权限 |
| 部署与升级 | 配置预检、备份、启动检查；失败时恢复程序、配置和原服务状态 |
| 卸载 | 先备份，再删除可识别的本部署；保留系统包、账户、证书存储和备份 |
| 系统设置 | Reality 可选系统 BBR 并记录原值，默认关闭 |

独立 UUID 可以分别管理不同协议的凭证；服务器本身被入侵时，不能靠 UUID 分离保护所有节点。

## 支持环境

- Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04。
- CPU：amd64（x86_64）或 arm64（aarch64）。
- 需要 root 权限、Python 3 和运行中的 systemd；不支持普通非 systemd 容器。
- 需要可用的 APT 源，以及访问 GitHub Releases、ACME 证书服务和所选 Reality 握手目标的网络。

安装会通过系统现有 APT 源安装 Caddy 与基础依赖，新版不添加第三方 APT 源。旧版已经添加的 Caddy 源不会被自动移除；安装或重新配置时，APT 可能升级已有软件包。**APT 包安装、升级和新建服务账户不在文件回滚范围。**

上述是脚本支持的目标环境，并不表示已经完成所有系统与架构组合的实际部署测试。

## 协议与默认端口

| 服务 / 协议 | 公网端口 | 后端监听 | 默认状态 |
| --- | --- | --- | --- |
| Caddy HTTP / HTTPS 网站 | TCP 80 / 443 | Caddy 直接监听 | 开启 |
| VLESS Reality | TCP 8443 | Sing-Box 直接监听 | 默认开启，可单独选择或关闭 |
| Hysteria 2 | UDP 8444 | Sing-Box 直接监听 | 开启，可关闭 |
| VLESS H2 | TCP 443 | 127.0.0.1:10001，经 Caddy 反代 | 可选，默认关闭 |
| VLESS gRPC | TCP 443 | 127.0.0.1:10002，经 Caddy 反代 | 可选，默认关闭 |

Reality 和 HY2 端口可在安装时修改，必须在 1024—65535 之间。H2 的公网入口使用 HTTPS/HTTP2，Caddy 与未配置 TLS 的 Sing-Box HTTP 后端使用 HTTP/1.1；gRPC 后端使用 h2c。可选协议的后端端口无需在公网防火墙中开放。

Caddy 还可能监听 UDP 443 提供 HTTP/3；它不是本部署申请证书、使用 TCP 网站入口或 H2/gRPC 的必要条件。

## 安装前准备

1. 准备一个直指 VPS 的网站/HY2 域名，配置正确的 A/AAAA 记录。此域名在 Cloudflare 使用“仅 DNS”，不要开启 CDN 代理。没有可用 IPv6 时不要保留错误的 AAAA 记录。
2. 在 VPS 防火墙与云平台安全组放行 TCP 80/443、所选 Reality TCP 端口，以及启用 HY2 时的 UDP 端口。
3. Reality 握手目标应可访问且支持 TLS 1.3；默认目标是 `addons.mozilla.org`，实际可用性需自行确认。
4. 保留 SSH 管理访问。脚本不会自动修改管理入口或防火墙规则。
5. 如果已有网站、其他 Sing-Box 配置或 systemd override，先检查兼容性。脚本不会自动合并多站点配置。

没有 Python 3 时先安装：

```bash
sudo apt-get update && sudo apt-get install -y python3
```

Worker 分发域名 `sci.zdxq.xyz` 可以绑定 Worker；它与安装时输入的 VPS 网站/HY2 域名承担不同功能。

## 安装或迁移

先完整下载，下载成功后再执行：

```bash
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --connect-timeout 15 --max-time 180 https://sci.zdxq.xyz/ -o install.sh && sudo bash install.sh install
```

查看参数：

```bash
bash install.sh --help
```

从本仓库原 v5.1 迁移时，脚本会读取 `/etc/sing-box/config.json`、`domain.txt` 与 `node_info.txt`。其中的旧 Reality 公钥必须可读取；无法确认配置来源或公钥时拒绝自动迁移。原凭证保留，H2/gRPC 是否启用由交互选择决定。

没有显式指定版本时，可识别的已有稳定 `1.14.x` 核心会被保留。已有核心不是稳定 `1.14.x` 时，需要明确选择兼容版本：

```bash
sudo bash install.sh install --version 1.14.3
```

安装和迁移会短暂重启服务。证书申请失败、配置检查失败或启动检查失败时自动恢复旧文件和服务状态。

若存在未知 Caddyfile，脚本会拒绝覆盖。`--adopt-caddy` 表示允许备份后接管**整个 Caddyfile**，不是合并其他站点；仅在确认可以替换原网站配置时使用。

## 卸载

```bash
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --connect-timeout 15 --max-time 180 https://sci.zdxq.xyz/uninstall -o uninstall.sh && sudo bash uninstall.sh
```

`/un` 是同一路由的别名。默认需要按提示输入 `UNINSTALL`；明确需要非交互执行时使用 `sudo bash uninstall.sh --yes`。

卸载会先创建备份，然后停用并删除本脚本管理的 Sing-Box 服务、配置、程序、证书同步任务及管理命令。

- Caddyfile 与脚本生成内容完全一致时，停用本部署网站并删除该配置。
- Caddyfile 被修改过时，保留 Caddy 服务、配置和网页目录，提示人工检查指向已卸载后端的残留反代规则。
- 保留 Caddy 系统包、Caddy 证书存储、APT 依赖、服务账户、额外用户文件和全部备份，不执行 `apt autoremove`。
- 旧 v5.1 遗留的 `cert/server.crt`、`cert/server.key` 也不会直接删除。备份及遗留文件可能含私钥，请自行保管和清理。
- 只卸载能通过 v5.2 状态文件识别的部署；未知配置或尚未迁移的 v5.1 不会直接删除。
- 卸载失败时恢复卸载前的文件与服务状态。

## 运维命令

| 任务 | 命令 |
| --- | --- |
| 显示节点分享链接 | `sudo sb-v52 links` |
| 健康检查 | `sudo sb-v52 health` |
| 手动同步证书 | `sudo sb-v52 sync-cert` |
| 旧命令兼容入口 | `sudo sb-sync-cert` |
| 明确指定核心版本进行升级 | `sudo sb-v52 upgrade --version 1.14.3` |
| 恢复指定备份 | `sudo sb-v52 rollback --backup /var/backups/sb-v52/实际备份目录` |
| 查看近期日志 | `sudo journalctl -u sing-box -u caddy -u sb-v52-cert-sync.service -n 80` |
| 查看定时任务 | `systemctl list-timers sb-v52-cert-sync.timer` |
| 网站 JSON 健康接口 | `curl --fail https://你的域名/healthz` |

`--version` 仅接受稳定 `1.14.x`。非默认版本必须在官方 Release 资产中提供有效 SHA256 digest，否则拒绝安装。跨版本升级需重新审核配置，不自动执行。

证书每 30 分钟检查一次，内容变化时才重启 Sing-Box，重启可能中断现有连接。`health` 会报告 HY2 证书无效或剩余有效期不足 7 天的情况；它不主动发送告警，也不自动执行软件升级。

## 文件、备份与恢复

| 内容 | 路径 |
| --- | --- |
| Sing-Box 配置 | `/etc/sing-box/config.json` |
| 管理状态及凭证 | `/etc/sing-box/state-v52.json` |
| 节点分享链接 | `/etc/sing-box/node_info.txt` |
| Caddy 配置 | `/etc/caddy/Caddyfile` |
| 本部署网页 | `/var/www/sb-v52/` |
| 部署备份 | `/var/backups/sb-v52/` |
| 可选 BBR 配置 | `/etc/sysctl.d/90-sb-v52-bbr.conf` |

节点链接、管理状态和备份含敏感凭证，切勿上传到公开仓库。备份不会自动清理；请自行维护磁盘空间。手工修改配置后，升级和卸载的所有权检查可能拒绝操作，需人工核对。

卸载后管理命令已经删除，需要使用下载的安装脚本恢复：

```bash
sudo bash install.sh rollback --backup /var/backups/sb-v52/实际备份目录
```

恢复旧 v5.1 备份也会恢复其旧配置、服务权限等行为，不能视为仍具有 v5.2 的全部加固措施。

## 验证与限制

v5.3 的回归检查使用 `python3 -m unittest discover -s tests -v`。检查覆盖部署菜单、15 种非空协议组合的配置及链接、旧状态兼容、安装与重配置入口、BBR 开关与原值恢复、失败回滚、独立卸载、人工配置保护和 API 首页升级。系统服务、下载、证书及内核参数采用隔离模拟。安装和卸载脚本的内嵌管理代码有一致性检查。

v5.3 已通过 27 项回归检查，并在 Windows 环境使用真实 Sing-Box `1.14.3` 和 Caddy `2.11.7` 完成全部 15 种非空协议组合的配置检查。本机运行 Caddy 验证了 `/healthz` 的状态码、JSON 类型与响应内容，Chrome 的 1440px 和 390px 视口检查通过。

Worker 下载入口通过 `node --test tests/test_worker.mjs` 验证，7 项检查覆盖最新版、固定版本、卸载 HEAD 请求、非法版本、未知路径、上游 404 和请求失败。

**上述目标 Linux 系统的完整 VPS 安装、BBR 内核生效与重启持久化、代理端到端连接仍待验证。** 已有新机失败与回滚的实测反馈用于补充回归，不代表所有发行版完成验收。安装后的 `health` 检查覆盖本机服务、配置、进程监听、HTTPS 和证书，仍需使用客户端分别测试实际启用的协议。

## 仓库与 Worker 部署

仓库地址：<https://github.com/goodpcb/sci>。`install.sh` 与 `uninstall.sh` 必须放在 `main` 分支根目录。

现有 Worker 仍可使用。仓库中的 [worker.js](worker.js) 是可选的改进版，保留 `/`、`/uninstall`、`/un` 路由，并增加错误路径 404、方法限制和上游异常处理。

推送、Worker 配置、下载检查和恢复说明见 [DEPLOY_GUIDE.md](DEPLOY_GUIDE.md)。
