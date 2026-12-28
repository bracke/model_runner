"""Regression cases for repair-only host group and campaign selection."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import repair_feedback as feedback


class Feedback(unittest.TestCase):
    def setUp(self):
        names = ['MAMBA', 'MAMBA2', 'JAMBA', 'RWKV6'] + [f'A{i}' for i in range(28)]
        self.cases = [f'{name}/F{i}' for name in names for i in range(28)]

    def test_checkout_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / 'source'
            staged = Path(tmp) / 'staged'
            path = 'tests/src/text_fuzzing.adb'
            for root in (source, staged):
                (root / path).parent.mkdir(parents=True)
                (root / path).write_text('before')
            def git(*args):
                subprocess.run(['git', '-C', source, '-c', 'core.hooksPath=/dev/null',
                                '-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
                                *args], check=True)
            git('init', '-q')
            git('add', path)
            git('commit', '-qm', 'fixture')
            (source / path).write_text('after')
            self.assertFalse(feedback.changed(source, staged))
            (staged / path).write_text('after')
            self.assertEqual(feedback.changed(source, staged), {path})
            git('add', path)
            self.assertEqual(feedback.changed(source, staged), {path})
            (source / 'tests/src/unknown.adb').touch()
            self.assertFalse(feedback.changed(source, staged))

    def test_inventory(self):
        for bad in (self.cases[:-1], self.cases + [self.cases[0]],
                    self.cases[:-1] + [self.cases[0]], self.cases[:-1] + ['bad']):
            with self.assertRaises(ValueError):
                feedback.inventory(bad)

    def test_selection_does_not_depend_on_order(self):
        paths = ['src/library/model_runner-llama-mamba_batch.adb',
                 'src/library/model_runner-llama-rwkv6_batch.adb']
        selected = feedback.plan(paths, self.cases)
        self.assertEqual(selected, feedback.plan(paths[::-1], self.cases[::-1]))
        self.assertEqual(sum(cmd[0] == 'conformance-case' for cmd in selected), 168)
        self.assertIn(('conformance-case', 'RWKV6/F27', '--arith', 'int8'), selected)
        self.assertIn(('conformance-case', 'JAMBA/F27'), selected)
        self.assertNotIn(('conformance-case', 'MAMBA2/F27'), selected)
        self.assertEqual(selected.count(('test', '--only', feedback.REGRESSION)), 1)
        self.assertEqual(sum(cmd[0] == 'fuzz' for cmd in selected), 1)

    def test_campaigns(self):
        text = 'tests/src/text_fuzzing.adb'
        container = 'tests/src/fuzzing.adb'
        self.assertEqual(feedback.plan([text], []), [feedback.FULL[-1] + ('--text-only',)])
        self.assertEqual(feedback.plan([container], [])[-1], feedback.FULL[-1] + ('--container-only',))
        self.assertEqual(feedback.plan([text, container], [])[-1], feedback.FULL[-1])
        for path in ('tests/src/reference_transformer.adb', 'src/library/model_runner-llama.adb',
                     'tests/src/tiny_model.ads', 'tests/tests.gpr', 'src/shaders/qwen4.comp'):
            self.assertEqual(feedback.plan([text, path], []), feedback.FULL)
        self.assertEqual(feedback.plan([], []), feedback.FULL)

    def test_refuse_misreported_host_groups(self):
        cmd = [('conformance-case', 'MAMBA/F32')]
        for line in ('', 'host case MAMBA/F32 sequences 0\n', 'host case MAMBA2/F32 sequences 4\n',
                     'host case MAMBA/F32 sequences 4\n' * 2):
            with patch('subprocess.check_output', return_value=line), self.assertRaises(ValueError):
                feedback.run(cmd)
