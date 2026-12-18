#!/usr/bin/env python3
"""Check compiler-policy isolation and Go's order-sensitive flag forwarding."""
import importlib.util
import json
import pathlib
import tempfile
import unittest

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
def load_module(name, filename):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


MODULE = load_module('mobile_go', 'mobile-go.py')
BUILD_CLI = load_module('build_cli', 'build-cli.py')
BUILD_DESKTOP = load_module('build_desktop', 'build-desktop.py')
BUILD_MENUBAR = load_module('build_menubar', 'build-menubar.py')


class MobileCompilerPolicyTests(unittest.TestCase):
    def test_host_and_discovery_commands_do_not_read_the_mobile_policy(self):
        for args in [['env', 'GOROOT'], ['version'], ['test', './...'], ['build', './cmd/sakamoto']]:
            self.assertEqual(MODULE.archive_arguments(args, '/not/a/profile'), args)

    def test_archive_receives_the_complete_policy_in_override_order(self):
        profile = SCRIPT_DIR / 'go-size-profile.json'
        flags = json.loads(profile.read_text())['gcflags']
        args = ['build', '-buildmode=c-archive', '-tags=ios', '-o', 'core.a', '.']
        actual = MODULE.archive_arguments(args, profile)
        self.assertEqual(actual, ['build', *['-gcflags=' + f for f in flags], *args[1:]])
        self.assertLess(flags.index('all=-l'), flags.index('std='))
        for package in ['sing-box/route', 'sing-box/protocol', 'sing-tun', 'quic-go', 'tailscale', 'wireguard-go']:
            self.assertIn('github.com/sagernet/' + package + '/...=', flags)

    def test_android_shared_build_preserves_linker_and_feature_flags(self):
        profile = SCRIPT_DIR / 'go-size-profile.json'
        flags = json.loads(profile.read_text())['gcflags']
        args = ['build', '-buildmode=c-shared', '-tags=with_quic,with_wireguard', '-ldflags=-s -w', '-o', 'libbox.so', '.']
        self.assertEqual(MODULE.archive_arguments(args, profile), ['build', *['-gcflags=' + f for f in flags], *args[1:]])

    def test_invalid_archive_policy_fails_instead_of_silently_changing_flags(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'profile.json'
            for value in [{'schema': 2, 'gcflags': []}, {'schema': 1, 'gcflags': ['-l']}, {'schema': 1, 'gcflags': [None]}]:
                path.write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    MODULE.archive_arguments(['build', '-buildmode=c-archive', '.'], path)

    def test_cli_and_rescue_build_commands_receive_compiler_policy(self):
        profile = SCRIPT_DIR / 'go-size-profile.json'
        policy = BUILD_CLI.load_compiler_policy(profile)
        expected_gcflags = ['-gcflags=' + f for f in policy['gcflags']]
        cli_out = pathlib.Path('dist/sakamoto')
        rescue_out = pathlib.Path('dist/sakamoto-rescue')
        self.assertEqual(
            BUILD_CLI.cli_build_command(cli_out, policy['gcflags']),
            ['go', 'build', '-trimpath', '-ldflags=-s -w', *expected_gcflags, '-o', str(cli_out), './cmd/sakamoto'],
        )
        self.assertEqual(
            BUILD_CLI.rescue_build_command(rescue_out, '1.2.3', policy['gcflags']),
            ['go', 'build', '-trimpath', '-ldflags=-s -w -X main.version=1.2.3', *expected_gcflags, '-o', str(rescue_out), './cmd/sakamoto-rescue'],
        )

    def test_desktop_build_commands_receive_compiler_policy(self):
        profile = SCRIPT_DIR / 'go-size-profile.json'
        policy = BUILD_DESKTOP.load_compiler_policy(profile)
        expected_gcflags = ['-gcflags=' + f for f in policy['gcflags']]
        win_out = pathlib.Path('dist/sakamoto-desktop.exe')
        linux_out = pathlib.Path('dist/sakamoto-desktop')
        self.assertEqual(
            BUILD_DESKTOP.desktop_build_command('windows', win_out, policy['gcflags']),
            ['go', 'build', '-trimpath', '-ldflags=-s -w -H=windowsgui', *expected_gcflags, '-o', str(win_out), './cmd/sakamoto-menubar'],
        )
        self.assertEqual(
            BUILD_DESKTOP.desktop_build_command('linux', linux_out, policy['gcflags']),
            ['go', 'build', '-trimpath', '-ldflags=-s -w', *expected_gcflags, '-o', str(linux_out), './cmd/sakamoto-menubar'],
        )

    def test_menubar_build_commands_receive_compiler_policy(self):
        profile = SCRIPT_DIR / 'go-size-profile.json'
        policy = BUILD_MENUBAR.load_compiler_policy(profile)
        expected_gcflags = ['-gcflags=' + f for f in policy['gcflags']]
        menubar_out = pathlib.Path('dist/Sakamoto.app/Contents/MacOS/sakamoto-menubar')
        cli_out = pathlib.Path('dist/Sakamoto.app/Contents/Resources/cli/sakamoto')
        rescue_out = pathlib.Path('dist/Sakamoto.app/Contents/Resources/cli/scripts/sakamoto-rescue')
        self.assertEqual(
            BUILD_MENUBAR.menubar_build_commands(menubar_out, cli_out, rescue_out, '1.2.3', policy['gcflags']),
            (
                ['go', 'build', '-trimpath', '-ldflags=-s -w', *expected_gcflags, '-o', str(menubar_out), './cmd/sakamoto-menubar'],
                ['go', 'build', '-trimpath', '-ldflags=-s -w', *expected_gcflags, '-o', str(cli_out), './cmd/sakamoto'],
                ['go', 'build', '-trimpath', '-ldflags=-s -w -X main.version=1.2.3', *expected_gcflags, '-o', str(rescue_out), './cmd/sakamoto-rescue'],
            ),
        )

    def test_cli_and_desktop_reject_invalid_compiler_policy(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'profile.json'
            for loader in (BUILD_CLI.load_compiler_policy, BUILD_DESKTOP.load_compiler_policy, BUILD_MENUBAR.load_compiler_policy):
                for value in [{'schema': 2, 'gcflags': []}, {'schema': 1, 'gcflags': ['-l']}, {'schema': 1, 'gcflags': 'all=-l'}, ['not-a-dict']]:
                    path.write_text(json.dumps(value))
                    with self.assertRaises(ValueError):
                        loader(path)


if __name__ == '__main__':
    unittest.main()
