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


if __name__ == '__main__':
    unittest.main()
