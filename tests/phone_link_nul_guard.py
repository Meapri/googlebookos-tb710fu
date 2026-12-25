#!/usr/bin/env python3
"""Check the native and filtered NUL contracts against the actual reducers."""
import json
import subprocess
import unittest

if __package__:
    from . import phone_link_permission_grants_v1 as permissions
else:
    import phone_link_permission_grants_v1 as permissions


ENV = {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'}


class Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        probe = 'BEGIN { print length(sprintf("%c",0)) }'
        cls.native_nul = subprocess.check_output(['awk', probe], env=ENV, timeout=3) == b'1\n'

    def check_reducer(self, kind, version, *, filtered, injected, valid):
        nonce = permissions.N
        args = ['awk', '-v', 'frame_nonce=' + nonce]
        if kind == 'permission_grants':
            args += ['-v', 'expected_package=' + permissions.PKG, '-v', 'owner_user=11']
            text = permissions.block() + 'GB_PHONE_LINK_PERMISSION_END_'
        else:
            text = 'loadInitialFeatureStatus()\nGB_PHONE_LINK_FEATURE_LOG_END_'
        # A truncating awk would see a seemingly valid exit code.
        text += f'V{version} {nonce} 0' + ('\x00PRIVATE' if injected else '') + '\n'
        if filtered or version == 2:
            args += ['-v', 'input_nul_guarded=1']
        script = permissions.SCRIPT.with_name(f'phone_link_{kind}_v{version}.awk')
        args += ['-f', str(script)]
        if filtered:
            args = ['bash', '-o', 'pipefail', '-c', r'''tr '\000' '\r' | "$@"''', 'fixture', *args]
        run = subprocess.run(args, input=text, text=True, capture_output=True, env=ENV, timeout=3)
        self.assertEqual(run.stderr, '')
        self.assertEqual(run.returncode, 0 if valid else 2)
        self.assertNotIn('PRIVATE', run.stdout)
        result = json.loads(run.stdout)
        self.assertIs(result['dump_complete' if kind == 'permission_grants' else 'counts_valid'], valid)
        if not valid:
            self.assertIsNone(result['producer_exit_code'])

    def test_legacy_direct_calls_require_native_nul_support(self):
        for kind in ('feature_log_counts', 'permission_grants'):
            with self.subTest(kind=kind):
                self.check_reducer(kind, 1, filtered=False, injected=False, valid=self.native_nul)
                self.check_reducer(kind, 1, filtered=False, injected=True, valid=False)

    def test_nul_after_valid_exit_code_is_never_a_complete_frame(self):
        for kind in ('feature_log_counts', 'permission_grants'):
            for version in (1, 2):
                with self.subTest(kind=kind, version=version):
                    self.check_reducer(kind, version, filtered=True, injected=True, valid=False)
                    # Preserve the additional native V2 check on binary-safe awk.
                    if version == 2 and self.native_nul:
                        self.check_reducer(kind, version, filtered=False, injected=True, valid=False)


if __name__ == '__main__':
    unittest.main()
