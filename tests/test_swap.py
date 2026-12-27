import contextlib
import io
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch
from unittest.mock import mock_open

from test_deployment import load_manager


class SwapTests(unittest.TestCase):
    def setUp(self):
        self.manager = load_manager()
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        m = self.manager
        m.SWAP_DIR = self.root / 'managed'
        m.SWAP_FILE = m.SWAP_DIR / 'swapfile'
        m.SWAP_OLD = m.SWAP_DIR / 'swapfile.previous'
        m.SWAP_STATE = m.SWAP_DIR / 'state.json'
        m.FSTAB = self.root / 'fstab'
        m.PROC_SWAPS = self.root / 'proc-swaps'
        m.MEMINFO = self.root / 'meminfo'
        m.SWAPPINESS = self.root / 'swappiness'
        self.fstab = '# original\nUUID=root / ext4 defaults 0 1\n/other-swap none swap sw 0 0\n'
        m.FSTAB.write_text(self.fstab)
        m.SWAPPINESS.write_text('60\n')
        self.memory(available=768)
        self.active = {'/other-swap': dict(size=2 * 1024 * m.MIB, used=10 * m.MIB)}
        self.sync_swaps()
        self.calls = []
        self.messages = []
        self.failure = None
        self.filesystem = 'ext4'
        self.free = 10 * 1024 * m.MIB
        m.log = self.messages.append
        m.system_preflight = lambda: None
        m.swap_guard = lambda: None
        self.original_identity = m.swap_identity

        def identity(path, expected=None, partial=False):
            real = path.lstat()
            # The transaction tests model root-owned Linux files on Windows.
            # Separate tests below exercise the actual permission/link checks.
            info = types.SimpleNamespace(st_mode=stat.S_IFREG | 0o600, st_nlink=real.st_nlink,
                st_uid=0, st_dev=real.st_dev, st_ino=real.st_ino, st_size=real.st_size)
            with patch.object(Path, 'lstat', return_value=info):
                return self.original_identity(path, expected, partial)
        m.swap_identity = identity
        m.run = self.execute
        self.addCleanup(patch.stopall)
        patch.object(m.shutil, 'which', return_value='/usr/bin/tool').start()
        patch.object(m.shutil, 'disk_usage', side_effect=lambda path: types.SimpleNamespace(free=self.free)).start()
        patch.object(m.os, 'chown', create=True).start()

    def memory(self, available):
        self.manager.MEMINFO.write_text(f'MemTotal: 1048576 kB\nMemAvailable: {available * 1024} kB\n')

    def sync_swaps(self):
        text = 'Filename Type Size Used Priority\n'
        for name, item in self.active.items():
            name = name.replace(' ', '\\040')
            text += f'{name} file {item["size"] // 1024} {item["used"] // 1024} -2\n'
        self.manager.PROC_SWAPS.write_text(text)

    def execute(self, *args, **kwargs):
        m = self.manager
        self.calls.append(tuple(str(arg) for arg in args))
        if args[0] == self.failure:
            self.failure = None
            if args[0] == 'dd':
                with m.SWAP_FILE.open('r+b') as output:
                    output.truncate(m.MIB)
            raise subprocess.CalledProcessError(2, args, stderr='simulated ' + args[0] + ' failure')
        if args[0] == 'findmnt':
            return subprocess.CompletedProcess(args, 0, stdout=self.filesystem, stderr='')
        if args[0] == 'dd':
            count = int(next(value.split('=', 1)[1] for value in args if str(value).startswith('count=')))
            # Sparse allocation is used only by this simulator, never production.
            with m.SWAP_FILE.open('r+b') as output:
                output.truncate(count * m.MIB)
        if args[0] == 'swapon':
            name = str(args[-1])
            self.active[name] = dict(size=Path(name).stat().st_size - 4096, used=0)
            self.sync_swaps()
        if args[0] == 'swapoff':
            self.active.pop(str(args[-1]), None)
            self.sync_swaps()
        return subprocess.CompletedProcess(args, 0, stdout='', stderr='')

    def manage(self, action, size=None, yes=True):
        self.manager.swap_manage(types.SimpleNamespace(swap_action=action, size=size, yes=yes))

    def add(self):
        self.manage('add', '128M')

    def test_size_units_and_limits(self):
        m = self.manager
        self.assertEqual(m.swap_size('1G'), 1024 * m.MIB)
        self.assertEqual(m.swap_size('512MiB'), 512 * m.MIB)
        for value in ('0G', '127M', '65G', '1.5G', '-1G', '1G;reboot', '100'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                m.swap_size(value)

    def test_status_is_read_only_and_displays_other_swap(self):
        self.manage('status')
        self.assertEqual(self.calls, [])
        self.assertFalse(self.manager.SWAP_DIR.exists())
        self.assertTrue(any('/other-swap' in line for line in self.messages))

    def test_create_preserves_other_swap_and_persists_one_entry(self):
        self.add()
        m = self.manager
        self.assertIn('/other-swap', self.active)
        self.assertIn(str(m.SWAP_FILE), self.active)
        self.assertEqual(m.load(m.SWAP_STATE)['phase'], 'ready')
        self.assertEqual(m.FSTAB.read_text().count(m.SWAP_MARKER), 1)
        self.assertTrue(m.FSTAB.read_text().startswith(self.fstab))
        self.assertEqual(m.SWAPPINESS.read_text(), '60\n')
        self.assertFalse(any('restart' in call or '-a' in call for call in self.calls))

    def test_duplicate_create_is_refused(self):
        self.add()
        before = self.manager.SWAP_STATE.read_bytes()
        with self.assertRaisesRegex(ValueError, '已存在'):
            self.add()
        self.assertEqual(self.manager.SWAP_STATE.read_bytes(), before)

    def test_unknown_existing_file_is_not_overwritten(self):
        m = self.manager
        m.SWAP_DIR.mkdir()
        m.SWAP_FILE.write_text('user data')
        with self.assertRaisesRegex(ValueError, '已存在'):
            self.add()
        self.assertEqual(m.SWAP_FILE.read_text(), 'user data')

    def test_missing_state_does_not_adopt_fstab_marker(self):
        m = self.manager
        m.FSTAB.write_text(m.swap_fstab_text(True)[1])
        with self.assertRaisesRegex(ValueError, '归属状态缺失'):
            self.add()

    def test_filesystem_and_disk_checks_precede_creation(self):
        self.filesystem = 'btrfs'
        with self.assertRaisesRegex(ValueError, 'ext4/XFS'):
            self.add()
        self.assertFalse(self.manager.SWAP_DIR.exists())
        self.filesystem = 'ext4'
        self.free = 600 * self.manager.MIB
        with self.assertRaisesRegex(ValueError, '磁盘空间不足'):
            self.add()
        self.assertFalse(self.manager.SWAP_DIR.exists())

    def test_confirmation_cancel_does_not_create_swap(self):
        with patch.object(self.manager, 'yes', return_value=False):
            self.manage('add', '128M', yes=False)
        self.assertFalse(self.manager.SWAP_DIR.exists())

    def test_resize_grows_then_shrinks_and_retains_other_swap(self):
        self.add()
        self.manage('resize', '256M')
        self.assertEqual(self.manager.SWAP_FILE.stat().st_size, 256 * self.manager.MIB)
        self.manage('resize', '128M')
        self.assertEqual(self.manager.SWAP_FILE.stat().st_size, 128 * self.manager.MIB)
        self.assertFalse(self.manager.SWAP_OLD.exists())
        self.assertIn('/other-swap', self.active)
        self.assertEqual(self.manager.FSTAB.read_text().count(self.manager.SWAP_MARKER), 1)

    def test_resize_same_size_does_not_stop_swap(self):
        self.add()
        self.calls.clear()
        self.manage('resize', '128M')
        self.assertFalse(any(call[0] == 'swapoff' for call in self.calls))

    def test_resize_and_remove_refuse_low_memory_before_swapoff(self):
        self.add()
        self.active[str(self.manager.SWAP_FILE)]['used'] = 64 * self.manager.MIB
        self.sync_swaps()
        self.memory(available=160)
        self.calls.clear()
        for action, size in [('resize', '256M'), ('remove', None)]:
            with self.subTest(action=action), self.assertRaisesRegex(ValueError, '可用内存不足'):
                self.manage(action, size)
        self.assertFalse(any(call[0] == 'swapoff' for call in self.calls))
        self.assertIn(str(self.manager.SWAP_FILE), self.active)

    def test_remove_preserves_all_unrelated_fstab_and_swap(self):
        self.add()
        self.manager.FSTAB.write_text(self.manager.FSTAB.read_text() + '# later user entry\n')
        self.manage('remove')
        self.assertEqual(self.manager.FSTAB.read_text(), self.fstab + '# later user entry\n')
        self.assertFalse(self.manager.SWAP_FILE.exists())
        self.assertFalse(self.manager.SWAP_STATE.exists())
        self.assertEqual(set(self.active), {'/other-swap'})

    def test_unknown_swap_is_not_removed(self):
        with self.assertRaisesRegex(ValueError, '没有本脚本管理'):
            self.manage('remove')
        self.assertEqual(set(self.active), {'/other-swap'})

    def test_modified_fstab_entry_is_refused_before_stop(self):
        self.add()
        m = self.manager
        m.FSTAB.write_text(m.FSTAB.read_text().replace('sw,nofail', 'sw,pri=100'))
        self.calls.clear()
        with self.assertRaisesRegex(ValueError, '人工或其他工具'):
            self.manage('remove')
        self.assertFalse(any(call[0] == 'swapoff' for call in self.calls))

    def test_replaced_file_is_not_deleted(self):
        self.add()
        m = self.manager
        m.SWAP_FILE.rename(self.root / 'saved-original')
        m.SWAP_FILE.write_text('unrelated replacement')
        with self.assertRaisesRegex(ValueError, '替换或修改'):
            self.manage('remove')
        self.assertEqual(m.SWAP_FILE.read_text(), 'unrelated replacement')

    def test_missing_ready_file_identity_is_rejected(self):
        self.add()
        m = self.manager
        state = m.load(m.SWAP_STATE)
        state['new'] = None
        m.jwrite(m.SWAP_STATE, state)
        with self.assertRaisesRegex(ValueError, '归属记录'):
            self.manage('remove')

    def test_create_failure_restores_absence(self):
        for command in ('dd', 'mkswap', 'swapon', 'systemctl'):
            with self.subTest(command=command):
                self.failure = command
                with self.assertRaises(subprocess.CalledProcessError):
                    self.add()
                self.assertFalse(self.manager.SWAP_FILE.exists())
                self.assertFalse(self.manager.SWAP_STATE.exists())
                self.assertEqual(self.manager.FSTAB.read_text(), self.fstab)
                self.assertEqual(set(self.active), {'/other-swap'})

    def test_resize_failures_restore_original_inode_size_and_activity(self):
        self.add()
        before = self.manager.SWAP_FILE.stat().st_ino
        for command in ('swapoff', 'dd', 'mkswap', 'swapon'):
            with self.subTest(command=command):
                self.failure = command
                with self.assertRaises(subprocess.CalledProcessError):
                    self.manage('resize', '256M')
                self.assertEqual(self.manager.SWAP_FILE.stat().st_ino, before)
                self.assertEqual(self.manager.SWAP_FILE.stat().st_size, 128 * self.manager.MIB)
                self.assertIn(str(self.manager.SWAP_FILE), self.active)
                self.assertFalse(self.manager.SWAP_OLD.exists())
                self.assertEqual(self.manager.load(self.manager.SWAP_STATE)['phase'], 'ready')

    def test_remove_failure_restores_file_and_persistence(self):
        self.add()
        self.failure = 'systemctl'
        with self.assertRaises(subprocess.CalledProcessError):
            self.manage('remove')
        self.assertTrue(self.manager.SWAP_FILE.exists())
        self.assertIn(str(self.manager.SWAP_FILE), self.active)
        self.assertIn(self.manager.SWAP_MARKER, self.manager.FSTAB.read_text())

    def test_failed_delete_keeps_originally_inactive_swap_inactive(self):
        self.add()
        m = self.manager
        m.swap_off(m.SWAP_FILE)
        self.failure = 'systemctl'
        with self.assertRaises(subprocess.CalledProcessError):
            self.manage('remove')
        self.assertNotIn(str(m.SWAP_FILE), self.active)
        self.assertTrue(m.SWAP_FILE.exists())

    def test_recovery_failure_keeps_old_file_and_can_be_retried(self):
        self.add()
        m = self.manager
        inode = m.SWAP_FILE.stat().st_ino
        execute = m.run

        def fail_swapon(*args, **kwargs):
            if args[0] == 'swapon':
                raise subprocess.CalledProcessError(1, args, stderr='memory pressure')
            return execute(*args, **kwargs)
        with patch.object(m, 'run', side_effect=fail_swapon):
            with self.assertRaisesRegex(RuntimeError, '恢复未完成'):
                self.manage('resize', '256M')
        self.assertEqual(m.SWAP_FILE.stat().st_ino, inode)
        self.assertEqual(m.load(m.SWAP_STATE)['phase'], 'resizing')
        self.manage('recover')
        self.assertEqual(m.load(m.SWAP_STATE)['phase'], 'ready')
        self.assertIn(str(m.SWAP_FILE), self.active)

    def test_fstab_concurrent_change_aborts_before_write(self):
        m = self.manager
        with patch.object(Path, 'read_text', side_effect=[self.fstab, self.fstab + '# concurrent\n']):
            with self.assertRaisesRegex(ValueError, '并发修改'):
                m.swap_fstab(True)
        self.assertEqual(m.FSTAB.read_text(), self.fstab)

    def test_duplicate_managed_fstab_entry_is_not_silently_fixed(self):
        self.add()
        m = self.manager
        entry = next(line for line in m.FSTAB.read_text().splitlines() if m.SWAP_MARKER in line)
        m.FSTAB.write_text(m.FSTAB.read_text() + entry + '\n')
        self.calls.clear()
        with self.assertRaisesRegex(ValueError, '重复'):
            self.manage('remove')
        self.assertEqual(self.calls, [])

    def test_menu_defaults_to_exit_and_does_not_create(self):
        with patch.object(self.manager, 'prompt', return_value='0'):
            self.manage(None)
        self.assertFalse(self.manager.SWAP_DIR.exists())

    def test_status_displays_persistence_without_changing_files(self):
        self.add()
        m = self.manager
        before = (m.SWAP_STATE.read_bytes(), m.FSTAB.read_bytes())
        self.messages.clear()
        self.manage('status')
        self.assertTrue(any('已配置开机启用' in line for line in self.messages))
        self.assertEqual((m.SWAP_STATE.read_bytes(), m.FSTAB.read_bytes()), before)

    def test_cli_dispatches_swap_without_installing_node(self):
        m = self.manager
        lock = types.SimpleNamespace(LOCK_EX=1, LOCK_NB=2, flock=lambda *args: None)
        with patch.object(m.sys, 'argv', ['manager', 'swap', 'status']), \
                patch.object(m.os, 'geteuid', return_value=0, create=True), \
                patch.object(m, 'fcntl', lock, create=True), \
                patch.object(m, 'open', mock_open(), create=True), \
                patch.object(m, 'swap_manage') as manage, patch.object(m, 'install') as install:
            m.main()
        self.assertEqual(manage.call_args.args[0].swap_action, 'status')
        install.assert_not_called()

    def test_cli_rejects_swap_flags_for_install_and_status(self):
        m = self.manager
        for args in (['install', '--size', '1G'], ['swap', 'status', '--size', '1G']):
            with self.subTest(args=args), patch.object(m.sys, 'argv', ['manager'] + args), \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as caught:
                m.main()
            self.assertEqual(caught.exception.code, 2)

    def test_swap_directory_symlink_is_rejected(self):
        m = load_manager()
        with patch.object(Path, 'is_symlink', side_effect=lambda: True), self.assertRaisesRegex(ValueError, '符号链接'):
            m.swap_guard()

    def test_recovery_does_not_delete_file_with_unknown_identity(self):
        m = self.manager
        m.SWAP_DIR.mkdir()
        m.SWAP_FILE.write_text('unknown data')
        m.jwrite(m.SWAP_STATE, dict(format=1, owner='sb-v52-swap', phase='creating',
                                  old=None, new=None, was_active=False))
        with self.assertRaisesRegex(ValueError, '无法确认归属'):
            m.swap_recover()
        self.assertEqual(m.SWAP_FILE.read_text(), 'unknown data')

    def test_standalone_swap_does_not_read_proxy_state(self):
        self.manager.STATE = self.root / 'not-installed' / 'state.json'
        self.add()
        self.assertFalse(self.manager.STATE.exists())

    def test_managed_file_is_never_unlinked_while_active(self):
        self.add()
        m = self.manager
        identity = m.load(m.SWAP_STATE)['new']
        with self.assertRaisesRegex(ValueError, '仍在使用'):
            m.swap_remove_file(m.SWAP_FILE, identity)
        self.assertTrue(m.SWAP_FILE.exists())

    def test_recover_interrupted_resize_before_or_after_replacement_allocation(self):
        self.add()
        m = self.manager
        for allocated in (False, True):
            with self.subTest(allocated=allocated):
                old = m.load(m.SWAP_STATE)['new']
                journal = dict(format=1, owner='sb-v52-swap', phase='resizing',
                               old=old, new=None, was_active=True)
                m.jwrite(m.SWAP_STATE, journal)
                m.swap_off(m.SWAP_FILE)
                os.replace(m.SWAP_FILE, m.SWAP_OLD)
                if allocated:
                    m.SWAP_FILE.write_bytes(b'partial replacement')
                    journal['new'] = dict(m.swap_identity(m.SWAP_FILE), size=256 * m.MIB)
                    m.jwrite(m.SWAP_STATE, journal)
                m.swap_recover()
                self.assertEqual(m.SWAP_FILE.stat().st_size, 128 * m.MIB)
                self.assertIn(str(m.SWAP_FILE), self.active)

    def test_recovery_is_repeatable_after_partial_cleanup(self):
        m = self.manager
        m.SWAP_DIR.mkdir()
        m.jwrite(m.SWAP_STATE, dict(format=1, owner='sb-v52-swap', phase='creating',
            old=None, new=dict(device=1, inode=2, size=128 * m.MIB), was_active=False))
        m.swap_recover()
        m.swap_recover()
        self.assertFalse(m.SWAP_STATE.exists())

    def test_ready_recovery_reactivates_managed_swap(self):
        self.add()
        self.manager.swap_off(self.manager.SWAP_FILE)
        self.manage('recover')
        self.assertIn(str(self.manager.SWAP_FILE), self.active)

    def test_file_ownership_checks_reject_nonregular_links_and_permissions(self):
        m = self.manager
        for mode, links, uid in [(stat.S_IFLNK | 0o600, 1, 0),
                                 (stat.S_IFREG | 0o600, 2, 0),
                                 (stat.S_IFREG | 0o644, 1, 0),
                                 (stat.S_IFREG | 0o600, 1, 1000)]:
            info = types.SimpleNamespace(st_mode=mode, st_nlink=links, st_uid=uid,
                                        st_dev=1, st_ino=2, st_size=128 * m.MIB)
            with self.subTest(mode=mode, links=links, uid=uid), \
                    patch.object(Path, 'lstat', return_value=info), self.assertRaises(ValueError):
                self.original_identity(m.SWAP_FILE)

    def test_proc_swap_names_with_spaces_are_decoded(self):
        self.active['/user swap'] = dict(size=128 * self.manager.MIB, used=0)
        self.sync_swaps()
        self.assertIn('/user swap', self.manager.active_swaps())


if __name__ == '__main__':
    unittest.main()
