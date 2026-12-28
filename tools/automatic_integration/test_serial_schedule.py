"""Run under tools/phase12-run with an isolated user-unit directory."""
import tempfile
import unittest
from pathlib import Path

from serial_schedule import QM, STAGES, install


class Schedule(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for stage in STAGES:
            (self.root / (stage + ".service")).touch()
        (self.root / "improve-coverage-candidate.service").write_text(
            "[Unit]\nBefore=quality-manager-automatic.service\n")
        self.auto = self.root / (QM + "automatic.service")
        self.auto.write_text("[Unit]\nOnSuccess=other.service\n[Service]\n"
                             "ExecStart=/usr/bin/flock -w 1800 -o %t/quality-manager-coordinator.lock driver --parallel profile pin\n"
                             "ExecStartPost=driver --drain profile pin\n"
                             "ExecStopPost=driver --recover profile pin\n")
        self.retry = self.root / (QM + "retry@.timer")
        self.retry.write_text("[Timer]\nUnit=%i.service\nOnActiveSec=90s\n")

    def test_order_and_recovery(self):
        install(self.root)
        install(self.root)
        self.assertEqual(self.auto.read_text(), "[Unit]\n[Service]\nExecStart=/usr/bin/flock -w 1800 -o %t/quality-manager-coordinator.lock driver --dispatch profile pin\n"
                         "ExecStopPost=driver --recover profile pin\n")
        pre = (self.root / (QM + "prepare.service.d/98-settlement.conf")).read_text()
        self.assertEqual(pre.count("ExecStartPre="), 1)
        self.assertIn("ExecStartPre=/usr/bin/flock -w 1800 -o %t/quality-manager-coordinator.lock "
                      "driver --settle profile pin\n", pre)
        self.assertIn("Unit=quality-manager-cycle.service\n", self.retry.read_text())
        self.assertIn("After=quality-manager-automatic.service\n",
                      (self.root / "improve-coverage-candidate.service").read_text())
        self.assertLess(STAGES.index(QM + "automatic"), STAGES.index("improve-coverage-candidate"))
        batch = (self.root / "quality-manager-pass.service").read_text()
        previous = []
        for stage in STAGES:
            order = (self.root / (stage + ".service.d/99-serial.conf")).read_text()
            if previous:
                self.assertIn("After=" + " ".join(previous) + "\n", order)
            for request in ("intent.json", "request.json", "grant"):
                guard = "ConditionPathExists=!%h/.local/share/quality-manager/state/supervision/" + request
                self.assertEqual(guard in order.splitlines(), stage != QM + "automatic")
            previous.append(stage + ".service")
        for key in ("After=", "Wants="):
            self.assertIn(key + " ".join(previous) + "\n", batch)
        self.assertEqual(len(set(previous)), 19)

    def test_no_partial_conversion_for_unknown_driver(self):
        self.auto.write_text("ExecStart=other\n")
        with self.assertRaises(ValueError):
            install(self.root)
        self.assertIn("Unit=%i.service", self.retry.read_text())
        self.assertFalse((self.root / "quality-manager-cycle.timer").exists())


if __name__ == "__main__":
    unittest.main()
