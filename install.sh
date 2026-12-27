#!/usr/bin/env bash
# v5.4.0 preview: optional, independently managed swap with recovery.
# v5.2: Caddy + Reality + Hysteria2; H2/gRPC optional; uninstall supported.
# Requires Debian 12/13 or Ubuntu 22.04/24.04/26.04, systemd, amd64/arm64.
# bash install.sh --help
set -Eeuo pipefail
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'HELP'
用法：sudo bash install.sh [install|upgrade|health|sync-cert|links|rollback|uninstall|swap] [选项]
install          首次安装 / 从原 v5.1 迁移 / 交互重新配置（保留凭证）
upgrade          只升级 Sing-Box，需 --version 1.14.x，保留配置
health           检查服务、配置、监听端口、HTTPS 和证书有效期
sync-cert        同步 Caddy 正式证书；内容改变才重启 Sing-Box
links            显示分享链接（含敏感凭证）
uninstall        备份后卸载本脚本管理的部署；保留系统包、账户与备份
--yes            卸载或 Swap 变更时跳过交互确认
swap             独立 Swap 菜单；也可 swap status|add|resize|remove|recover
--size 1G        Swap 大小，支持整数 M/G（128M—64G）；创建/调整时使用
rollback         恢复指定备份，需 --backup /var/backups/sb-v52/时间戳
--version X      明确选择稳定 1.14.x；默认固定 1.14.3
--adopt-caddy     允许备份并接管现有 Caddyfile；会替换其中原有站点
--expected-ip IP  指定域名应指向的公网 IP，可重复；用于 NAT、多 IP 等特殊网络
说明：按需选择 Reality/HY2；Reality 可选系统 BBR，默认关闭。
BBR 使用系统现有内核，影响本机新建 TCP 连接；不直接控制 HY2 的 QUIC 链路。
安装会通过现有 APT 源安装 Caddy 与基础依赖。APT 包安装不在文件回滚范围。
安装前：域名 A/AAAA 直指 VPS；放行 TCP 80/443、Reality TCP、HY2 UDP。
IPv6 的 AAAA 若配置错误会影响证书申请，请先修正或删除错误记录。
不自动修改 DNS、防火墙、SSH，也不自动安装安全补丁。
BBR 设置记录原值，关闭本脚本 BBR、卸载和回滚时恢复；人工改动会保留或提示检查。
现有独立网站不会合并；--adopt-caddy 会接管整个 Caddyfile，请谨慎使用。
首次无 Python3 时先安装：apt-get update && apt-get install -y python3
节点信息：/etc/sing-box/node_info.txt（root-only，切勿公开）
配置备份：/var/backups/sb-v52/（含私钥，不自动清理）
同步周期：30 分钟；证书改变会短暂重启 Sing-Box，连接可能中断。
health 是本机配置/服务/监听/HTTPS/证书检查，仍须客户端测试每个协议。
排错：journalctl -u sing-box -u caddy -u sb-v52-cert-sync.service -n 80
迁移会短暂重启服务；保留原脚本四种协议的凭证，但 H2/gRPC 默认关闭。
APT 锁最多等待 300 秒；失败摘要包含原因，完整日志保存在 /var/log/sb-v52/。
安装前检查 A/AAAA；DNS 预检不能证明公网 80/443 入站可达。
支持 Debian 12/13、Ubuntu 22.04/24.04/26.04，需要运行中的 systemd。
Swap 默认不启用；只修改本脚本创建的 Swap，节点卸载与回滚保留 Swap。
Swap 操作无需重启；需要运行中的 systemd 和 ext4/XFS 文件系统。
当前脚本版本为 v5.4.0-preview，默认 Sing-Box 1.14.3。

HELP
    exit 0
fi
[[ $EUID == 0 ]] || { echo '请使用 sudo / root 运行。' >&2; exit 1; }
command -v python3 >/dev/null || {
    echo '需要 Python 3。请先运行：sudo apt-get update && sudo apt-get install -y python3' >&2
    exit 1
}
# Runtime source is passed separately, keeping /dev/tty available for prompts.
TASK_FILE=$(mktemp)
trap 'rm -f "$TASK_FILE"' EXIT
cat > "$TASK_FILE" <<'PYTHON'
import argparse
import contextlib
import copy
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import pwd
import re
import secrets
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
import uuid

VERSION = '5.4.0-preview'
DEFAULT_SB = '1.14.3'
PINNED = {
    'amd64': 'e2bdf179c15a3652955dc44867e33ca0965c9c9b91b34267dcc5a5d639a5feee',
    'arm64': '29dae24d76bea3bc62d07dd3e60cfc12003de7debbd6b768df9be9c68360174e',
}
BASE = Path('/etc/sing-box')
STATE = BASE / 'state-v52.json'
BIN = Path('/usr/local/bin/sing-box')
ENGINE = Path('/usr/local/lib/sb-v52/manager.py')
BACKUPS = Path('/var/backups/sb-v52')
CADDY = Path('/etc/caddy/Caddyfile')
SERVICE = Path('/etc/systemd/system/sing-box.service')
SYNC_UNIT = Path('/etc/systemd/system/sb-v52-cert-sync.service')
TIMER = Path('/etc/systemd/system/sb-v52-cert-sync.timer')
WEB = Path('/var/www/sb-v52')
APT_LOG_DIR = Path('/var/log/sb-v52')
BBR_FILE = Path('/etc/sysctl.d/90-sb-v52-bbr.conf')
BBR_CONFIG = '# Managed by sb-v52\nnet.ipv4.tcp_congestion_control = bbr\n'
TCP_ALGORITHM = Path('/proc/sys/net/ipv4/tcp_congestion_control')
TCP_AVAILABLE = Path('/proc/sys/net/ipv4/tcp_available_congestion_control')
SWAP_DIR = Path('/var/lib/sb-v52-swap')
SWAP_FILE = SWAP_DIR / 'swapfile'
SWAP_OLD = SWAP_DIR / 'swapfile.previous'
SWAP_STATE = SWAP_DIR / 'state.json'
FSTAB = Path('/etc/fstab')
PROC_SWAPS = Path('/proc/swaps')
MEMINFO = Path('/proc/meminfo')
SWAPPINESS = Path('/proc/sys/vm/swappiness')
SWAP_MARKER = '# sb-v52-managed-swap'
MIB = 1024 * 1024
LEGACY_PAGE = ('<!doctype html><html lang="en"><meta charset="utf-8">'
    '<meta name="viewport" content="width=device-width,initial-scale=1">'
    '<title>Personal site</title><body><main><h1>Welcome</h1>'
    '<p>This is a personal website.</p></main></body></html>\n')
API_PAGE = '''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="dark">
<title>API Gateway · Service reference</title>
<style>
:root { color-scheme: dark; font-family: system-ui, sans-serif; background: #10151b; color: #e6edf3; }
* { box-sizing: border-box; }
body { margin: 0; }
main { max-width: 940px; margin: auto; padding: 44px 24px 64px; }
header { display: flex; justify-content: space-between; align-items: center; gap: 16px; padding-bottom: 24px; border-bottom: 1px solid #2a3440; }
.brand { font-weight: 700; letter-spacing: -.03em; font-size: 21px; }
.brand span { color: #72dfbc; }
.badge { border: 1px solid #34424e; border-radius: 20px; padding: 6px 12px; font-size: 12px; color: #bccbd8; }
.eyebrow { font-size: 12px; letter-spacing: .14em; color: #72dfbc; margin-top: 48px; }
h1 { font-size: clamp(32px, 6vw, 48px); margin: 12px 0; letter-spacing: -.04em; }
.intro, .note { color: #aabac8; line-height: 1.7; max-width: 640px; }
.grid { display: grid; grid-template-columns: 1fr 1fr; gap: 20px; margin: 32px 0; }
section { border: 1px solid #2a3440; border-radius: 12px; padding: 24px; background: #151c24; min-width: 0; }
h2 { margin: 0 0 18px; font-size: 17px; }
h3 { margin: 24px 0 12px; font-size: 13px; color: #aabac8; }
code, pre { font-family: ui-monospace, SFMono-Regular, Consolas, monospace; font-size: 13px; }
pre { overflow-x: auto; line-height: 1.8; background: #0d1218; padding: 16px; border-radius: 8px; margin: 0; color: #d1e3ef; }
.method { color: #72dfbc; font-size: 12px; margin-right: 10px; font-weight: 700; }
a { color: #99c6ff; text-underline-offset: 4px; }
.note { font-size: 13px; }
footer { margin-top: 32px; font-size: 12px; color: #7f94a6; }
@media (max-width: 640px) { main { padding: 28px 18px 40px; } .grid { grid-template-columns: 1fr; } section { padding: 20px; } }
</style>
</head>
<body>
<main>
<header><div class="brand"><span>api</span> / gateway</div><span class="badge">Service reference</span></header>
<p class="eyebrow">HTTPS SERVICE</p>
<h1>Service health API</h1>
<p class="intro">Check HTTP availability with a JSON health endpoint. The request and response formats are documented below.</p>
<div class="grid">
<section aria-labelledby="endpoint-heading">
<h2 id="endpoint-heading">Health endpoint</h2>
<p><span class="method">GET</span><a href="/healthz"><code>/healthz</code></a></p>
<p class="note">Public endpoint returning HTTP 200 with an application/json response.</p>
<h3>Request</h3>
<pre><code>curl --fail https://&lt;your-domain&gt;/healthz</code></pre>
</section>
<section aria-labelledby="response-heading">
<h2 id="response-heading">Example response</h2>
<pre><code>{
  "status": "ok",
  "service": "api-gateway"
}</code></pre>
<p class="note">This endpoint reports HTTP availability. Application and upstream dependencies require their own checks.</p>
</section>
</div>
<footer>API Gateway · HTTPS · JSON</footer>
</main>
</body>
</html>
'''
MANAGED = [BASE, BIN, ENGINE.parent, CADDY, SERVICE, SYNC_UNIT, TIMER, WEB,
           Path('/usr/local/bin/sb-v52'), Path('/usr/local/bin/sb-sync-cert'), BBR_FILE]
SERVICES = ['caddy', 'sing-box', 'sb-v52-cert-sync.timer']


def log(message):
    print('[v' + VERSION + '] ' + message, flush=True)


