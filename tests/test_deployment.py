import ast
import copy
import itertools
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]


def embedded_source(name):
    shell = (ROOT / name).read_text(encoding='utf-8')
    return shell.split("<<'PYTHON'\n", 1)[1].rsplit('\nPYTHON\n', 1)[0]


def load_manager():
    tree = ast.parse(embedded_source('install.sh'), feature_version=(3, 10))
    # Keep these filesystem/configuration tests usable on Windows as well as Linux.
    tree.body = [node for node in tree.body if not (
        isinstance(node, ast.Import) and node.names[0].name in ('fcntl', 'pwd'))]
    module = types.ModuleType('manager_under_test')
    module.__file__ = str(ROOT / 'install.sh')
    exec(compile(tree, module.__file__, 'exec'), module.__dict__)
    return module


def sample_state():
    return dict(domain='example.com', address='192.0.2.1', reality_port=8443,
        reality_sni='example.org', hy2_port=8444, h2_port=10001, grpc_port=10002,
        reality_uuid='11111111-1111-4111-8111-111111111111',
        h2_uuid='22222222-2222-4222-8222-222222222222',
        grpc_uuid='33333333-3333-4333-8333-333333333333',
        reality_private='A' * 43, reality_public='B' * 43, short_id='0123456789abcdef',
        hy2_password='test-password', h2_path='/rayh2', grpc_service='vless-grpc',
        reality=True, hy2=True, h2=False, grpc=False, bbr=False, api_site=True, sb_version='1.14.3')


