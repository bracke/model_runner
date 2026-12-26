"""Run via tools/phase12-run with python3 -B."""
from pathlib import Path
import runpy
import tempfile
import unittest

from serial_schedule import PROJECTS, QM, repair_tools

adapter = runpy.run_path(str(Path(__file__).parent / 'repair-tools/alr'))


class RepairTools(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.project = self.root / 'portfolio' / 'app'
        self.work = self.project / '.model_runner/workspaces/WS-000001/tree'
        self.work.mkdir(parents=True)
        self.scratch = self.root / 'scratch'
        self.scratch.mkdir()
        self.manifest('../dep')

    def manifest(self, pin):
        for directory in [self.project, self.work]:
            (directory / 'alire.toml').write_text('[[pins]]\ndep = { path = "' + pin + '" }\n')

    def stage(self):
        return adapter['stage'](self.project, self.work, self.scratch)

    def test_candidate_and_transitive_pins(self):
        dep = self.project.parent / 'dep'
        dep.mkdir()
        (dep / 'alire.toml').write_text('[[pins]]\nnext = { path = "../next" }\n')
        other = self.project.parent / 'next'
        other.mkdir()
        (other / 'alire.toml').write_text('[[pins]]\ndep = { path = "../dep" }\n')
        (self.project / 'main.adb').write_text('original')
        (self.work / 'main.adb').write_text('repaired')
        (self.work / '.git').write_text('private')
        target = self.stage()
        self.assertEqual((target / 'main.adb').read_text(), 'repaired')
        self.assertFalse((target / '.git').exists())
        (target.parent / 'next/alire.toml').write_text('generated')
        self.assertNotEqual((other / 'alire.toml').read_text(), 'generated')

    def test_changed_manifest(self):
        (self.work / 'alire.toml').write_text('')
        with self.assertRaisesRegex(ValueError, 'manifest differs'):
            self.stage()

    def test_outside_pin(self):
        self.manifest('../../outside')
        with self.assertRaisesRegex(ValueError, 'unsafe local pin'):
            self.stage()

    def test_symlink_pin(self):
        (self.project.parent / 'dep').symlink_to(self.root)
        with self.assertRaisesRegex(ValueError, 'unsafe local pin'):
            self.stage()

    def test_scoped_launcher(self):
        for name in PROJECTS:
            (self.root / (QM + 'low-risk-' + name + '.service')).write_text(
                'ExecCondition=alr --version\n'
                'ExecStart=/usr/bin/flock %t/quality-manager-coordinator.lock driver --execute-approved args\n')
        name, data, changes = repair_tools(self.root)
        self.assertTrue(data.startswith(b'#!/usr/bin/python3 -I'))
        for unit, content in changes.items():
            self.assertTrue(content.startswith('ExecCondition=alr --version\n'))
            self.assertIn(name + ':${PATH}" driver --execute-approved', content)
            (self.root / unit).write_text(content)
        self.assertEqual(repair_tools(self.root)[2], changes)


if __name__ == '__main__':
    unittest.main()