def run(*args, check=True, capture=False, timeout=60, **kwargs):
    try:
        return subprocess.run([str(a) for a in args], check=check, timeout=timeout,
                              text=True, capture_output=capture, **kwargs)
    except subprocess.CalledProcessError as e:
        if e.stderr:
            print(e.stderr, end='', file=sys.stderr, flush=True)
        raise


def diagnostic_tail(text, lines=12):
    # Repository URLs can contain credentials; do not echo their user information.
    text = re.sub(r'(https?://)[^/\s@]+@', r'\1***@', text)
    return '\n'.join(text.splitlines()[-lines:])


def apt(action, *packages, lock_timeout=300, timeout=900):
    if APT_LOG_DIR.is_symlink():
        raise ValueError('拒绝写入符号链接日志目录：' + str(APT_LOG_DIR))
    APT_LOG_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(prefix=action + '-', suffix='.log', dir=APT_LOG_DIR)
    path = Path(name)
    started = time.monotonic()
    lock_deadline = started + lock_timeout
    deadline = started + timeout
    environment = dict(os.environ, LC_ALL='C')
    log(f'APT {action}，锁最多等待 {lock_timeout} 秒；日志：{path}')
    # APT owns its locks. Retry only a reported lock conflict, never remove locks
    # or stop unattended-upgrades. update's lists lock needs this separate retry.
    with os.fdopen(fd, 'w', encoding='utf-8') as output:
        while True:
            offset = output.tell()
            remaining = max(0, int(lock_deadline - time.monotonic()))
            command = ['apt-get', '-o', f'DPkg::Lock::Timeout={remaining}', action]
            if action == 'install':
                command.append('-y')
            command.extend(packages)
            try:
                result = run(*command, check=False, timeout=max(0.1, deadline - time.monotonic()),
                             stdout=output, stderr=subprocess.STDOUT, env=environment)
            except subprocess.TimeoutExpired as exc:
                output.flush()
                tail = diagnostic_tail(path.read_text(errors='replace'))
                raise ValueError(f'APT {action} 执行超时；日志：{path}\n{tail}') from exc
            output.flush()
            with path.open(encoding='utf-8', errors='replace') as report:
                report.seek(offset)
                text = report.read()
            if result.returncode == 0:
                return
            locked = ('/var/lib/apt/lists/lock' in text or '/var/lib/dpkg/lock' in text
                      or '/var/cache/apt/archives/lock' in text) and any(
                marker in text for marker in ('held by process', 'Resource temporarily unavailable',
                                               'is another process using it'))
            remaining = min(lock_deadline, deadline) - time.monotonic()
            if locked and remaining > 0:
                log(f'系统包管理器正在更新，等待锁释放（剩余 {int(remaining)} 秒）')
                time.sleep(min(5, remaining))
                continue
            reason = ('系统包管理器锁等待超时，请等待自动更新完成后重跑' if locked
                      else '软件源、网络或软件包处理失败；请根据下方原始错误排查')
            raise ValueError(f'APT {action} 失败，退出码 {result.returncode}：{reason}。'
                             f'日志：{path}\n{diagnostic_tail(text)}')


def resolve_addresses(hostname):
    # getaddrinfo has no portable per-call timeout. Bound both families in a child
    # process, without AI_ADDRCONFIG (which can hide a wrongly configured AAAA).
    source = '''import json, socket, sys
result = {'4': [], '6': [], 'errors': []}
for key, family in [('4', socket.AF_INET), ('6', socket.AF_INET6)]:
    try:
        result[key] = sorted({r[4][0] for r in socket.getaddrinfo(
            sys.argv[1], None, family, socket.SOCK_STREAM, 0, 0)})
    except socket.gaierror as exc:
        if exc.errno not in (socket.EAI_NONAME, getattr(socket, 'EAI_NODATA', socket.EAI_NONAME)):
            result['errors'].append(key + ': ' + str(exc))
print(json.dumps(result))
'''
    try:
        result = run(sys.executable, '-c', source, hostname, capture=True, timeout=15)
    except subprocess.TimeoutExpired as exc:
        raise ValueError('DNS 查询超过 15 秒，请检查本机 DNS 后重试；尚未修改部署') from exc
    data = json.loads(result.stdout)
    if data['errors']:
        raise ValueError('DNS 查询失败：' + '; '.join(data['errors']) + '；尚未修改部署')
    return {family: {str(ipaddress.ip_address(value)) for value in data[str(family)]}
            for family in (4, 6)}


def local_public_addresses():
    if not shutil.which('ip'):
        return None
    try:
        result = run('ip', '-j', 'address', 'show', check=False, capture=True, timeout=5)
        if result.returncode:
            return None
        return {str(ipaddress.ip_address(item['local']))
                for interface in json.loads(result.stdout)
                for item in interface.get('addr_info', [])
                if item.get('local') and ipaddress.ip_address(item['local']).is_global}
    except (ValueError, OSError, subprocess.TimeoutExpired):
        return None


def public_egress_address(family):
    # Discovery is best effort. An egress address alone is not proof of the
    # inbound address on NAT or machines with several routed addresses.
    source = '''import urllib.request, sys
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with opener.open(sys.argv[1], timeout=4) as response:
    print(response.read(128).decode('ascii').strip())
'''
    try:
        result = run(sys.executable, '-c', source, f'https://api{family}.ipify.org',
                     capture=True, check=False, timeout=5)
        address = ipaddress.ip_address(result.stdout.strip())
        if result.returncode == 0 and address.version == family and address.is_global:
            return str(address)
    except (ValueError, OSError, subprocess.TimeoutExpired):
        pass
    return None


def dns_precheck(hostname, expected_ips=()):
    records = resolve_addresses(hostname)
    log('DNS 预检：' + hostname + ' A=' + (', '.join(sorted(records[4])) or '无')
        + '；AAAA=' + (', '.join(sorted(records[6])) or '无'))
    if not records[4] and not records[6]:
        raise ValueError('域名没有可用的 A/AAAA 记录，请先解析到 VPS；尚未修改部署')
    explicit = {4: set(), 6: set()}
    for value in expected_ips:
        address = ipaddress.ip_address(value)
        if not address.is_global:
            raise ValueError('--expected-ip 需要可从公网访问的 IP 地址')
        explicit[address.version].add(str(address))
    local = local_public_addresses()
    for family, label in ((4, 'A'), (6, 'AAAA')):
        if not records[family]:
            continue
        known = explicit[family] or {value for value in (local or ())
                                      if ipaddress.ip_address(value).version == family}
        if known:
            mismatch = records[family] - known
            if mismatch:
                raise ValueError(f'{label} 记录与预期/本机公网地址不一致：'
                                 f'{", ".join(sorted(mismatch))}；预期：{", ".join(sorted(known))}。'
                                 '请修正解析、关闭 CDN 代理；特殊网络可用 --expected-ip 明确指定。'
                                 '尚未修改部署')
        else:
            egress = public_egress_address(family)
            if egress and records[family] == {egress}:
                log(f'{label} 与检测到的公网出口地址一致：{egress}')
            elif family == 6 and local is not None and not egress:
                raise ValueError('域名存在 AAAA 记录，但本机未发现公网 IPv6，且未取得 IPv6 出口地址。'
                                 '请修正/删除错误 AAAA；NAT IPv6 等特殊网络可用 --expected-ip 指定。'
                                 '尚未修改部署')
            else:
                log(f'警告：无法确认 {label} 是否指向本机（公网出口：{egress or "未取得"}）。'
                    'NAT/多 IP 可用 --expected-ip 指定预期地址；错误 AAAA 应修正或删除')
    log('DNS 预检结束；此检查不能证明公网 TCP 80/443 入站可达或 DNS 已全网生效')


def unit_exists(unit):
    result = run('systemctl', 'show', unit, '-p', 'LoadState', '--value',
                 check=False, capture=True)
    state = result.stdout.strip()
    if state == 'not-found':
        return False
    if result.returncode or state not in ('loaded', 'masked'):
        raise ValueError(f'无法确认服务 {unit} 的状态：{state}；'
                         + diagnostic_tail(result.stderr or 'systemctl show 失败'))
    return True


def failure_summary(exc):
    if isinstance(exc, subprocess.CalledProcessError):
        message = f'{Path(str(exc.cmd[0])).name} 退出码 {exc.returncode}'
        return message + ('\n' + diagnostic_tail(exc.stderr, 6) if exc.stderr else '')
    return str(exc) or type(exc).__name__


def rollback_after_failure(backup, original):
    log('部署操作失败，开始自动恢复')
    try:
        restore(backup)
    except BaseException as recovery:
        raise RuntimeError('原始错误：' + failure_summary(original) + '\n自动恢复失败：'
                           + failure_summary(recovery) + f'\n请保留备份并人工检查：{backup}') from recovery


def atomic(path, data, mode=0o600, group=None):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.' + path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data.encode() if isinstance(data, str) else data)
            out.flush()
            os.fsync(out.fileno())
        os.chmod(temporary, mode)
        if group is not None:
            os.chown(temporary, 0, group)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def jwrite(path, value, **kwargs):
    atomic(path, json.dumps(value, indent=2, ensure_ascii=False) + '\n', **kwargs)


def load(path):
    return json.loads(Path(path).read_text())


def status(unit, kind='is-active'):
    return run('systemctl', kind, unit, check=False, capture=True).returncode == 0


def system_preflight():
    if os.geteuid() != 0:
        raise ValueError('需要 root 权限')
    release = {}
    for line in Path('/etc/os-release').read_text().splitlines():
        if '=' in line:
            key, value = line.split('=', 1)
            release[key] = value.strip('"')
    if (release.get('ID'), release.get('VERSION_ID')) not in {
            ('debian', '12'), ('debian', '13'), ('ubuntu', '22.04'),
            ('ubuntu', '24.04'), ('ubuntu', '26.04')}:
        detected = release.get('PRETTY_NAME') or ' '.join(
            release.get(key, '未知') for key in ('ID', 'VERSION_ID'))
        raise ValueError(f'当前系统：{detected}。仅支持 Debian 12/13、Ubuntu 22.04/24.04/26.04')
    if not Path('/run/systemd/system').exists():
        raise ValueError('需要运行中的 systemd；不支持普通容器/非 systemd 环境')
    if platform.machine() not in ('x86_64', 'aarch64'):
        raise ValueError('仅支持 amd64 / arm64')


