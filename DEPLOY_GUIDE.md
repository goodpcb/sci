# GitHub 仓库与 Cloudflare Worker 部署说明

当前 `feat/optional-swap` 为 v5.4.0-preview 验证分支，先在 GCP 验证后再决定合入 main。下面原有 main 发布说明不代表预览版已发布到默认下载入口。Swap 试用命令见 README；`bash install-swap.sh swap` 不会执行节点安装、APT 安装或重启服务。

本仓库通过 `sci.zdxq.xyz` 从 GitHub raw 分发脚本。仓库为 `goodpcb/sci`，分支为 `main`。

v5.3 提供 Reality + HY2、仅 Reality、仅 HY2 三种部署选择。包含 Reality 时可选系统 BBR，默认关闭。Caddy 网站提供 API 风格首页及 `/healthz` JSON 接口。升级安装脚本时同步更新独立卸载脚本，使 BBR 恢复和备份处理保持一致。

v5.3.1 修复新机 APT 锁竞争，增加安装前 A/AAAA 检查、APT/证书失败诊断和服务状态可验证的回滚。源码仍以安装与卸载两个独立单文件分发，使用相同的内嵌管理代码。已有 v5.2/v5.3 状态文件和备份保持兼容。

v5.3.2 增加 Ubuntu 26.04 LTS 识别（包括 VERSION_ID 为 26.04 的点版本），保留 systemd、root 和架构等检查。Ubuntu 的 Caddy 包位于 universe，需要现有 APT 源包含该组件；Ubuntu 26.04 完整部署仍需 VPS 实测。

## 1. 使用更新包

更新包包含以下文件，解压后放到仓库根目录，保留测试文件的子目录结构。

```text
install.sh
uninstall.sh
README.md
DEPLOY_GUIDE.md
worker.js
tests/test_deployment.py
tests/test_worker.mjs
tests/test_swap.py
```

包中不包含 `.git`、服务器配置、节点凭证或私钥。覆盖的是项目源码与说明文档，不需要替换本地仓库的 Git 元数据。

已有本地仓库时先确认工作区状态，并处理自己尚未提交的改动，再更新 `main`：

```bash
git status --short
git switch main
git pull --ff-only origin main
```

没有本地仓库时：

```bash
git clone https://github.com/goodpcb/sci.git
cd sci
```

随后将更新包复制到当前仓库目录，或在当前目录解压更新包。保留已有个人改动后再更新。

## 2. 检查、提交和推送

在仓库根目录执行：

```bash
bash -n install.sh
bash -n uninstall.sh
git diff --check
git diff --stat
git status --short
python3 -m unittest discover -s tests -v
node --test tests/test_worker.mjs
```

查看 `git diff`，确认更改符合预期后提交并推送：

```bash
git add install.sh uninstall.sh README.md DEPLOY_GUIDE.md worker.js tests/test_deployment.py tests/test_worker.mjs
git commit -m "增加部署协议选项、可恢复 BBR 和 API 风格网站"
git push origin main
```

这一步由仓库所有者执行；打包文件本身不会自动推送，也不会自动修改 Cloudflare Worker。

## 3. Worker 配置

默认下载对应以下 GitHub raw 根地址。

```text
https://raw.githubusercontent.com/goodpcb/sci/main
```

它已有的分发关系：

| Worker URL | 上游文件 |
| --- | --- |
| `https://sci.zdxq.xyz/` | `install.sh` |
| `https://sci.zdxq.xyz/uninstall` | `uninstall.sh` |
| `https://sci.zdxq.xyz/un` | `uninstall.sh` |
| `https://sci.zdxq.xyz/?version=v5.2` | `v5.2` 标签中的 `install.sh` |
| `https://sci.zdxq.xyz/uninstall?version=v5.2` | `v5.2` 标签中的 `uninstall.sh` |

无 `version` 参数或 `version=latest` 时跟随 `main`，`version=v5.2` 等参数读取对应 Git 标签。标签创建后保持固定。脚本版本参数与安装器选择 Sing-Box 核心的 `--version` 参数分别使用。

版本选择需要将本仓库 [worker.js](worker.js) 部署到现有 Worker，并保留 `sci.zdxq.xyz` 域名绑定及当前兼容设置。GitHub 提交与 Cloudflare Worker 部署分别执行。日后仅更新安装或卸载脚本时，默认下载会随 `main` 更新。

改进版增加：

- 明确允许 `/`、`/install`、`/install.sh`、`/uninstall`、`/un`、`/uninstall.sh`，其余路径返回 404。
- 仅接受 GET/HEAD；其他方法返回 405。
- GitHub HTTP 错误保留对应状态码；请求异常返回 502。
- 对上游请求设置超时，并对返回脚本设置 `Cache-Control: no-store`。
- `version=v5.2` 或 `version=5.2` 选择固定标签，并返回 `X-Script-Ref` 便于核对。