class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.manager = load_manager()
        self.state = sample_state()
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        for name in ('BASE', 'BIN', 'BACKUPS', 'WEB', 'BBR_FILE', 'TCP_ALGORITHM', 'TCP_AVAILABLE'):
            setattr(self.manager, name, self.root / name.lower())
        self.manager.STATE = self.manager.BASE / 'state-v52.json'
        self.manager.MANAGED = [self.manager.BASE, self.manager.BIN, self.manager.BBR_FILE]
        self.manager.SERVICES = ['sing-box']
        self.manager.TCP_ALGORITHM.write_text('cubic\n')
        self.manager.TCP_AVAILABLE.write_text('reno cubic bbr\n')
        self.manager.APT_LOG_DIR = self.root / 'apt-logs'
        self.manager.log = lambda message: None
        self.calls = []
        self.manager.run = self.fake_run
        self.manager.status = lambda unit, kind='is-active': False

    def fake_run(self, *args, **kwargs):
        self.calls.append(args)
        if args[0] == 'cp':
            source, target = Path(args[3]), Path(args[4])
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copy2(source, target)
        stdout = ''
        if 'reality-keypair' in args:
            stdout = 'PrivateKey: ' + 'A' * 43 + '\nPublicKey: ' + 'B' * 43 + '\n'
        if len(args) == 2 and args[1] == 'version':
            stdout = 'sing-box version 1.14.3\n'
        if args[:2] == ('systemctl', 'show') and 'LoadState' in args:
            stdout = 'loaded\n'
        return subprocess.CompletedProcess(args, 0, stdout=stdout, stderr='')

    def install_mode(self, mode, bbr='n', fail_health=False):
        manager = self.manager
        for name in ('CADDY', 'SERVICE', 'SYNC_UNIT', 'TIMER'):
            setattr(manager, name, self.root / name.lower())
        manager.ENGINE = self.root / 'lib' / 'manager.py'
        manager.MANAGED = [manager.BASE, manager.BIN, manager.ENGINE.parent,
            manager.CADDY, manager.SERVICE, manager.SYNC_UNIT, manager.TIMER,
            manager.WEB, manager.BBR_FILE]
        manager.preflight = lambda: None
        manager.dns_precheck = lambda *args: None
        manager.ensure_user = lambda: 1000
        manager.download = lambda version, path: path.write_bytes(b'test executable')
        manager.find_cert = lambda hostname: (self.root / 'server.crt', self.root / 'server.key')
        manager.publish_cert = lambda state: (False, None)
        manager.cert_valid = lambda *args: True
        manager.write_runtime = lambda: None
        manager.status = lambda *args: True
        prompts = []

        def answer(label, default=''):
            prompts.append(label)
            if label == '选择部署方式':
                return mode
            if label.startswith('启用系统 BBR'):
                return bbr
            if label.startswith('网站/HY2'):
                return default or 'example.com'
            return default

        def listeners():
            path = manager.BASE / 'config.json'
            if not path.exists():
                return set()
            result = {('tcp', 80, '*', '"caddy"'), ('tcp', 443, '*', '"caddy"')}
            for inbound in manager.load(path)['inbounds']:
                protocol = 'udp' if inbound['type'] == 'hysteria2' else 'tcp'
                result.add((protocol, inbound['listen_port'], '*', '"sing-box"'))
            return result

        manager.prompt = answer
        manager.listeners = listeners
        if fail_health:
            def failed_health(state):
                raise ValueError('simulated health failure')
            manager.health = failed_health
        args = types.SimpleNamespace(version=None, adopt_caddy=False)
        # Simulate state transitions rather than reporting every unit as active:
        # rollback must verify the actual pre-install service state.
        units = {name: dict(active=True, enabled=True) for name in manager.SERVICES}
        original_run = manager.run

        def stateful_run(*command, **kwargs):
            if command[0] == 'systemctl' and command[1] in ('start', 'stop', 'restart', 'enable', 'disable'):
                for unit in command[2:]:
                    state = units.setdefault(unit, dict(active=False, enabled=False))
                    if command[1] in ('start', 'stop', 'restart'):
                        state['active'] = command[1] != 'stop'
                    else:
                        state['enabled'] = command[1] == 'enable'
            return original_run(*command, **kwargs)

        manager.run = stateful_run
        manager.status = lambda unit, kind='is-active': units.get(unit, {}).get(
            'enabled' if kind == 'is-enabled' else 'active', False)
        with patch.object(manager.os, 'chown', create=True), patch.object(manager.time, 'sleep'):
            manager.install(args)
        return prompts, manager.load(manager.STATE)

    def test_shell_entry_points_share_manager(self):
        self.assertEqual(embedded_source('install.sh'), embedded_source('uninstall.sh'))

    def test_menu_modes_and_bbr_prompt(self):
        for choice, expected in [('1', (True, True)), ('2', (True, False)), ('3', (False, True))]:
            with self.subTest(choice=choice):
                state = sample_state()
                answers = [choice] if choice == '3' else [choice, 'y']
                with patch.object(self.manager, 'prompt', side_effect=answers) as prompt:
                    self.manager.select_protocols(state)
                self.assertEqual((state['reality'], state['hy2']), expected)
                self.assertEqual(state['bbr'], choice != '3')
                self.assertEqual(prompt.call_count, len(answers))

    def test_menu_defaults_retain_protocols_and_bbr_ownership(self):
        for reality, hy2 in [(True, True), (True, False), (False, True)]:
            state = sample_state()
            state.update(reality=reality, hy2=hy2)
            with patch.object(self.manager, 'prompt', side_effect=lambda label, default='': default):
                self.manager.select_protocols(state)
            self.assertEqual((state['reality'], state['hy2']), (reality, hy2))
            self.assertFalse(state['bbr'])
        self.state.update(bbr=True, bbr_previous='cubic')
        with patch.object(self.manager, 'prompt', side_effect=lambda label, default='': default):
            self.manager.select_protocols(self.state)
        self.assertTrue(self.state['bbr'])

    def test_invalid_menu_rejected(self):
        with patch.object(self.manager, 'prompt', return_value='4'):
            with self.assertRaises(ValueError):
                self.manager.select_protocols(self.state)

    def test_installer_hy2_only_has_no_reality_or_bbr_prompts(self):
        prompts, state = self.install_mode('3')
        self.assertFalse(any(label.startswith(('Reality', '启用系统 BBR')) for label in prompts))
        self.assertFalse(state['reality'])
        self.assertFalse(state['bbr'])
        self.assertEqual([item['type'] for item in self.manager.load(self.manager.BASE / 'config.json')['inbounds']], ['hysteria2'])

    def test_installer_reality_only_has_no_hy2_port_prompt(self):
        prompts, state = self.install_mode('2', bbr='y')
        self.assertNotIn('HY2 UDP 端口', prompts)
        self.assertFalse(state['hy2'])
        self.assertTrue(state['bbr'])
        self.assertEqual(self.manager.tcp_algorithm(), 'bbr')

    def test_reconfiguration_preserves_credentials_and_restores_bbr(self):
        _, first = self.install_mode('2', bbr='y')
        _, second = self.install_mode('3')
        for key in ('reality_uuid', 'reality_private', 'reality_public', 'hy2_password'):
            self.assertEqual(first[key], second[key])
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())

    def test_installer_failure_restores_original_bbr(self):
        with self.assertRaisesRegex(ValueError, 'simulated health failure'):
            self.install_mode('2', bbr='y', fail_health=True)
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())
        self.assertFalse(self.manager.STATE.exists())

    def test_uninstall_entry_restores_bbr(self):
        self.install_mode('2', bbr='y')
        remove = self.manager.remove

        def remove_inside_test(path):
            if path.resolve().is_relative_to(self.root.resolve()):
                remove(path)

        with patch.object(self.manager, 'remove', side_effect=remove_inside_test):
            self.manager.uninstall(types.SimpleNamespace(yes=True))
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())
        self.assertFalse(self.manager.STATE.exists())

    def test_legacy_upgrade_preserves_site_and_uses_original_health_path(self):
        self.install_mode('3')
        legacy = self.manager.load(self.manager.STATE)
        legacy.pop('api_site')
        self.manager.jwrite(self.manager.STATE, legacy)
        original_caddy = self.manager.configs(legacy)[1]
        self.manager.CADDY.write_text(original_caddy, encoding='utf-8')
        self.calls.clear()
        with patch.object(self.manager.time, 'sleep'):
            self.manager.upgrade(types.SimpleNamespace(version='1.14.3'))
        self.assertEqual(self.manager.CADDY.read_text(encoding='utf-8'), original_caddy)
        curl = next(args for args in self.calls if args[0] == 'curl')
        self.assertEqual(curl[-1], 'https://example.com/')

    def test_all_protocol_configurations_and_links(self):
        tags = ['vless-reality-in', 'hy2-in', 'vless-h2-in', 'vless-grpc-in']
        labels = ['Reality-', 'HY2-', 'H2-', 'gRPC-']
        for switches in itertools.product([False, True], repeat=4):
            if not any(switches):
                continue
            with self.subTest(switches=switches):
                state = sample_state()
                state.update(zip(('reality', 'hy2', 'h2', 'grpc'), switches))
                self.manager.validate_state(state)
                config, caddy = self.manager.configs(state)
                self.assertEqual([item['tag'] for item in config['inbounds']],
                    [tag for tag, enabled in zip(tags, switches) if enabled])
                links = self.manager.links(state)
                for label, enabled in zip(labels, switches):
                    self.assertEqual(label in links, enabled)
                self.assertIn('respond /healthz', caddy)
                self.assertIn('application/json', caddy)

    def test_legacy_state_keeps_reality_and_credentials(self):
        self.state.pop('reality')
        self.state.pop('bbr')
        self.state.pop('api_site')
        original = copy.deepcopy(self.state)
        self.manager.validate_state(self.state)
        self.assertTrue(self.state['reality'])
        self.assertFalse(self.state['bbr'])
        self.assertFalse(self.state['api_site'])
        for key in original:
            self.assertEqual(self.state[key], original[key])

    def test_disabled_reality_port_does_not_conflict(self):
        self.state.update(reality=False, reality_port=8444)
        self.manager.validate_state(self.state)

    def test_bbr_requires_reality(self):
        self.state.update(reality=False, bbr=True)
        with self.assertRaises(ValueError):
            self.manager.validate_state(self.state)

    def test_bbr_enable_is_persistent_and_idempotent(self):
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.assertEqual(self.manager.tcp_algorithm(), 'bbr')
        self.assertEqual(self.manager.BBR_FILE.read_text(), self.manager.BBR_CONFIG)
        self.assertEqual(self.manager.load(self.manager.STATE)['bbr_previous'], 'cubic')
        self.manager.configure_bbr(self.state)
        self.assertEqual(self.state['bbr_previous'], 'cubic')

    def test_bbr_unsupported_is_skipped(self):
        self.manager.TCP_AVAILABLE.write_text('reno cubic\n')
        self.state['bbr'] = True
        with patch.object(self.manager.shutil, 'which', return_value=None):
            self.manager.configure_bbr(self.state)
        self.assertFalse(self.state['bbr'])
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())

    def test_existing_bbr_is_restored_as_bbr(self):
        self.manager.TCP_ALGORITHM.write_text('bbr\n')
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.state['bbr'] = False
        self.manager.configure_bbr(self.state)
        self.assertEqual(self.manager.tcp_algorithm(), 'bbr')
        self.assertFalse(self.manager.BBR_FILE.exists())

    def test_bbr_disable_restores_original(self):
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.state.update(reality=False, bbr=False)
        self.manager.configure_bbr(self.state)
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())
        self.assertNotIn('bbr_previous', self.state)

    def test_bbr_disable_preserves_manually_changed_runtime(self):
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.manager.TCP_ALGORITHM.write_text('reno\n')
        self.state['bbr'] = False
        self.manager.configure_bbr(self.state)
        self.assertEqual(self.manager.tcp_algorithm(), 'reno')

    def test_bbr_preserves_manually_changed_config(self):
        self.manager.BBR_FILE.write_text('user configuration\n')
        self.state['bbr'] = True
        with self.assertRaises(ValueError):
            self.manager.configure_bbr(self.state)
        self.assertEqual(self.manager.BBR_FILE.read_text(), 'user configuration\n')
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')

    def test_failed_install_rollback_restores_bbr_and_state(self):
        self.manager.jwrite(self.manager.STATE, self.state)
        backup = self.manager.snapshot()
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.manager.jwrite(self.manager.STATE, self.state)
        self.manager.restore(backup)
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())
        self.assertFalse(self.manager.load(self.manager.STATE)['bbr'])

    def test_rollback_restores_previously_enabled_bbr(self):
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        backup = self.manager.snapshot()
        self.state['bbr'] = False
        self.manager.configure_bbr(self.state)
        self.manager.restore(backup)
        self.assertEqual(self.manager.tcp_algorithm(), 'bbr')
        self.assertEqual(self.manager.BBR_FILE.read_text(), self.manager.BBR_CONFIG)
        self.assertEqual(self.manager.load(self.manager.STATE)['bbr_previous'], 'cubic')

    def test_old_backup_removes_managed_bbr_and_restores_original(self):
        self.manager.jwrite(self.manager.STATE, self.state)
        backup = self.manager.snapshot()
        manifest = self.manager.load(backup / 'manifest.json')
        manifest['paths'].pop()
        manifest.pop('tcp_congestion_control')
        self.manager.jwrite(backup / 'manifest.json', manifest)
        self.state['bbr'] = True
        self.manager.configure_bbr(self.state)
        self.manager.restore(backup)
        self.assertEqual(self.manager.tcp_algorithm(), 'cubic')
        self.assertFalse(self.manager.BBR_FILE.exists())

    def test_missing_backup_refused_before_stop_or_delete(self):
        self.manager.jwrite(self.manager.STATE, self.state)
        backup = self.manager.snapshot()
        shutil.rmtree(backup / '0')
        self.calls.clear()
        with self.assertRaises(ValueError):
            self.manager.restore(backup)
        self.assertTrue(self.manager.STATE.exists())
        self.assertEqual(self.calls, [])

    def test_api_page_created_and_old_default_upgraded(self):
        self.manager.WEB.mkdir()
        page = self.manager.WEB / 'index.html'
        self.manager.write_web_page()
        self.assertEqual(page.read_text(encoding='utf-8'), self.manager.API_PAGE)
        page.write_text(self.manager.LEGACY_PAGE, encoding='utf-8')
        self.manager.write_web_page()
        self.assertEqual(page.read_text(encoding='utf-8'), self.manager.API_PAGE)

    def test_custom_page_preserved(self):
        self.manager.WEB.mkdir()
        page = self.manager.WEB / 'index.html'
        page.write_text('<h1>My API</h1>', encoding='utf-8')
        self.manager.write_web_page()
        self.assertEqual(page.read_text(encoding='utf-8'), '<h1>My API</h1>')

    def test_health_endpoint_cannot_be_h2_path(self):
        self.state.update(h2=True, h2_path='/healthz')
        with self.assertRaises(ValueError):
            self.manager.validate_state(self.state)