def preflight():
    system_preflight()
    for path in MANAGED:
        if path.is_symlink():
            raise ValueError(f'拒绝覆盖符号链接：{path}')
    for unit in ('caddy.service', 'sing-box.service'):
        fragment = run('systemctl', 'show', unit, '-p', 'FragmentPath', '--value',
                       capture=True).stdout.strip()
        if fragment and fragment not in (f'/etc/systemd/system/{unit}',
                f'/lib/systemd/system/{unit}', f'/usr/lib/systemd/system/{unit}'):
            raise ValueError(f'检测到非标准服务路径 {fragment}，请先人工检查')
        drops = run('systemctl', 'show', unit, '-p', 'DropInPaths', '--value',
                    capture=True).stdout.strip()
        if drops:
            raise ValueError(f'{unit} 存在自定义 override，请人工合并后再安装：{drops}')


def swap_size(value):
    match = re.fullmatch(r'([1-9][0-9]*)([MG])(?:I?B)?', value.strip().upper())
    if not match:
        raise ValueError('Swap 大小请输入整数及单位，例如 512M、1G、2GiB')
    size = int(match[1]) * MIB * (1024 if match[2] == 'G' else 1)
    if not 128 * MIB <= size <= 64 * 1024 * MIB:
        raise ValueError('Swap 大小范围为 128M—64G')
    return size


def memory_status():
    return {key: int(value.split()[0]) * 1024
            for key, value in (line.split(':', 1) for line in MEMINFO.read_text().splitlines())}


def active_swaps():
    result = {}
    for line in PROC_SWAPS.read_text().splitlines()[1:]:
        parts = line.split()
        if len(parts) != 5:
            raise ValueError('无法解析 /proc/swaps，停止 Swap 变更')
        name = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), parts[0])
        result[name] = dict(kind=parts[1], size=int(parts[2]) * 1024,
                            used=int(parts[3]) * 1024, priority=int(parts[4]))
    return result


def swap_identity(path, expected=None, partial=False):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != 0
            or stat.S_IMODE(info.st_mode) & 0o077):
        raise ValueError('Swap 文件必须是 root 独占的普通文件（0600、无硬链接）：' + str(path))
    actual = dict(device=info.st_dev, inode=info.st_ino, size=info.st_size)
    if expected and (actual['device'] != expected['device'] or actual['inode'] != expected['inode']
                     or (not partial and actual['size'] != expected['size'])):
        raise ValueError('Swap 文件已被替换或修改，不自动操作：' + str(path))
    return actual


def swap_guard():
    for path in (SWAP_DIR, *SWAP_DIR.parents, FSTAB):
        if path.is_symlink():
            raise ValueError('Swap 管理拒绝符号链接路径：' + str(path))
    if SWAP_DIR.exists():
        info = SWAP_DIR.stat()
        if (not SWAP_DIR.is_dir() or info.st_uid != 0 or stat.S_IMODE(info.st_mode) & 0o077):
            raise ValueError('Swap 管理目录必须由 root 独占（0700）：' + str(SWAP_DIR))
    if not FSTAB.is_file() or FSTAB.stat().st_uid != 0 or FSTAB.stat().st_nlink != 1:
        raise ValueError('需要 root 拥有的普通 /etc/fstab，未修改系统')


def swap_state():
    if not SWAP_STATE.exists():
        if SWAP_STATE.is_symlink():
            raise ValueError('Swap 状态文件是符号链接')
        return None
    swap_identity(SWAP_STATE)
    state = load(SWAP_STATE)
    if (state.get('format') != 1 or state.get('owner') != 'sb-v52-swap'
            or state.get('phase') not in ('ready', 'creating', 'resizing', 'removing')):
        raise ValueError('Swap 状态文件格式不匹配，未操作未知 Swap')
    for key in ('old', 'new', 'retired'):
        item = state.get(key)
        if item is not None and (not isinstance(item, dict) or set(item) != {'device', 'inode', 'size'}
                or any(not isinstance(item[k], int) or item[k] < 0 for k in item)):
            raise ValueError('Swap 文件归属记录不完整')
    if not isinstance(state.get('was_active'), bool):
        raise ValueError('Swap 原始运行状态缺失')
    required = 'new' if state['phase'] == 'ready' else 'old'
    if state['phase'] != 'creating' and state.get(required) is None:
        raise ValueError('Swap 状态缺少当前文件的归属记录')
    return state


def swap_fstab_text(enable):
    text = FSTAB.read_text()
    entry = f'{SWAP_FILE} none swap sw,nofail 0 0 {SWAP_MARKER}'
    lines, count = [], 0
    for line in text.splitlines(keepends=True):
        parts = line.split()
        if SWAP_MARKER in line or (parts and parts[0] == str(SWAP_FILE)):
            if line.strip() != entry:
                raise ValueError('fstab 中的 Swap 条目已由人工或其他工具管理，未覆盖')
            count += 1
        else:
            lines.append(line)
    if count > 1:
        raise ValueError('fstab 中存在重复的脚本 Swap 条目，请先人工检查')
    if bool(count) == enable:
        return text, text
    result = ''.join(lines)
    if enable:
        result += ('' if not result or result.endswith('\n') else '\n') + entry + '\n'
    return text, result


def swap_fstab(enable):
    before, after = swap_fstab_text(enable)
    if before != after:
        metadata = FSTAB.stat()
        if FSTAB.read_text() != before:
            raise ValueError('fstab 已被并发修改，请稍后重试')
        atomic(FSTAB, after, stat.S_IMODE(metadata.st_mode), group=metadata.st_gid)
        run('systemctl', 'daemon-reload', capture=True)


def swap_memory_check(path):
    item = active_swaps().get(str(path))
    if item is not None:
        available = memory_status().get('MemAvailable', 0)
        required = item['used'] + 128 * MIB
        if available < required:
            raise ValueError(f'可用内存不足以安全停用 Swap：需要已用量加 128MiB 余量，'
                             f'当前可用 {available // MIB}MiB，需要 {required // MIB}MiB；本次未强制停用')


def swap_off(path):
    if str(path) not in active_swaps():
        return
    swap_memory_check(path)
    run('swapoff', '--', path, capture=True, timeout=120)
    if str(path) in active_swaps():
        raise ValueError('swapoff 后仍处于活动状态，保留文件：' + str(path))


def swap_on(path):
    if str(path) not in active_swaps():
        run('swapon', '--', path, capture=True)
    if str(path) not in active_swaps():
        raise ValueError('swapon 后未检测到活动 Swap，保留状态供恢复')


def swap_remove_file(path, identity, partial=False):
    if path.exists() or path.is_symlink():
        swap_identity(path, identity, partial=partial)
        if str(path) in active_swaps():
            raise ValueError('拒绝删除仍在使用的 Swap：' + str(path))
        path.unlink()


def swap_recover():
    state = swap_state()
    if state is None:
        log('没有待恢复的脚本 Swap 操作')
        return
    phase = state['phase']
    if phase == 'ready':
        swap_identity(SWAP_FILE, state['new'])
        swap_fstab(True)
        swap_on(SWAP_FILE)
        if state.get('retired'):
            swap_remove_file(SWAP_OLD, state['retired'])
            state.pop('retired')
            jwrite(SWAP_STATE, state)
        return
    if phase == 'creating':
        if state.get('new') and (SWAP_FILE.exists() or SWAP_FILE.is_symlink()):
            swap_identity(SWAP_FILE, state['new'], partial=True)
            swap_off(SWAP_FILE)
        elif not state.get('new') and (SWAP_FILE.exists() or SWAP_FILE.is_symlink()):
            raise ValueError('发现无法确认归属的未完成 Swap 文件，请人工检查')
        elif str(SWAP_FILE) in active_swaps():
            raise ValueError('未完成的 Swap 文件缺失但仍活动，请人工检查')
        swap_fstab(False)
        if state.get('new'):
            swap_remove_file(SWAP_FILE, state['new'], partial=True)
        SWAP_STATE.unlink()
        log('已撤销未完成的 Swap 创建')
        return
    if SWAP_OLD.exists() or SWAP_OLD.is_symlink():
        swap_identity(SWAP_OLD, state['old'])
        if state.get('new') and (SWAP_FILE.exists() or SWAP_FILE.is_symlink()):
            swap_identity(SWAP_FILE, state['new'], partial=True)
            swap_off(SWAP_FILE)
            swap_remove_file(SWAP_FILE, state['new'], partial=True)
        elif not state.get('new') and (SWAP_FILE.exists() or SWAP_FILE.is_symlink()):
            raise ValueError('发现无法确认归属的替换 Swap 文件，请人工检查')
        elif str(SWAP_FILE) in active_swaps():
            raise ValueError('替换 Swap 文件缺失但仍活动，请人工检查')
        os.replace(SWAP_OLD, SWAP_FILE)
    elif phase == 'removing' and not SWAP_FILE.exists():
        if str(SWAP_FILE) in active_swaps():
            raise ValueError('Swap 文件缺失但仍活动，请人工检查')
        swap_fstab(False)
        SWAP_STATE.unlink()
        log('已完成中断的 Swap 删除')
        return
    swap_identity(SWAP_FILE, state['old'])
    swap_fstab(True)
    if state['was_active']:
        swap_on(SWAP_FILE)
    state.update(phase='ready', new=state['old'], old=None)
    jwrite(SWAP_STATE, state)
    log('已恢复原 Swap 文件、大小和持久化设置')


def swap_status():
    memory = memory_status()
    log(f'物理内存 {memory.get("MemTotal", 0) // MIB}MiB；'
        f'可用 {memory.get("MemAvailable", 0) // MIB}MiB；'
        f'swappiness={SWAPPINESS.read_text().strip()}（本功能不修改此值）')
    entries = active_swaps()
    for name, item in entries.items():
        owner = '脚本路径' if name == str(SWAP_FILE) else '系统/其他工具'
        log(f'{name}：{item["size"] // MIB}MiB，已用 {item["used"] // MIB}MiB，'
            f'优先级 {item["priority"]}，{owner}')
    if not entries:
        log('当前没有活动 Swap')
    state = swap_state()
    if state:
        log('脚本 Swap 状态：' + state['phase'])
        if state['phase'] == 'ready':
            try:
                swap_identity(SWAP_FILE, state['new'])
                before, after = swap_fstab_text(True)
                log(f'脚本文件 {state["new"]["size"] // MIB}MiB；'
                    + ('已配置开机启用' if before == after else '未配置开机启用'))
            except (OSError, ValueError) as exc:
                log('脚本 Swap 文件/持久化配置需人工检查：' + str(exc))
        if state['phase'] != 'ready' or state.get('retired'):
            log('存在未完成操作；请运行 swap recover 后再修改')
        elif str(SWAP_FILE) not in entries:
            log('脚本 Swap 当前未启用；可用 swap recover 检查，或删除后重新创建')
    else:
        log('尚未创建由本脚本管理的 Swap；已有系统 Swap 保持原样')