GitHub raw 仍可能存在上游缓存，不能把响应缓存头理解成所有更新都会立即生效。推送后先核对 Worker 返回的文件内容再执行。

若 curl 得到带 `Cf-Mitigated: challenge` 的 403，说明请求被 Cloudflare 人机验证拦截。此时可使用 README 中的 GitHub 直链。分发域名供命令行下载时，需要在 Cloudflare 的防护配置中允许相应下载请求。

## 版本标签发布

首次保留旧版时，将 `v5.2` 标签固定到原始提交 `1b4035d6d6dc7e7d46f80f9acaa7efc1dfa224d2`。该快照安装脚本标记为 5.2.1，独立卸载脚本标记为 5.2。

新版本完成检查后，为相应提交创建新的版本标签，并将提交推送到 `main`。例如本次发布使用 `v5.3`，后续改动使用新的版本号。已存在标签的目标提交先核对，保留原版本内容。

## 4. 推送后核对下载

在测试 VPS 上先下载，不立即执行：

```bash
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --max-time 180 https://sci.zdxq.xyz/ -o install.sh
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --max-time 180 https://sci.zdxq.xyz/uninstall -o uninstall.sh
bash -n install.sh
bash -n uninstall.sh
bash install.sh --help
bash uninstall.sh --help
```

如果显示 404，检查 `main` 分支根目录是否有文件名完全一致的 `install.sh` 与 `uninstall.sh`。仓库必须能被 Worker 访问；当前 Worker 未配置访问私有仓库的认证。

若要确认是否为刚推送的版本，可分别在本地仓库和 VPS 执行 `sha256sum install.sh uninstall.sh`，比较结果。哈希不一致时先排查下载内容或缓存，不要执行未知版本。

## 5. 安装与卸载命令

安装 / 从原 v5.1 迁移：

```bash
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --connect-timeout 15 --max-time 180 https://sci.zdxq.xyz/ -o install.sh && sudo bash install.sh install
```

卸载：

```bash
curl --proto '=https' --tlsv1.2 -fSL --retry 2 --connect-timeout 15 --max-time 180 https://sci.zdxq.xyz/uninstall -o uninstall.sh && sudo bash uninstall.sh
```

默认卸载需输入 `UNINSTALL`；只有明确希望跳过交互时才附加 `--yes`。卸载适用于可识别的 v5.2 部署，尚未迁移的 v5.1 不会被直接删除。

在 VPS 安装前完成 Python 3、DNS、端口放行与已有服务检查，详见 [README.md](README.md)。请先使用能恢复的测试 VPS 验证；当前版本尚未完成所有目标系统的实际安装或代理端到端连接测试。

## 6. 故障排查与恢复

安装后：

```bash
sudo sb-v52 health
sudo journalctl -u sing-box -u caddy -u sb-v52-cert-sync.service -n 80
```

`health` 通过后，仍需客户端分别测试 Reality、HY2 及启用的可选协议。常见检查项包括域名是否直指 VPS、错误的 AAAA 记录、TCP 80/443、HY2 UDP 端口及 Reality 握手目标是否可访问。

新机系统更新占锁时，APT 锁等待最多 300 秒，索引列表锁单独重试。APT 失败摘要包含日志位置，完整输出保存在 `/var/log/sb-v52/`。请保留原始错误及对应日志，不需要删除锁文件或终止自动安全更新。

DNS 预检在创建备份和安装依赖前执行。NAT、多 IP 或额外路由公网地址可用 `--expected-ip IP` 重复指定，IPv4/IPv6 分别校验；不能把公网出口 IP 等同于入站地址。预检通过后，公网 80/443 入站和证书申请仍需实际验证。证书失败摘要附上本次等待期间的 Caddy 日志。

回滚会跳过不存在的 unit，并验证原启用/运行状态。任何真实恢复失败都应先人工检查报告中的备份位置；不要将“已安装的包和账户保留”误认为回滚失败，恢复成功后可直接重跑。

备份位于 `/var/backups/sb-v52/`，含节点凭证和私钥，不要上传到 GitHub。未卸载时可以用：

```bash
sudo sb-v52 rollback --backup /var/backups/sb-v52/实际备份目录
```

卸载后管理命令已经删除，使用下载的安装脚本恢复：

```bash
sudo bash install.sh rollback --backup /var/backups/sb-v52/实际备份目录
```

回滚恢复脚本管理的程序、文件与原服务状态，不卸载 APT 安装的软件包，也不删除新建账户。

## 7. 交互终端修复

已修复旧 v5.2 在首次提示前出现的 `File or stream is not seekable` 错误。原因是 Python 以 `r+` 模式打开不可寻址的 `/dev/tty`；新版分别打开读、写流。安装和卸载脚本都已修复，安装与卸载提示的普通输入、回车默认值及 UTF-8 输入已通过伪终端测试。该错误发生在创建备份、安装依赖及修改服务之前。请推送新版文件后重新下载运行。
