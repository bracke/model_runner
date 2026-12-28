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

    def test_observe_old_and_new_consumers(self):
        mains = {'one', 'two', 'other'}
        old = ({'lib': {'mid'}, 'mid': {'one'}}, mains)
        new = ({'lib': {'two'}}, mains)
        select = adapter['impact']
        self.assertEqual(select(old, new, ['src/lib.ads'])[1], {'one', 'two'})
        for change in ['src/renamed.ads', 'alire.toml', 'app.gpr', 'src/foreign.c']:
            self.assertIsNone(select(old, new, ['src/lib.adb', change]))
        self.assertIsNone(select(old, ({}, mains), ['src/lib.adb']))
        self.assertIsNone(select(old, (new[0], {'new'}), ['src/lib.adb']))

    def test_reverse_path_pins(self):
        for name, pin in [('dep', ''), ('other', ''), ('client', '../app')]:
            root = self.project.parent / name
            root.mkdir()
            (root / 'alire.toml').write_text('[[pins]]\nx = { path = "' + pin + '" }\n' if pin else '')
        self.assertEqual(adapter['consumers'](self.project.parent / 'dep', ('client', 'other', 'app')),
                         ['app', 'client'])
        tools = self.project.parent / 'other/tools'
        tools.mkdir()
        (tools / 'check.gpr').write_text('with "client";\nproject Check is end Check;')
        self.assertEqual(adapter['consumers'](self.project.parent / 'dep', ('client', 'other', 'app')),
                         ['app', 'client', 'other'])
        self.manifest('../../outside')
        with self.assertRaises(ValueError):
            adapter['consumers'](self.project, ('app',))

    def test_graph_from_gnat_records(self):
        obj = self.project / 'obj/dev'
        obj.mkdir(parents=True)
        (obj / 'lib.ali').write_text('D lib.adb 123 abc\nD base.ads 123 abc\n')
        binder = obj / 'b__main.ads'
        binder.write_text('--  lib%b\n--  main%b\n--  END ELABORATION ORDER\n')
        graph = adapter['compiler_graph'](self.project)
        self.assertEqual(adapter['impact'](graph, graph, ['src/base.ads'])[1], {'main'})
        binder.write_text('--  main%b\n')
        with self.assertRaisesRegex(ValueError, 'incomplete binder'):
            adapter['compiler_graph'](self.project)

    def test_build_inputs_and_deletions(self):
        for tree in self.project, self.work:
            (tree / 'src').mkdir()
            (tree / 'src/p.adb').write_text('first')
        self.assertEqual(adapter['source_changes'](self.project, self.work), [])
        before = adapter['inventory'](self.work)
        (self.work / 'src/p.adb').write_text('other')
        self.assertNotEqual(before, adapter['inventory'](self.work))
        (self.work / 'src/p.adb').unlink()
        self.assertEqual(adapter['source_changes'](self.project, self.work), ['src/p.adb'])
        self.assertNotEqual(adapter['fingerprint'](['ab', 'c']), adapter['fingerprint'](['a', 'bc']))

    def test_compiler_stops_failed_unit(self):
        (self.work / 'src').mkdir()
        (self.work / 'src/p.adb').write_text('broken')
        (self.work / (self.work.name + '.gpr')).touch()
        driver = self.root / 'alr'
        driver.write_text('#!/bin/sh\nif [ "$2" = exec ]; then echo "p.adb:1:1: error: invalid"; exit 4; fi\n'
                          'if [ "$3" = --stop-after=generation ]; then exit 0; fi\n'
                          'touch unexpected-build\n')
        driver.chmod(0o700)
        import time
        result = adapter['assess_build'](driver, self.project, self.work, 'gnat', time.monotonic_ns())
        self.assertEqual(result, 4)
        self.assertFalse((self.work / 'unexpected-build').exists())
        driver.write_text(driver.read_text().replace('p.adb:1:1: error: invalid', 'missing compiler'))
        self.assertEqual(adapter['assess_build'](driver, self.project, self.work, 'gnat', time.monotonic_ns()), 0)
        self.assertTrue((self.work / 'unexpected-build').exists())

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