def swap_allocate(size, state):
    fd = os.open(SWAP_FILE, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(fd)
    identity = swap_identity(SWAP_FILE)
    identity['size'] = size
    state['new'] = identity
    jwrite(SWAP_STATE, state)
    # Write actual blocks: sparse files and generic fallocate are not portable
    # swap files. Keep the previous inactive file until replacement is working.
    run('dd', 'if=/dev/zero', f'of={SWAP_FILE}', 'bs=1M', f'count={size // MIB}',
        'status=none', 'conv=fsync', capture=True, timeout=1800)
    swap_identity(SWAP_FILE, identity)
    run('mkswap', '-L', 'sb-v52-swap', '--', SWAP_FILE, capture=True)
    swap_on(SWAP_FILE)


def swap_manage(args):
    system_preflight()
    action = args.swap_action
    if action is None:
        swap_status()
        log('Swap 管理：1) 查看  2) 增加  3) 调整大小  4) 删除  5) 恢复中断操作  0) 退出')
        choice = prompt('选择操作', '0')
        action = {'0': 'exit', '1': 'status', '2': 'add', '3': 'resize',
                  '4': 'remove', '5': 'recover'}.get(choice)
        if action is None:
            raise ValueError('请选择 0—5')
    if action == 'exit':
        return
    if action == 'status':
        swap_status()
        return
    for command in ('dd', 'mkswap', 'swapon', 'swapoff', 'findmnt', 'systemctl'):
        if not shutil.which(command):
            raise ValueError('缺少命令 ' + command + '；请先安装 util-linux/coreutils，不自动安装依赖')
    swap_guard()
    state = swap_state()
    if action == 'recover':
        if args.yes or yes('恢复/清理本脚本未完成的 Swap 操作', False):
            swap_recover()
        return
    if state and (state['phase'] != 'ready' or state.get('retired')):
        raise ValueError('Swap 存在未完成操作，请先执行 swap recover')
    if action == 'add' and (state or SWAP_FILE.exists() or SWAP_FILE.is_symlink()
                            or SWAP_OLD.exists() or SWAP_OLD.is_symlink()):
        raise ValueError('已存在脚本 Swap 或未知同名文件；请用 resize，未覆盖现有文件')
    if action == 'add' and SWAP_MARKER in FSTAB.read_text():
        raise ValueError('fstab 有脚本 Swap 条目但归属状态缺失，请先人工检查')
    if action != 'add':
        if state is None:
            raise ValueError('没有本脚本管理的 Swap；不修改系统或其他工具创建的 Swap')
        swap_identity(SWAP_FILE, state['new'])
        if SWAP_OLD.exists() or SWAP_OLD.is_symlink():
            raise ValueError('发现未知旧 Swap 文件，请先人工检查')
    swap_fstab_text(action != 'remove')
    size = None
    if action in ('add', 'resize'):
        size = swap_size(args.size or prompt('Swap 大小（例如 512M、1G）', '1G'))
        if action == 'resize' and state['new']['size'] == size:
            log('Swap 大小未改变；保留现状')
            return
        filesystem = run('findmnt', '-n', '-o', 'FSTYPE', '--target', SWAP_DIR.parent,
                         capture=True).stdout.strip()
        if filesystem not in ('ext4', 'xfs'):
            raise ValueError('Swap 文件目前仅支持 ext4/XFS；不自动配置 Btrfs、网络盘或加密文件系统')
        free = shutil.disk_usage(SWAP_DIR.parent).free
        if free < size + 512 * MIB:
            raise ValueError('磁盘空间不足：新 Swap 文件之外至少保留 512MiB，未修改现有 Swap')
    if action != 'add':
        swap_memory_check(SWAP_FILE)
    log(f'将执行 Swap {action}' + (f'，大小 {size // MIB}MiB' if size else '')
        + '；其他 Swap、swappiness 和节点服务保持原样')
    if not args.yes and not yes('确认执行', False):
        log('已取消 Swap 操作')
        return
    SWAP_DIR.mkdir(mode=0o700, exist_ok=True)
    journal = dict(format=1, owner='sb-v52-swap', phase={'add': 'creating', 'resize': 'resizing',
                   'remove': 'removing'}[action], old=state['new'] if state else None,
                   new=None, was_active=str(SWAP_FILE) in active_swaps())
    jwrite(SWAP_STATE, journal)
    try:
        if action != 'add':
            swap_off(SWAP_FILE)
        if action == 'remove':
            swap_fstab(False)
            swap_remove_file(SWAP_FILE, journal['old'])
            SWAP_STATE.unlink()
            log('已删除本脚本创建的 Swap；原有系统 Swap 保留')
            return
        if action == 'resize':
            os.replace(SWAP_FILE, SWAP_OLD)
        swap_allocate(size, journal)
        swap_fstab(True)
        ready = dict(journal, phase='ready', old=None)
        if action == 'resize':
            ready['retired'] = journal['old']
        jwrite(SWAP_STATE, ready)
        swap_recover()
        log('Swap 已在线生效并设置开机启用；无需重启')
    except BaseException as exc:
        try:
            swap_recover()
        except BaseException as recovery:
            raise RuntimeError('Swap 操作失败：' + failure_summary(exc) + '\n恢复未完成：'
                               + failure_summary(recovery) + '\n文件已保留，请运行 swap recover') from recovery
        raise


def prompt(label, default='', secret=False):
    # No shell evaluation of any answer.
    # A terminal is not seekable: do not use text update mode ('r+').
    try:
        with open('/dev/tty', 'r', encoding='utf-8') as tty_in, open('/dev/tty', 'w', encoding='utf-8') as tty_out:
            tty_out.write(f'{label} [{default}]: ')
            tty_out.flush()
            value = tty_in.readline()
    except OSError as exc:
        raise ValueError('需要可用的交互终端，请在交互 SSH 会话中运行脚本') from exc
    if not value:
        raise ValueError('交互输入中断')
    return value.strip() or default


def yes(label, default=False):
    value = prompt(label + ' (y/n)', 'y' if default else 'n').lower()
    if value not in ('y', 'n'):
        raise ValueError('请输入 y 或 n')
    return value == 'y'


def select_protocols(s):
    modes = {'1': (True, True), '2': (True, False), '3': (False, True)}
    current = (s.get('reality', True), s['hy2'])
    default = next((key for key, value in modes.items() if value == current), '1')
    log('部署方式：1) Reality + HY2  2) 仅 Reality  3) 仅 HY2')
    choice = prompt('选择部署方式', default)
    if choice not in modes:
        raise ValueError('部署方式请输入 1、2 或 3')
    s['reality'], s['hy2'] = modes[choice]
    s['bbr'] = False
    if s['reality']:
        log('BBR 使用系统 TCP 拥塞控制，影响本机新建 TCP 连接，效果取决于线路')
        s['bbr'] = yes('启用系统 BBR 优化', 'bbr_previous' in s)
    elif 'bbr_previous' in s:
        log('本次仅启用 HY2，将恢复此前由本脚本管理的 TCP BBR 设置')


def tcp_algorithm():
    value = TCP_ALGORITHM.read_text().strip()
    if not re.fullmatch(r'[A-Za-z0-9_]{1,64}', value):
        raise ValueError('无法识别当前 TCP 拥塞算法')
    return value


def set_tcp_algorithm(value):
    if not re.fullmatch(r'[A-Za-z0-9_]{1,64}', value):
        raise ValueError('TCP 拥塞算法值无效')
    TCP_ALGORITHM.write_text(value + '\n')
    if tcp_algorithm() != value:
        raise ValueError('TCP 拥塞算法写入后校验失败')


def configure_bbr(s):
    managed = 'bbr_previous' in s
    if not s.get('bbr', False) and not managed:
        return
    if BBR_FILE.is_symlink() or (BBR_FILE.exists() and BBR_FILE.read_text() != BBR_CONFIG):
        raise ValueError(f'BBR 文件已由其他工具修改，请先人工检查：{BBR_FILE}')
    if s['bbr']:
        available = TCP_AVAILABLE.read_text().split()
        if 'bbr' not in available and shutil.which('modprobe'):
            run('modprobe', 'tcp_bbr', check=False, capture=True)
            available = TCP_AVAILABLE.read_text().split()
        if 'bbr' not in available:
            if managed:
                raise ValueError('当前内核已无法提供此前启用的 BBR，请先人工检查')
            log('当前内核未提供可用 BBR，跳过该可选优化，继续部署所选协议')
            s['bbr'] = False
            return
        if not managed:
            if BBR_FILE.exists():
                raise ValueError('发现 BBR 配置但缺少原值记录，请先人工检查')
            s['bbr_previous'] = tcp_algorithm()
            # Persist the original value before any system setting changes.
            jwrite(STATE, s)
        atomic(BBR_FILE, BBR_CONFIG, 0o644)
        set_tcp_algorithm('bbr')
        log('系统 BBR 已启用，原 TCP 拥塞算法为 ' + s['bbr_previous'])
        return
    if tcp_algorithm() == 'bbr':
        set_tcp_algorithm(s['bbr_previous'])
        log('已恢复原 TCP 拥塞算法 ' + s['bbr_previous'])
    else:
        log('当前 TCP 拥塞算法已被人工更改，保留当前值')
    remove(BBR_FILE)
    s.pop('bbr_previous')


def domain(value):
    value = value.lower().rstrip('.')
    if len(value) > 253 or '.' not in value:
        raise ValueError('需要完整域名')
    for part in value.split('.'):
        if not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', part):
            raise ValueError(f'非法域名：{value}')
    return value


def port(value):
    value = int(value)
    if not 1024 <= value <= 65535:
        raise ValueError('代理端口必须在 1024—65535 之间')
    return value


def migrate():
    if STATE.exists():
        return load(STATE)
    if not (BASE / 'config.json').exists():
        return None
    cfg = load(BASE / 'config.json')
    bytag = {i.get('tag'): i for i in cfg.get('inbounds', [])}
    required = {'vless-reality-in', 'hy2-in', 'vless-h2-in', 'vless-grpc-in'}
    if not required <= bytag.keys() or not (BASE / 'domain.txt').exists():
        raise ValueError('检测到未知 Sing-Box 配置。请人工迁移，避免覆盖其他部署')
    r, h, h2, g = (bytag[t] for t in
                    ('vless-reality-in', 'hy2-in', 'vless-h2-in', 'vless-grpc-in'))
    info = (BASE / 'node_info.txt').read_text() if (BASE / 'node_info.txt').exists() else ''
    public = re.search(r'(?:Reality 公钥:\s*|[?&]pbk=)([A-Za-z0-9_-]+)', info)
    if public is None:
        raise ValueError('旧配置缺少 Reality 公钥，不能安全保留密钥；请恢复旧 node_info.txt')
    endpoint = next((urllib.parse.urlsplit(line.strip()).hostname
        for line in info.splitlines() if line.strip().startswith('vless://')
        and 'security=reality' in line), None)
    return dict(domain=(BASE / 'domain.txt').read_text().strip(),
                address=endpoint or BASE.joinpath('domain.txt').read_text().strip(),
                reality_port=r['listen_port'], hy2_port=h['listen_port'],
                reality_sni=r['tls']['reality']['handshake']['server'],
                reality_uuid=r['users'][0]['uuid'],
                reality_private=r['tls']['reality']['private_key'],
                reality_public=public.group(1),
                short_id=r['tls']['reality']['short_id'][0],
                hy2_password=h['users'][0]['password'],
                h2_uuid=h2['users'][0]['uuid'], grpc_uuid=g['users'][0]['uuid'],
                h2_path=h2['transport']['path'], grpc_service=g['transport']['service_name'],
                h2_port=h2['listen_port'], grpc_port=g['listen_port'],
                h2=False, grpc=False, hy2=True, sb_version=DEFAULT_SB)


def validate_state(s):
    s.setdefault('reality', True)
    s.setdefault('bbr', False)
    s.setdefault('api_site', False)
    for key in ('reality', 'hy2', 'h2', 'grpc', 'bbr', 'api_site'):
        if not isinstance(s[key], bool):
            raise ValueError('协议及 BBR 开关必须为布尔值')
    if not any(s[key] for key in ('reality', 'hy2', 'h2', 'grpc')):
        raise ValueError('至少启用一种代理协议')
    if s['bbr'] and not s['reality']:
        raise ValueError('请在启用 Reality 时选择 BBR')
    if 'bbr_previous' in s and not re.fullmatch(r'[A-Za-z0-9_]{1,64}', s['bbr_previous']):
        raise ValueError('BBR 原始算法记录无效')
    for key in ('domain', 'reality_sni'):
        s[key] = domain(s[key])
    try:
        ipaddress.ip_address(s['address'])
    except ValueError:
        s['address'] = domain(s['address'])
    for key in ('reality_port', 'hy2_port', 'h2_port', 'grpc_port'):
        s[key] = port(s[key])
    # Separate TCP/UDP may technically share a number, but this deployment keeps them separate.
    active = []
    if s['reality']:
        active.append(s['reality_port'])
    if s['hy2']:
        active.append(s['hy2_port'])
    if s['h2']:
        active.append(s['h2_port'])
    if s['grpc']:
        active.append(s['grpc_port'])
    if len(active) != len(set(active)):
        raise ValueError('启用的代理端口不能重复')
    for key in ('reality_uuid', 'h2_uuid', 'grpc_uuid'):
        uuid.UUID(s[key])
    for key in ('reality_private', 'reality_public'):
        if not re.fullmatch(r'[A-Za-z0-9_-]{43}', s[key]):
            raise ValueError('Reality 密钥格式不正确')
    if not re.fullmatch(r'(?:[0-9a-fA-F]{2}){1,8}', s['short_id']):
        raise ValueError('Reality short ID 格式不正确')
    if not s['hy2_password'] or len(s['hy2_password']) > 256:
        raise ValueError('HY2 密码为空或过长')
    if not re.fullmatch(r'/[A-Za-z0-9/_-]+', s['h2_path']):
        raise ValueError('H2 路径只接受字母、数字、/、_、-')
    if s['api_site'] and s['h2'] and s['h2_path'] == '/healthz':
        raise ValueError('/healthz 已用于网站健康接口，请为 H2 选择其他路径')
    if not re.fullmatch(r'[A-Za-z0-9_-]+', s['grpc_service']):
        raise ValueError('gRPC 服务名只接受字母、数字、_、-')
    if s['h2_path'] == '/' + s['grpc_service'] or s['h2_path'].startswith('/' + s['grpc_service'] + '/'):
        raise ValueError('H2 路径与 gRPC 服务名冲突')


def download(version, dest):
    if not re.fullmatch(r'1\.14\.[0-9]+', version):
        raise ValueError('此版本脚本只接受稳定 1.14.x；跨版本升级需重新审核配置')
    arch = {'x86_64': 'amd64', 'aarch64': 'arm64'}[platform.machine()]
    name = f'sing-box-{version}-linux-{arch}.tar.gz'
    digest = PINNED[arch] if version == DEFAULT_SB else None
    if digest is None:
        metadata = run('curl', '--proto', '=https', '--tlsv1.2', '-fsSL',
            '--retry', '2', '--connect-timeout', '15', '--max-time', '45',
            f'https://api.github.com/repos/SagerNet/sing-box/releases/tags/v{version}',
            capture=True, timeout=150)
        release = json.loads(metadata.stdout)
        if release.get('prerelease') or release.get('draft'):
            raise ValueError('拒绝预发布版本')
        asset = next((a for a in release['assets'] if a['name'] == name), {})
        value = asset.get('digest', '') or ''
        if not re.fullmatch(r'sha256:[0-9a-f]{64}', value):
            raise ValueError('官方资产没有 SHA256 digest，拒绝下载')
        digest = value.split(':')[1]
    archive = dest.parent / name
    log(f'下载并验证固定版本 Sing-Box {version} ({arch})')
    run('curl', '--proto', '=https', '--tlsv1.2', '-fL', '--retry', '2',
        '--connect-timeout', '15', '--max-time', '180', '-o', archive,
        f'https://github.com/SagerNet/sing-box/releases/download/v{version}/{name}', timeout=600)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError('SHA256 不匹配，拒绝执行下载文件')
    # Extract only the expected regular executable, never extract archive paths.
    with tarfile.open(archive, 'r:gz') as tar:
        member = tar.getmember(f'sing-box-{version}-linux-{arch}/sing-box')
        if not member.isfile() or not 0 < member.size < 200_000_000:
            raise ValueError('归档中的程序不是有效普通文件')
        with tar.extractfile(member) as src, dest.open('wb') as out:
            shutil.copyfileobj(src, out)
    dest.chmod(0o755)
    result = run(dest, 'version', capture=True).stdout
    if f'sing-box version {version}\n' not in result:
        raise ValueError('程序版本与下载版本不一致')


def configs(s):
    reality = dict(type='vless', tag='vless-reality-in', listen='::',
        listen_port=s['reality_port'], users=[dict(uuid=s['reality_uuid'], flow='xtls-rprx-vision')],
        tls=dict(enabled=True, server_name=s['reality_sni'], reality=dict(enabled=True,
            handshake=dict(server=s['reality_sni'], server_port=443),
            private_key=s['reality_private'], short_id=[s['short_id']])))
    inbounds = []
    if s.get('reality', True):
        inbounds.append(reality)
    if s['hy2']:
        inbounds.append(dict(type='hysteria2', tag='hy2-in', listen='::',
            listen_port=s['hy2_port'], users=[dict(password=s['hy2_password'])],
            tls=dict(enabled=True, server_name=s['domain'],
                certificate_path=str(BASE / 'cert/current/server.crt'),
                key_path=str(BASE / 'cert/current/server.key'))))
    caddy = f"{s['domain']} {{\n    root * {WEB}\n    file_server\n"
    if s.get('api_site', False):
        caddy += ('    header /healthz Content-Type application/json\n'
                  '    respond /healthz `{"status":"ok","service":"api-gateway"}` 200\n')
    if s['h2']:
        inbounds.append(dict(type='vless', tag='vless-h2-in', listen='127.0.0.1',
            listen_port=s['h2_port'], users=[dict(uuid=s['h2_uuid'])],
            transport=dict(type='http', host=[s['domain']], path=s['h2_path'])))
        caddy += f"    reverse_proxy {s['h2_path']} http://127.0.0.1:{s['h2_port']} {{\n        flush_interval -1\n    }}\n"
    if s['grpc']:
        inbounds.append(dict(type='vless', tag='vless-grpc-in', listen='127.0.0.1',
            listen_port=s['grpc_port'], users=[dict(uuid=s['grpc_uuid'])],
            transport=dict(type='grpc', service_name=s['grpc_service'])))
        caddy += f"    @grpc {{\n        path /{s['grpc_service']}/*\n        header Content-Type application/grpc*\n    }}\n    reverse_proxy @grpc h2c://127.0.0.1:{s['grpc_port']}\n"
    caddy += '}\n'
    cfg = dict(log=dict(level='warn', timestamp=True), inbounds=inbounds,
               outbounds=[dict(type='direct', tag='direct')])
    return cfg, '# Managed by sb-v52\n' + caddy


def cert_valid(crt, key, hostname, seconds=86400):
    try:
        context = ssl.create_default_context()
        context.load_cert_chain(str(crt), str(key))  # verify pair and PEM parsing
        run('openssl', 'x509', '-in', crt, '-noout', '-checkhost', hostname, capture=True)
        run('openssl', 'x509', '-in', crt, '-noout', '-checkend', str(seconds), capture=True)
        # Use system trust store; no self-signed fallback.
        run('openssl', 'verify', '-purpose', 'sslserver', '-verify_hostname', hostname,
            '-CApath', '/etc/ssl/certs', '-untrusted', crt, crt, capture=True)
        return True
    except (ValueError, OSError, ssl.SSLError, subprocess.SubprocessError):
        return False


def find_cert(hostname):
    root = Path('/var/lib/caddy/.local/share/caddy/certificates')
    candidates = sorted(root.glob(f'*/{hostname}/{hostname}.crt'),
                        key=lambda p: p.stat().st_mtime, reverse=True)
    for crt in candidates:
        key = crt.with_suffix('.key')
        if key.exists() and cert_valid(crt, key, hostname):
            return crt, key
    raise ValueError('未找到有效的受信任 Caddy 证书；检查 DNS、80/443、防火墙和 Caddy 日志')



def prepare_web():
    # The process umask is 077: mkdir(mode=...) alone cannot grant access.
    parent = WEB.parent
    if parent.is_symlink() or (parent.exists() and not parent.is_dir()):
        raise ValueError('网站父目录必须是普通目录：' + str(parent))
    parent.mkdir(parents=True, exist_ok=True)
    # Add traversal only to an existing shared parent; preserve other mode bits.
    parent.chmod((parent.stat().st_mode & 0o7777) | 0o111)
    WEB.mkdir(parents=True, exist_ok=True)
    WEB.chmod(0o755)


def write_web_page():
    page = WEB / 'index.html'
    if page.is_symlink() or (page.exists() and
            (not page.is_file() or page.read_text(encoding='utf-8', errors='replace') not in (LEGACY_PAGE, API_PAGE))):
        log('保留已由用户修改的网站首页')
        return
    atomic(page, API_PAGE, 0o644)


def publish_cert(s):
    crt, key = find_cert(s['domain'])
    # Stage and revalidate a stable pair in case Caddy renewed during the copy.
    gid = pwd.getpwnam('sing-box').pw_gid
    BASE.mkdir(parents=True, exist_ok=True)
    os.chown(BASE, 0, gid)
    BASE.chmod(0o750)
    root = BASE / 'cert'
    root.mkdir(parents=True, exist_ok=True)
    os.chown(root, 0, gid)
    root.chmod(0o750)
    with tempfile.TemporaryDirectory(prefix='.cert-', dir=root) as tmp:
        tmp = Path(tmp)
        a, b = tmp / 'server.crt', tmp / 'server.key'
        shutil.copyfile(crt, a)
        shutil.copyfile(key, b)
        if not cert_valid(a, b, s['domain']):
            raise ValueError('证书复制期间发生变化，等待下次重试')
        current = root / 'current'
        old = os.readlink(current) if current.is_symlink() else None
        if current.exists() and not current.is_symlink():
            raise ValueError('cert/current 不是受管理的符号链接')
        if old and a.read_bytes() == (current / 'server.crt').read_bytes() and b.read_bytes() == (current / 'server.key').read_bytes():
            return False, old
        ident = 'pair-' + secrets.token_hex(8)
        target = root / ident
        target.mkdir(mode=0o750)
        os.chown(target, 0, gid)
        target.chmod(0o750)
        atomic(target / 'server.crt', a.read_bytes(), 0o640, gid)
        atomic(target / 'server.key', b.read_bytes(), 0o640, gid)
        link = root / ('.link-' + secrets.token_hex(8))
        link.symlink_to(ident)
        os.replace(link, current)
        return True, old


def revert_cert(old):
    current = BASE / 'cert/current'
    link = current.parent / ('.rollback-' + secrets.token_hex(8))
    if old:
        link.symlink_to(old)
        os.replace(link, current)
    elif current.is_symlink():
        current.unlink()


def snapshot():
    BACKUPS.mkdir(parents=True, exist_ok=True, mode=0o700)
    BACKUPS.chmod(0o700)
    target = BACKUPS / (time.strftime('%Y%m%d-%H%M%S') + '-' + secrets.token_hex(3))
    target.mkdir(mode=0o700)
    manifest = {'format': 1, 'paths': [], 'services': {},
                'tcp_congestion_control': tcp_algorithm()}
    if WEB.parent.is_dir() and not WEB.parent.is_symlink():
        manifest['web_parent_mode'] = WEB.parent.stat().st_mode & 0o7777
    for index, path in enumerate(MANAGED):
        exists = path.exists() or path.is_symlink()
        entry = dict(path=str(path), exists=exists, item=str(index))
        if exists:
            if path.is_dir():
                run('cp', '-a', '--', path, target / str(index))
            else:
                run('cp', '-a', '--', path, target / str(index))
        manifest['paths'].append(entry)
    for unit in SERVICES:
        manifest['services'][unit] = dict(active=status(unit), enabled=status(unit, 'is-enabled'))
    jwrite(target / 'manifest.json', manifest)
    log(f'已备份：{target}')
    return target


def remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    elif path.exists() or path.is_symlink():
        path.unlink()


def restore(target):
    target = Path(target).resolve()
    if target.parent != BACKUPS.resolve() or not (target / 'manifest.json').is_file():
        raise ValueError('只能恢复 /var/backups/sb-v52/ 下的完整备份目录')
    manifest = load(target / 'manifest.json')
    paths = [e['path'] for e in manifest['paths']]
    expected = [str(p) for p in MANAGED]
    if manifest.get('format') != 1 or paths not in (expected, expected[:-1]):
        raise ValueError('备份清单格式不匹配')
    for index, entry in enumerate(manifest['paths']):
        if entry['item'] != str(index):
            raise ValueError('备份条目编号无效')
        src = target / entry['item']
        if entry['exists'] and not (src.exists() or src.is_symlink()):
            raise ValueError('备份内容缺失：' + entry['path'])
    algorithm = manifest.get('tcp_congestion_control')
    legacy_bbr = paths == expected[:-1] and BBR_FILE.exists()
    if legacy_bbr:
        if BBR_FILE.is_symlink() or BBR_FILE.read_text() != BBR_CONFIG or not STATE.exists():
            raise ValueError('恢复旧备份前需要人工检查现有 BBR 配置')
        algorithm = load(STATE).get('bbr_previous')
        if not algorithm:
            raise ValueError('恢复旧备份前需要确认 BBR 原始设置')
    if algorithm is not None and not re.fullmatch(r'[A-Za-z0-9_]{1,64}', algorithm):
        raise ValueError('备份中的 TCP 拥塞算法无效')
    for unit in ('sb-v52-cert-sync.timer', 'sb-v52-cert-sync.service', 'sing-box', 'caddy'):
        if unit_exists(unit):
            # Missing units are normal on a fresh VPS. A real stop failure must
            # abort before deleting files, rather than being hidden as noise.
            run('systemctl', 'stop', unit, capture=True)
    for entry in manifest['paths']:
        path = Path(entry['path'])
        remove(path)
        if entry['exists']:
            path.parent.mkdir(parents=True, exist_ok=True)
            src = target / entry['item']
            if src.is_dir():
                run('cp', '-a', '--', src, path)
            else:
                run('cp', '-a', '--', src, path)
    if legacy_bbr:
        remove(BBR_FILE)
    if algorithm is not None and tcp_algorithm() != algorithm:
        set_tcp_algorithm(algorithm)
    # Optional metadata keeps existing v5.2 backups compatible.
    if 'web_parent_mode' in manifest and WEB.parent.is_dir() and not WEB.parent.is_symlink():
        WEB.parent.chmod(manifest['web_parent_mode'])
    run('systemctl', 'daemon-reload', capture=True)
    for unit, original in manifest['services'].items():
        # Files are restored; disabled or missing pre-install services stay disabled.
        if not unit_exists(unit):
            if original['active'] or original['enabled']:
                raise ValueError(f'恢复失败：原服务 {unit} 缺失；请检查备份 {target}')
            continue
        if status(unit, 'is-enabled') != original['enabled']:
            run('systemctl', 'enable' if original['enabled'] else 'disable', unit, capture=True)
        if original['active']:
            run('systemctl', 'start', unit, capture=True)
        if (status(unit) != original['active']
                or status(unit, 'is-enabled') != original['enabled']):
            raise ValueError(f'恢复失败：{unit} 未恢复原启用/运行状态；请检查备份 {target}')
    log('已恢复文件和原服务启用/运行状态。APT 已安装的 Caddy 等包及新建账户保留，重跑可直接复用')


def ensure_user():
    try:
        account = pwd.getpwnam('sing-box')
        if account.pw_uid == 0 or account.pw_shell not in ('/usr/sbin/nologin', '/sbin/nologin', '/bin/false'):
            raise ValueError('已有 sing-box 账户不适合运行服务，请人工检查')
    except KeyError:
        run('useradd', '--system', '--user-group', '--no-create-home',
            '--home-dir', '/nonexistent', '--shell', '/usr/sbin/nologin', 'sing-box')
    return pwd.getpwnam('sing-box').pw_gid


def write_units():
    atomic(SERVICE, '''[Unit]
Description=sing-box (sb-v52)
After=network-online.target nss-lookup.target
Wants=network-online.target
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
User=sing-box
Group=sing-box
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=65536
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
''', 0o644)
    atomic(SYNC_UNIT, '''[Unit]
Description=Validate and sync Caddy certificate for Sing-Box
After=caddy.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sb-v52 sync-cert
UMask=0077
''', 0o644)
    atomic(TIMER, '''[Unit]
Description=Periodic Sing-Box certificate synchronization

[Timer]
OnBootSec=5min
OnUnitActiveSec=30min
RandomizedDelaySec=60
Persistent=true

[Install]
WantedBy=timers.target
''', 0o644)


def write_runtime():
    atomic(ENGINE, Path(__file__).read_bytes(), 0o700)
    for path, suffix in [(Path('/usr/local/bin/sb-v52'), '"$@"'),
                         (Path('/usr/local/bin/sb-sync-cert'), 'sync-cert')]:
        atomic(path, '#!/bin/sh\nexec /usr/bin/python3 /usr/local/lib/sb-v52/manager.py ' + suffix + '\n', 0o700)


def links(s):
    def url(scheme, credential, host, p, query, label):
        if ':' in host:
            host = '[' + host + ']'
        return (f'{scheme}://{urllib.parse.quote(credential, safe="")}@{host}:{p}?' +
                urllib.parse.urlencode(query) + '#' + urllib.parse.quote(label, safe=''))
    result = []
    if s.get('reality', True):
        result.append(url('vless', s['reality_uuid'], s['address'], s['reality_port'],
            dict(encryption='none', flow='xtls-rprx-vision', security='reality',
                 sni=s['reality_sni'], fp='chrome', pbk=s['reality_public'],
                 sid=s['short_id'], type='tcp'), 'Reality-' + s['domain']))
    if s['hy2']:
        result.append(url('hysteria2', s['hy2_password'], s['domain'], s['hy2_port'],
                          dict(sni=s['domain']), 'HY2-' + s['domain']))
    if s['h2']:
        result.append(url('vless', s['h2_uuid'], s['domain'], 443,
            dict(encryption='none', security='tls', sni=s['domain'], type='http',
                 path=s['h2_path'], host=s['domain']), 'H2-' + s['domain']))
    if s['grpc']:
        result.append(url('vless', s['grpc_uuid'], s['domain'], 443,
            dict(encryption='none', security='tls', sni=s['domain'], type='grpc',
                 serviceName=s['grpc_service']), 'gRPC-' + s['domain']))
    return '\n\n'.join(result) + '\n'


def listeners():
    found = set()
    for proto, flags in [('tcp', '-Hltpn'), ('udp', '-Hlupn')]:
        for line in run('ss', flags, capture=True).stdout.splitlines():
            parts = line.split()
            if len(parts) >= 5:
                address, _, value = parts[3].rpartition(':')
                if value.isdigit():
                    found.add((proto, int(value), address, line))
    return found


def health(s, quiet=False):
    errors = []
    for unit in ('caddy', 'sing-box'):
        if not status(unit):
            errors.append(unit + ' 服务未运行')
    if not status('sb-v52-cert-sync.timer'):
        errors.append('证书同步 timer 未运行')
    for args in [(BIN, 'check', '-c', BASE / 'config.json'),
                 ('caddy', 'validate', '--config', CADDY, '--adapter', 'caddyfile')]:
        result = run(*args, check=False, capture=True)
        if result.returncode:
            if result.stderr:
                log('配置检查详情：' + result.stderr.strip())
            errors.append('配置检查失败：' + str(args[0]))
    expected = [('tcp', 80, 'caddy'), ('tcp', 443, 'caddy')]
    if s.get('reality', True):
        expected.append(('tcp', s['reality_port'], 'sing-box'))
    if s['hy2']:
        expected.append(('udp', s['hy2_port'], 'sing-box'))
    if s['h2']:
        expected.append(('tcp', s['h2_port'], 'sing-box'))
    if s['grpc']:
        expected.append(('tcp', s['grpc_port'], 'sing-box'))
    actual = listeners()
    for proto, p, process in expected:
        if not any(a == proto and b == p and f'"{process}"' in line for a, b, _, line in actual):
            errors.append(f'{proto}/{p} 未由 {process} 监听')
    if s['hy2'] and not cert_valid(BASE / 'cert/current/server.crt', BASE / 'cert/current/server.key', s['domain'], 7 * 86400):
        errors.append('HY2 证书无效或将在 7 天内到期')
    if s.get('bbr', False):
        if tcp_algorithm() != 'bbr':
            errors.append('选用的系统 BBR 未生效')
        if not BBR_FILE.is_file() or BBR_FILE.read_text() != BBR_CONFIG:
            errors.append('本脚本 BBR 持久化配置不匹配')
    health_path = '/'
    if s.get('api_site', False):
        health_path = '/healthz'
    https = run('curl', '--noproxy', '*', '--fail', '--silent', '--show-error',
        '--max-time', '15', '--resolve', f'{s["domain"]}:443:127.0.0.1',
        f'https://{s["domain"]}{health_path}', check=False, capture=True, timeout=20)
    if https.returncode:
        log(f'HTTPS 检查 curl 退出码：{https.returncode}')
        if https.stderr:
            log('HTTPS 检查详情：' + https.stderr.strip())
        errors.append('本机 HTTPS 检查失败（未跳过证书验证）')
    if errors:
        raise ValueError('; '.join(errors))
    if not quiet:
        log('当前系统 TCP 拥塞算法：' + tcp_algorithm())
        log('服务、配置、进程监听、HTTPS 和证书检查通过。仍需客户端测试所选协议实际连接')


def wait_for_certificate(hostname, timeout=180, since=None):
    started = time.time() if since is None else since
    deadline = time.monotonic() + timeout
    last_progress = -30
    while True:
        try:
            find_cert(hostname)
            return
        except ValueError:
            pass
        remaining = deadline - time.monotonic()
        if not status('caddy') or remaining <= 0:
            # Collect diagnostics before rollback replaces Caddy's configuration.
            try:
                report = run('journalctl', '-u', 'caddy', '--since', f'@{int(started)}',
                             '-n', '40', '--no-pager', '-o', 'cat', check=False,
                             capture=True, timeout=10)
                details = diagnostic_tail(report.stdout or report.stderr or '暂无 Caddy 日志')
            except (OSError, subprocess.TimeoutExpired):
                details = '无法读取 Caddy 日志，请运行 journalctl -u caddy -n 40 --no-pager'
            reason = 'Caddy 服务已停止' if remaining > 0 else '正式证书申请超时'
            raise ValueError(reason + '；请检查域名 A/AAAA、公网 TCP 80/443 和 CA 返回信息。'
                             '不会生成 insecure 链接。\n最近 Caddy 日志：\n' + details)
        elapsed = int(timeout - remaining)
        if elapsed - last_progress >= 30:
            log(f'等待正式证书：{elapsed}/{timeout} 秒')
            last_progress = elapsed
        time.sleep(min(3, remaining))


def install(args):
    preflight()
    old = migrate()
    s = copy.deepcopy(old) if old else dict(domain='', address='', reality_port=8443,
        hy2_port=8444, reality_sni='addons.mozilla.org', h2_port=10001, grpc_port=10002,
        h2_path='/rayh2', grpc_service='vless-grpc', h2=False, grpc=False, hy2=True,
        reality=True, bbr=False, sb_version=DEFAULT_SB)
    s['api_site'] = True
    log('已有凭证会保留；H2/gRPC 首次和旧版迁移默认关闭。不会修改防火墙或 SSH')
    select_protocols(s)
    s['domain'] = domain(prompt('网站/HY2 域名（DNS 必须直指此 VPS，不能经 CDN）', s['domain']))
    s['address'] = s['address'] or s['domain']
    if s['reality']:
        s['address'] = prompt('Reality 连接地址：公网 IP 或直连域名', s['address'])
        s['reality_port'] = port(prompt('Reality TCP 端口', str(s['reality_port'])))
        s['reality_sni'] = domain(prompt('Reality TLS 握手目标/SNI（需可访问并支持 TLS1.3）', s['reality_sni']))
    if s['hy2']:
        s['hy2_port'] = port(prompt('HY2 UDP 端口', str(s['hy2_port'])))
    if yes('配置高级协议 H2/gRPC', s['h2'] or s['grpc']):
        s['h2'] = yes('启用可选 H2', s['h2'])
        if s['h2']:
            s['h2_path'] = prompt('H2 路径', s['h2_path'])
        s['grpc'] = yes('启用可选 gRPC', s['grpc'])
        if s['grpc']:
            s['grpc_service'] = prompt('gRPC 服务名', s['grpc_service'])
    else:
        s['h2'] = s['grpc'] = False
    dns_precheck(s['domain'], getattr(args, 'expected_ip', None) or ())
    # Only new installs default to a pinned version. Reconfigure reuses existing executable.
    s['sb_version'] = args.version or s['sb_version']
    if CADDY.exists() and '# Managed by sb-v52' not in CADDY.read_text():
        if old is None and not args.adopt_caddy:
            raise ValueError('已有 Caddyfile。确认接管其全部站点后用 --adopt-caddy；本次未覆盖')
        if old is not None and '127.0.0.1:10001' not in CADDY.read_text() and not args.adopt_caddy:
            raise ValueError('旧 Caddyfile 不符合原脚本模板，请检查后用 --adopt-caddy')
    required = ['TCP 80/443']
    if s['reality']:
        required.append('Reality TCP ' + str(s['reality_port']))
    if s['hy2']:
        required.append('HY2 UDP ' + str(s['hy2_port']))
    log('需放行 ' + '、'.join(required) + '；脚本不自动改规则')
    # Do not steal ports from unrelated processes.
    used = listeners() if shutil.which('ss') else set()
    wanted = {('tcp', 80): 'caddy', ('tcp', 443): 'caddy'}
    if s['reality']:
        wanted[('tcp', s['reality_port'])] = 'sing-box'
    if s['hy2']:
        wanted[('udp', s['hy2_port'])] = 'sing-box'
    for enabled, p in ((s['h2'], s['h2_port']), (s['grpc'], s['grpc_port'])):
        if enabled:
            wanted[('tcp', p)] = 'sing-box'
    for proto, p, _, line in used:
        process = wanted.get((proto, p))
        if process and f'"{process}"' not in line:
            raise ValueError(f'{proto}/{p} 已被其他进程占用')
    backup = snapshot()
    try:
        apt('update', timeout=600)
        apt('install', 'ca-certificates', 'curl', 'openssl',
            'iproute2', 'util-linux', 'passwd', 'caddy', timeout=900)
        gid = ensure_user()
        with tempfile.TemporaryDirectory(prefix='sb-v52-') as tmp:
            tmp = Path(tmp)
            tmp.chmod(0o755)
            candidate = tmp / 'sing-box'
            if old and BIN.exists() and not args.version:
                shutil.copy2(BIN, candidate)
                version_output = run(candidate, 'version', capture=True).stdout
                match = re.search(r'^sing-box version (1\.14\.[0-9]+)\s*$', version_output, re.M)
                if not match:
                    raise ValueError('现有程序不是稳定 1.14.x。请显式 --version 1.14.3 验证并升级')
                s['sb_version'] = match.group(1)
            else:
                download(s['sb_version'], candidate)
            if old is None:
                keys = run(candidate, 'generate', 'reality-keypair', capture=True).stdout
                private = re.search(r'PrivateKey:\s*(\S+)', keys)
                public = re.search(r'PublicKey:\s*(\S+)', keys)
                if not private or not public:
                    raise ValueError('Reality 密钥生成失败')
                s.update(reality_private=private.group(1), reality_public=public.group(1),
                    reality_uuid=str(uuid.uuid4()), h2_uuid=str(uuid.uuid4()),
                    grpc_uuid=str(uuid.uuid4()), short_id=secrets.token_hex(8),
                    hy2_password=secrets.token_urlsafe(32))
            validate_state(s)
            config, caddy = configs(s)
            proposed_caddy = tmp / 'Caddyfile'
            atomic(proposed_caddy, caddy, 0o644)
            run('caddy', 'validate', '--config', proposed_caddy, '--adapter', 'caddyfile', capture=True)
            prepare_web()
            write_web_page()
            atomic(CADDY, caddy, 0o644)
            run('systemctl', 'enable', 'caddy')
            certificate_started = time.time()
            run('systemctl', 'restart', 'caddy')
            # Real trusted website certificate is required even if HY2 is disabled.
            wait_for_certificate(s['domain'], since=certificate_started)
            if s['hy2']:
                publish_cert(s)
            proposed = tmp / 'config.json'
            jwrite(proposed, config)
            run(candidate, 'check', '-c', proposed, capture=True)
            # Install only after candidate config passes validation.
            atomic(BIN, candidate.read_bytes(), 0o755)
            BASE.mkdir(parents=True, exist_ok=True)
            os.chown(BASE, 0, gid)
            BASE.chmod(0o750)
            jwrite(BASE / 'config.json', config, mode=0o640, group=gid)
            configure_bbr(s)
            jwrite(STATE, s)
            atomic(BASE / 'domain.txt', s['domain'] + '\n')
            atomic(BASE / 'node_info.txt', links(s))
            write_units()
            write_runtime()
            run('systemctl', 'daemon-reload')
            # Validate as actual unprivileged service user, including certificate access.
            run('runuser', '-u', 'sing-box', '--', BIN, 'check', '-c', BASE / 'config.json', capture=True)
            run('systemctl', 'enable', 'sing-box', 'sb-v52-cert-sync.timer')
            run('systemctl', 'restart', 'sing-box', 'sb-v52-cert-sync.timer')
            time.sleep(3)
            health(s)
        log('安装成功。节点在 /etc/sing-box/node_info.txt；管理命令 sb-v52 --help')
        log('备份包含密钥，请妥善保管。安全补丁和 Caddy 更新仍需自行维护')
        log('可选 Swap 管理：sb-v52 swap（默认不创建 Swap）')
    except BaseException as exc:
        rollback_after_failure(backup, exc)
        raise


def upgrade(args):
    preflight()
    if not STATE.exists():
        raise ValueError('请先 install 迁移到 v5.2')
    if not args.version:
        raise ValueError('升级需明确指定 --version 1.14.x')
    s = load(STATE)
    with tempfile.TemporaryDirectory(prefix='sb-v52-upgrade-') as tmp:
        candidate = Path(tmp) / 'sing-box'
        download(args.version, candidate)
        run(candidate, 'check', '-c', BASE / 'config.json', capture=True)
        backup = snapshot()
        try:
            run('systemctl', 'stop', 'sb-v52-cert-sync.timer')
            atomic(BIN, candidate.read_bytes(), 0o755)
            run('runuser', '-u', 'sing-box', '--', BIN, 'check', '-c', BASE / 'config.json', capture=True)
            run('systemctl', 'restart', 'sing-box', 'sb-v52-cert-sync.timer')
            time.sleep(3)
            health(s)
            s['sb_version'] = args.version
            jwrite(STATE, s)
            log('升级成功。需要时可 sb-v52 rollback --backup ' + str(backup))
        except BaseException as exc:
            rollback_after_failure(backup, exc)
            raise


def sync(s):
    if not s['hy2']:
        log('HY2 未启用，无需同步')
        return
    changed, old = publish_cert(s)
    if not changed:
        log('证书未变化')
        return
    try:
        run('runuser', '-u', 'sing-box', '--', BIN, 'check', '-c', BASE / 'config.json', capture=True)
        run('systemctl', 'restart', 'sing-box')
        time.sleep(2)
        if not status('sing-box'):
            raise ValueError('同步后服务启动失败')
    except BaseException:
        revert_cert(old)
        run('systemctl', 'restart', 'sing-box', check=False)
        raise
    # Keep current + previous valid pair, deleting older copies only after success.
    keep = {old, os.readlink(BASE / 'cert/current')}
    for p in (BASE / 'cert').glob('pair-*'):
        if p.name not in keep and p.is_dir() and not p.is_symlink():
            shutil.rmtree(p)
    log('证书同步完成；有效期不足 7 天时 health 会报告异常')


def uninstall(args):
    preflight()
    if not STATE.exists():
        log('未找到 v5.2 状态文件；不删除未知部署。旧 v5.1 请先 install 迁移')
        return
    s = load(STATE)
    validate_state(s)
    if not SERVICE.exists() or 'Description=sing-box (sb-v52)' not in SERVICE.read_text():
        raise ValueError('Sing-Box 服务文件已被替换，不自动卸载未知服务')
    cfg, expected_caddy = configs(s)
    if not (BASE / 'config.json').exists() or load(BASE / 'config.json') != cfg:
        raise ValueError('Sing-Box 配置已由其他工具修改，请先人工检查；本次未卸载')
    owned_caddy = CADDY.exists() and CADDY.read_text() == expected_caddy
    log('将备份并删除本部署的节点配置、服务、程序和管理命令；保留备份、系统包与账户')
    if owned_caddy:
        log('Caddyfile 与本脚本生成内容一致，将停用本部署网站；保留 Caddy 包及证书存储')
    else:
        log('Caddyfile 已改变，将完整保留 Caddy 网站和网页目录；请自行检查残留反代规则')
    if not args.yes and prompt('确认卸载请输入 UNINSTALL', '') != 'UNINSTALL':
        log('已取消，无文件变更')
        return
    backup = snapshot()
    try:
        # Disable the timer before deleting the manager so it cannot race with uninstall.
        run('systemctl', 'stop', 'sb-v52-cert-sync.timer')
        run('systemctl', 'stop', 'sb-v52-cert-sync.service', check=False)
        run('systemctl', 'stop', 'sing-box')
        run('systemctl', 'disable', 'sing-box', 'sb-v52-cert-sync.timer')
        s['bbr'] = False
        configure_bbr(s)
        if owned_caddy:
            run('systemctl', 'stop', 'caddy')
            run('systemctl', 'disable', 'caddy')
            remove(CADDY)
            # Keep added personal pages; only delete our exact generated landing page.
            page = WEB / 'index.html'
            if not page.is_symlink() and page.is_file() and page.read_text(encoding='utf-8', errors='replace') in (LEGACY_PAGE, API_PAGE):
                remove(page)
            if WEB.is_dir() and not any(WEB.iterdir()):
                WEB.rmdir()
        for path in (SERVICE, SYNC_UNIT, TIMER):
            remove(path)
        # Remove our pair generations, leaving unrelated user files in /etc/sing-box.
        cert = BASE / 'cert'
        current = cert / 'current'
        if current.is_symlink() and re.fullmatch(r'pair-[0-9a-f]{16}', os.readlink(current)):
            current.unlink()
        if cert.is_dir() and not cert.is_symlink():
            for pair in cert.glob('pair-*'):
                if re.fullmatch(r'pair-[0-9a-f]{16}', pair.name) and pair.is_dir() and not pair.is_symlink():
                    remove(pair)
            if not any(cert.iterdir()):
                cert.rmdir()
        # Credentials in backups stay available for deliberate recovery.
        for name in ('config.json', 'state-v52.json', 'domain.txt', 'node_info.txt'):
            remove(BASE / name)
        if not any(BASE.iterdir()):
            BASE.rmdir()
        if BIN.exists():
            output = run(BIN, 'version', capture=True).stdout
            if f"sing-box version {s['sb_version']}\n" in output:
                remove(BIN)
            else:
                log('程序版本已改变，保留 /usr/local/bin/sing-box 供人工检查')
        for path in (Path('/usr/local/bin/sb-v52'), Path('/usr/local/bin/sb-sync-cert'), ENGINE):
            remove(path)
        if ENGINE.parent.is_dir() and not any(ENGINE.parent.iterdir()):
            ENGINE.parent.rmdir()
        run('systemctl', 'daemon-reload')
        run('systemctl', 'reset-failed', 'sing-box', 'sb-v52-cert-sync.service',
            'sb-v52-cert-sync.timer', check=False)
        log(f'卸载完成。备份保留在 {backup}，内含私钥，请妥善保管')
        log('需要恢复时，使用下载的 install.sh rollback --backup ' + str(backup))
        log('独立管理的 Swap 保留；需要删除时可运行下载的安装脚本 swap remove')
    except BaseException as exc:
        rollback_after_failure(backup, exc)
        raise


def main():
    parser = argparse.ArgumentParser(description='v5.4.0-preview Caddy + Reality + HY2 deployment manager')
    parser.add_argument('action', nargs='?', default='install',
        choices=['install', 'upgrade', 'rollback', 'health', 'sync-cert', 'links', 'uninstall', 'swap'])
    parser.add_argument('swap_action', nargs='?', choices=['status', 'add', 'resize', 'remove', 'recover'])
    parser.add_argument('--size', help='Swap 大小，例如 512M、1G、2GiB')
    parser.add_argument('--version')
    parser.add_argument('--backup')
    parser.add_argument('--adopt-caddy', action='store_true')
    parser.add_argument('--expected-ip', action='append', type=str, metavar='IP',
                        help='预期的域名公网 IP，可重复；用于 NAT、多 IP 等特殊网络')
    parser.add_argument('--yes', action='store_true', help='卸载或 Swap 变更时跳过交互确认')
    args = parser.parse_args()
    if args.action != 'swap' and (args.swap_action or args.size):
        parser.error('Swap 子命令和 --size 只能与 swap 一起使用')
    if args.action == 'swap' and args.size and args.swap_action not in ('add', 'resize'):
        parser.error('--size 只能用于 swap add 或 swap resize')
    if os.geteuid() != 0:
        parser.error('需要 root 权限')
    os.umask(0o077)
    with open('/run/lock/sb-v52.lock', 'a') as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError('另一个安装/同步/管理操作正在运行，请稍后重试')
        if args.action == 'swap':
            swap_manage(args)
        elif args.action == 'install':
            install(args)
        elif args.action == 'upgrade':
            upgrade(args)
        elif args.action == 'uninstall':
            uninstall(args)
        elif args.action == 'rollback':
            if not args.backup:
                parser.error('需要 --backup 完整备份目录')
            # Save the current state so manual rollback itself is reversible.
            preflight()
            snapshot()
            restore(args.backup)
        else:
            if not STATE.exists():
                raise ValueError('尚未安装 v5.2，请先执行 install')
            s = load(STATE)
            validate_state(s)
            if args.action == 'health':
                health(s)
            elif args.action == 'sync-cert':
                sync(s)
            else:
                print(links(s), end='')


if __name__ == '__main__':
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        # Do not print generated config or credential-bearing command arguments.
        if isinstance(exc, subprocess.CalledProcessError):
            print(f'[ERROR] 命令失败：{Path(str(exc.cmd[0])).name}，退出码 {exc.returncode}。请检查系统日志', file=sys.stderr)
        else:
            print(f'[ERROR] {exc}', file=sys.stderr)
        sys.exit(1)
PYTHON
python3 "$TASK_FILE" "$@"
