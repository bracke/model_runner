"""Install ordering for the enrolled user units. Only systemd runs the workflow.

Stop and disable the four OLD_TIMERS, let outstanding work finish, then run
python3 -B serial_schedule.py ~/.config/systemd/user and systemctl --user
daemon-reload. Enable and start quality-manager-cycle.timer. Re-render after
upgrading the assessment driver. The driver must support --settle.
Keep the system assessment worker enabled.
"""
from pathlib import Path
import os
import sys
import tempfile

QM = "quality-manager-"
PROJECTS = ("ada_quality", "ada_quality_summary", "improve", "model_runner", "quality_manager")
STAGES = [
    QM + "prepare", QM + "automatic",
    "improve-coverage-candidate", "improve-coverage-verify", QM + "audit-release",
    *(QM + "low-risk-" + name for name in PROJECTS),
    *(QM + "audit-" + action for action in ("plan", "publish", "execute", "measure", "qualify")),
    QM + "integration", QM + "repair-publish", QM + "repair-execute", QM + "repair-check",
]
OLD_TIMERS = [name + ".timer" for name in
              (QM + "automatic", QM + "prepare", QM + "integration", "improve-coverage-candidate")]


def render(root):
    # Request every stage in one transaction. Wants keeps an ineligible project
    # from cancelling later projects. After includes all predecessors so a
    # skipped condition cannot leave a gap in the ordering.
    files = {}
    earlier = []
    for stage in STAGES:
        unit = stage + ".service"
        if not (root / unit).is_file():
            raise ValueError(f"Missing stage {unit}")
        if stage.startswith("improve-coverage-"):
            # Migrate old installations whose reverse edge would create a cycle.
            files[unit] = (root / unit).read_text().replace(
                "Before=quality-manager-automatic.service\n", "After=quality-manager-automatic.service\n")
        config = "[Unit]\n"
        if earlier:
            config += "After=" + " ".join(earlier) + "\n"
        if stage != QM + "automatic":
            # A surviving worker request belongs exclusively to assessment
            # recovery, even when the system timer reactivates the worker.
            for request in ("intent.json", "request.json"):
                config += "ConditionPathExists=!%h/.local/share/quality-manager/state/supervision/" + request + "\n"
        files[unit + ".d/99-serial.conf"] = config
        earlier.append(unit)

    # Disable the old success fan-out and the driver's parallel handoff.
    # Preserve the installed executable, profile pins and recovery commands.
    auto = QM + "automatic.service"
    lines = (root / auto).read_text().splitlines()
    if not any(line.startswith("ExecStart=") and
               (" --parallel " in line or " --dispatch " in line) for line in lines):
        raise ValueError("unrecognized assessment driver")
    files[auto] = "".join(line.replace(" --parallel ", " --dispatch ") + "\n"
                          for line in lines if not line.startswith("OnSuccess=")
                          and not (line.startswith("ExecStartPost=") and " --drain " in line))
    # Reuse the dispatch lock, driver and profile exactly. Preparation itself
    # runs outside the lock after pending failure receipts have been checked.
    commands = [line for line in files[auto].splitlines()
                if line.startswith("ExecStart=/usr/bin/flock ") and
                "%t/quality-manager-coordinator.lock " in line and " --dispatch " in line]
    if len(commands) != 1:
        raise ValueError("expected one locked assessment dispatch")
    settle = commands[0].replace("ExecStart=", "ExecStartPre=", 1).replace(" --dispatch ", " --settle ", 1)
    files[QM + "prepare.service.d/98-settlement.conf"] = (
        "[Service]\nTimeoutStartSec=6h15min\n" + settle + "\n")
    handoff = auto + ".d/70-repair-handoff.conf"
    files[handoff] = (Path(__file__).parent / "quality-manager-repair-handoff.conf").read_text()
    retry = QM + "retry@.timer"
    template = (root / retry).read_text()
    if "Unit=%i.service\n" not in template and "Unit=quality-manager-cycle.service\n" not in template:
        raise ValueError("unrecognized retry target")
    files[retry] = template.replace("Unit=%i.service\n", "Unit=quality-manager-cycle.service\n")
    units = " ".join(earlier)
    files[QM + "pass.service"] = (
        "[Unit]\nDescription=Wait for all ordered quality stages\n"
        f"Wants={units}\nAfter={units}\n[Service]\nType=oneshot\nExecStart=/usr/bin/true\n")
    # Keep one service activating until the entire transaction settles. A retry
    # during the pass joins this job instead of starting another transaction.
    files[QM + "cycle.service"] = f"""[Unit]
Description=Run one serial quality cycle
After={units}
ConditionPathExists=%h/.config/quality-manager/automatic/enabled

[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStart=/usr/bin/systemctl --user start quality-manager-pass.service
"""
    files[QM + "cycle.timer"] = """[Unit]
Description=Schedule the next quality cycle after the preceding cycle finishes

[Timer]
OnActiveSec=15s
OnUnitInactiveSec=5min
AccuracySec=5s

[Install]
WantedBy=timers.target
"""
    return files


def install(directory):
    changes = render(directory)
    for name in changes:
        path = directory / name
        if path.is_symlink() or path.parent.is_symlink():
            raise ValueError(f"Unexpected symlink {path}")
    for name, content in changes.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists() or path.read_text() != content:
            with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as out:
                try:
                    out.write(content)
                    out.close()
                    os.replace(out.name, path)
                finally:
                    Path(out.name).unlink(missing_ok=True)


if __name__ == "__main__":
    install(Path(sys.argv[1]))