class ReliabilityTests(unittest.TestCase):
    def setUp(self):
        self.manager = load_manager()
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.manager.APT_LOG_DIR = self.root / 'logs'
        self.messages = []
        self.manager.log = self.messages.append
        self.clock = 0

    def sleep(self, seconds):
        self.clock += seconds

    def preflight(self, release, systemd=True, arch='x86_64'):
        with patch.object(self.manager.os, 'geteuid', return_value=0, create=True), \
                patch.object(Path, 'read_text', return_value=release), \
                patch.object(Path, 'exists', return_value=systemd), \
                patch.object(Path, 'is_symlink', return_value=False), \
                patch.object(self.manager.platform, 'machine', return_value=arch), \
                patch.object(self.manager, 'run', return_value=subprocess.CompletedProcess(
                    [], 0, stdout='', stderr='')):
            self.manager.preflight()

    def test_preflight_accepts_ubuntu_2604_point_release_on_both_architectures(self):
        release = 'PRETTY_NAME="Ubuntu 26.04.1 LTS"\nID=ubuntu\nVERSION_ID="26.04"\n'
        for arch in ('x86_64', 'aarch64'):
            with self.subTest(arch=arch):
                self.preflight(release, arch=arch)

    def test_preflight_existing_supported_releases_still_pass(self):
        for identifier, version in [('debian', '12'), ('debian', '13'),
                                     ('ubuntu', '22.04'), ('ubuntu', '24.04')]:
            with self.subTest(identifier=identifier, version=version):
                self.preflight(f'ID={identifier}\nVERSION_ID="{version}"\n')

    def test_preflight_does_not_admit_unknown_versions_or_derivatives(self):
        for identifier, version in [('ubuntu', '20.04'), ('ubuntu', '26.10'),
                                     ('debian', '14'), ('linuxmint', '26.04')]:
            with self.subTest(identifier=identifier, version=version):
                with self.assertRaisesRegex(ValueError, f'当前系统：{identifier} {version}'):
                    self.preflight(f'ID={identifier}\nID_LIKE=ubuntu\nVERSION_ID="{version}"\n')

    def test_preflight_ubuntu_2604_still_requires_systemd_and_supported_cpu(self):
        release = 'ID=ubuntu\nVERSION_ID="26.04"\n'
        with self.assertRaisesRegex(ValueError, 'systemd'):
            self.preflight(release, systemd=False)
        with self.assertRaisesRegex(ValueError, 'amd64 / arm64'):
            self.preflight(release, arch='riscv64')

    def apt_run(self, outcomes, action='update', **options):
        calls = []

        def execute(*args, **kwargs):
            calls.append((args, kwargs))
            code, message = outcomes.pop(0) if len(outcomes) > 1 else outcomes[0]
            kwargs['stdout'].write(message)
            return subprocess.CompletedProcess(args, code)

        with patch.object(self.manager, 'run', side_effect=execute), \
                patch.object(self.manager.time, 'monotonic', side_effect=lambda: self.clock), \
                patch.object(self.manager.time, 'sleep', side_effect=self.sleep):
            self.manager.apt(action, lock_timeout=10, timeout=30, **options)
        return calls

    def test_update_lists_lock_retries_and_preserves_attempt_logs(self):
        locked = 'E: Could not get lock /var/lib/apt/lists/lock. It is held by process 12 (apt-get)\n'
        calls = self.apt_run([(100, locked), (0, 'indexes ready\n')])
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.clock, 5)
        report = next(self.manager.APT_LOG_DIR.iterdir()).read_text()
        self.assertIn(locked.strip(), report)
        self.assertIn('indexes ready', report)
        self.assertEqual(calls[0][1]['env']['LC_ALL'], 'C')

    def test_install_passes_native_dpkg_wait_and_preserves_budget(self):
        calls = self.apt_run([(0, 'installed\n')], action='install')
        self.assertIn('DPkg::Lock::Timeout=10', calls[0][0])
        self.assertIn('-y', calls[0][0])
        self.assertEqual(calls[0][1]['timeout'], 30)

    def test_lock_timeout_is_bounded_and_explains_retry(self):
        locked = 'E: Could not get lock /var/lib/dpkg/lock-frontend - open (11: Resource temporarily unavailable)\n'
        with self.assertRaisesRegex(ValueError, '锁等待超时') as caught:
            self.apt_run([(100, locked)])
        self.assertEqual(self.clock, 10)
        self.assertIn('日志：', str(caught.exception))
        self.assertIn('/var/lib/dpkg/lock-frontend', str(caught.exception))

    def test_non_lock_error_is_not_retried(self):
        with self.assertRaisesRegex(ValueError, 'NO_PUBKEY'):
            self.apt_run([(100, 'E: The following signatures could not be verified: NO_PUBKEY\n')])
        self.assertEqual(self.clock, 0)

    def test_permission_error_on_lock_file_is_not_retried(self):
        with self.assertRaisesRegex(ValueError, 'Permission denied'):
            self.apt_run([(100, 'E: Could not open lock file /var/lib/dpkg/lock-frontend - open (13: Permission denied)\n')])
        self.assertEqual(self.clock, 0)

    def test_apt_execution_timeout_keeps_diagnostic_log(self):
        def timeout(*args, **kwargs):
            kwargs['stdout'].write('mirror connection stalled\n')
            raise subprocess.TimeoutExpired(args, kwargs['timeout'])
        with patch.object(self.manager, 'run', side_effect=timeout):
            with self.assertRaisesRegex(ValueError, 'mirror connection stalled'):
                self.manager.apt('update')

    def test_apt_log_written_by_real_subprocess(self):
        original_run = self.manager.run

        def fake_apt(*args, **kwargs):
            return original_run(self.manager.sys.executable, '-c',
                                'print("apt child output")', **kwargs)
        with patch.object(self.manager, 'run', side_effect=fake_apt):
            self.manager.apt('update')
        self.assertIn('apt child output', next(self.manager.APT_LOG_DIR.iterdir()).read_text())

    def dns(self, records, local, egress=None, expected=()):
        with patch.object(self.manager, 'resolve_addresses', return_value=records), \
                patch.object(self.manager, 'local_public_addresses', return_value=local), \
                patch.object(self.manager, 'public_egress_address', return_value=egress):
            self.manager.dns_precheck('example.com', expected)

    def test_dns_rejects_no_records(self):
        with self.assertRaisesRegex(ValueError, '没有可用'):
            self.dns({4: set(), 6: set()}, set())

    def test_dns_rejects_wrong_a_and_shows_current_resolution(self):
        with self.assertRaisesRegex(ValueError, '8.8.8.8'):
            self.dns({4: {'8.8.8.8'}, 6: set()}, {'1.1.1.1'})
        self.assertIn('A=8.8.8.8', self.messages[0])

    def test_dns_correct_a_does_not_hide_wrong_aaaa(self):
        with self.assertRaisesRegex(ValueError, 'AAAA.*不一致'):
            self.dns({4: {'1.1.1.1'}, 6: {'2606:4700:4700::1111'}},
                     {'1.1.1.1', '2001:4860:4860::8888'})

    def test_dns_checks_every_address_not_just_first_match(self):
        with self.assertRaisesRegex(ValueError, '8.8.8.8'):
            self.dns({4: {'1.1.1.1', '8.8.8.8'}, 6: set()}, {'1.1.1.1'})

    def test_dns_accepts_ipv6_only_and_multiple_local_addresses(self):
        self.dns({4: set(), 6: {'2606:4700:4700::1111', '2001:4860:4860::8888'}},
                 {'2606:4700:4700::1111', '2001:4860:4860::8888'})

    def test_dns_explicit_expected_ip_supports_nat(self):
        self.dns({4: {'1.1.1.1'}, 6: set()}, {'8.8.8.8'}, expected=['1.1.1.1'])

    def test_dns_aaaa_without_server_ipv6_fails_early(self):
        with self.assertRaisesRegex(ValueError, '未发现公网 IPv6'):
            self.dns({4: {'1.1.1.1'}, 6: {'2606:4700:4700::1111'}}, {'1.1.1.1'})

    def test_dns_explicit_ipv6_allows_routed_nat_address(self):
        self.dns({4: {'1.1.1.1'}, 6: {'2606:4700:4700::1111'}}, {'1.1.1.1'},
                 expected=['2606:4700:4700::1111'])

    def test_invalid_expected_ip_is_rejected_before_changes(self):
        with self.assertRaisesRegex(ValueError, '公网'):
            self.dns({4: {'1.1.1.1'}, 6: set()}, {'1.1.1.1'}, expected=['127.0.0.1'])

    def test_dns_unknown_egress_warns_instead_of_guessing(self):
        self.dns({4: {'1.1.1.1'}, 6: set()}, None)
        self.assertTrue(any('无法确认 A' in message for message in self.messages))

    def test_dns_query_timeout_is_reported_before_install(self):
        with patch.object(self.manager, 'run', side_effect=subprocess.TimeoutExpired('DNS', 15)):
            with self.assertRaisesRegex(ValueError, '尚未修改部署'):
                self.manager.resolve_addresses('example.com')

    def test_dns_temporary_error_is_not_treated_as_absent_aaaa(self):
        response = subprocess.CompletedProcess([], 0, stdout=json.dumps(
            {'4': ['1.1.1.1'], '6': [], 'errors': ['6: temporary failure']}))
        with patch.object(self.manager, 'run', return_value=response):
            with self.assertRaisesRegex(ValueError, 'temporary failure'):
                self.manager.resolve_addresses('example.com')

    def test_dns_failure_precedes_snapshot_and_apt(self):
        state = sample_state()
        with patch.object(self.manager, 'preflight'), \
                patch.object(self.manager, 'migrate', return_value=state), \
                patch.object(self.manager, 'prompt', side_effect=lambda label, default='': default), \
                patch.object(self.manager, 'dns_precheck', side_effect=ValueError('DNS mismatch')), \
                patch.object(self.manager, 'snapshot') as snapshot, \
                patch.object(self.manager, 'apt') as apt:
            with self.assertRaisesRegex(ValueError, 'DNS mismatch'):
                self.manager.install(types.SimpleNamespace(version=None, adopt_caddy=False))
        snapshot.assert_not_called()
        apt.assert_not_called()

    def test_missing_unit_is_not_an_error_but_permission_failure_is(self):
        with patch.object(self.manager, 'run', return_value=subprocess.CompletedProcess(
                [], 1, stdout='not-found\n', stderr='')):
            self.assertFalse(self.manager.unit_exists('missing.service'))
        with patch.object(self.manager, 'run', return_value=subprocess.CompletedProcess(
                [], 1, stdout='', stderr='Access denied')):
            with self.assertRaisesRegex(ValueError, 'Access denied'):
                self.manager.unit_exists('caddy')

    def restore_fixture(self, active=False, enabled=False):
        manager = self.manager
        manager.BACKUPS = self.root / 'backups'
        manager.BASE = self.root / 'managed'
        manager.BBR_FILE = self.root / 'bbr'
        manager.WEB = self.root / 'web'
        manager.MANAGED = [manager.BASE]
        manager.BASE.write_text('current files')
        target = manager.BACKUPS / 'test'
        target.mkdir(parents=True)
        (target / '0').write_text('original files')
        manager.jwrite(target / 'manifest.json', dict(format=1, paths=[
            dict(path=str(manager.BASE), item='0', exists=True)],
            services={'caddy': dict(active=active, enabled=enabled)}))

        def execute(*args, **kwargs):
            if args[0] == 'cp':
                shutil.copy2(args[3], args[4])
            return subprocess.CompletedProcess(args, 0, stdout='', stderr='')
        manager.run = execute
        return target

    def test_restore_missing_units_is_quiet_and_restores_files(self):
        target = self.restore_fixture()
        with patch.object(self.manager, 'unit_exists', return_value=False), \
                patch.object(self.manager, 'run', wraps=self.manager.run) as run:
            self.manager.restore(target)
        self.assertEqual(self.manager.BASE.read_text(), 'original files')
        self.assertFalse(any(call.args[:2] == ('systemctl', 'stop') for call in run.call_args_list))
        self.assertIn('重跑可直接复用', self.messages[-1])

    def test_restore_stop_failure_preserves_current_files(self):
        target = self.restore_fixture()

        def fail_stop(*args, **kwargs):
            raise subprocess.CalledProcessError(1, args, stderr='Access denied')
        with patch.object(self.manager, 'unit_exists', return_value=True), \
                patch.object(self.manager, 'run', side_effect=fail_stop):
            with self.assertRaises(subprocess.CalledProcessError):
                self.manager.restore(target)
        self.assertEqual(self.manager.BASE.read_text(), 'current files')
        self.assertFalse(any('已恢复' in message for message in self.messages))

    def test_restore_missing_previously_active_service_is_failure(self):
        target = self.restore_fixture(active=True, enabled=True)
        with patch.object(self.manager, 'unit_exists', return_value=False):
            with self.assertRaisesRegex(ValueError, '原服务 caddy 缺失'):
                self.manager.restore(target)

    def test_restore_unexpected_active_service_is_not_success(self):
        target = self.restore_fixture()
        with patch.object(self.manager, 'unit_exists', return_value=True), \
                patch.object(self.manager, 'status', side_effect=lambda unit, kind='is-active': kind == 'is-active'):
            with self.assertRaisesRegex(ValueError, '未恢复原启用/运行状态'):
                self.manager.restore(target)
        self.assertFalse(any('已恢复' in message for message in self.messages))

    def test_restore_enable_failure_is_not_ignored(self):
        target = self.restore_fixture(enabled=True)
        original_run = self.manager.run

        def execute(*args, **kwargs):
            if args[:2] == ('systemctl', 'enable'):
                raise subprocess.CalledProcessError(1, args, stderr='enable denied')
            return original_run(*args, **kwargs)
        with patch.object(self.manager, 'unit_exists', return_value=True), \
                patch.object(self.manager, 'status', return_value=False), \
                patch.object(self.manager, 'run', side_effect=execute):
            with self.assertRaises(subprocess.CalledProcessError):
                self.manager.restore(target)
        self.assertFalse(any('已恢复' in message for message in self.messages))

    def test_rollback_failure_preserves_original_cause_and_backup(self):
        with patch.object(self.manager, 'restore', side_effect=ValueError('service restore failed')):
            with self.assertRaises(RuntimeError) as caught:
                self.manager.rollback_after_failure('/backup/path', ValueError('APT lock timeout'))
        message = str(caught.exception)
        for expected in ('APT lock timeout', 'service restore failed', '/backup/path'):
            self.assertIn(expected, message)

    def test_certificate_timeout_contains_caddy_errors(self):
        with patch.object(self.manager, 'find_cert', side_effect=ValueError('not ready')), \
                patch.object(self.manager, 'status', return_value=True), \
                patch.object(self.manager, 'run', return_value=subprocess.CompletedProcess(
                    [], 0, stdout='ACME challenge failed: connection refused', stderr='')), \
                patch.object(self.manager.time, 'monotonic', side_effect=lambda: self.clock), \
                patch.object(self.manager.time, 'sleep', side_effect=self.sleep):
            with self.assertRaisesRegex(ValueError, 'connection refused'):
                self.manager.wait_for_certificate('example.com', timeout=6)
        self.assertEqual(self.clock, 6)

    def test_stopped_caddy_fails_without_waiting_full_timeout(self):
        with patch.object(self.manager, 'find_cert', side_effect=ValueError('not ready')), \
                patch.object(self.manager, 'status', return_value=False), \
                patch.object(self.manager, 'run', return_value=subprocess.CompletedProcess(
                    [], 0, stdout='caddy failed to start', stderr='')), \
                patch.object(self.manager.time, 'sleep') as sleep:
            with self.assertRaisesRegex(ValueError, 'Caddy 服务已停止'):
                self.manager.wait_for_certificate('example.com')
        sleep.assert_not_called()

    def test_ready_certificate_does_not_read_journal(self):
        with patch.object(self.manager, 'find_cert', return_value=('cert', 'key')), \
                patch.object(self.manager, 'run') as run:
            self.manager.wait_for_certificate('example.com')
        run.assert_not_called()

    def test_diagnostics_redact_repository_credentials(self):
        text = self.manager.diagnostic_tail('E: failed https://user:password@repo.example.com/pkg')
        self.assertNotIn('password', text)
        self.assertIn('https://***@repo.example.com/pkg', text)


if __name__ == '__main__':
    unittest.main()
