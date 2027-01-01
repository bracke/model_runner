# Development scratch cleanup on Linux

The three layers have separate lifetimes. They require no AI service.

## Project runs

Keep using `tools/phase12/bin/phase12_run` from the repository root for
Phase 12. It already owns a private 6 GiB /tmp and enforces the project
lock and read-only source tree. Do not nest the two launchers.

For other local projects, run a compiled command from the project directory
with the installed launcher. For example, with a configured GPR project

    ~/.local/bin/scratch-guard run gprbuild -P example.gpr

Bubblewrap gives the child a fresh 6 GiB /tmp and sets TMPDIR, TMP, TEMP
and XDG_CACHE_HOME inside it. The working directory stays writable.
The rest of the host filesystem is read-only. The namespace goes away on
success, failure or termination. Only temporary output inside that namespace
disappears. Build products written to the project remain there. Commands
started outside these launchers retain their normal environment.

## Build and test

In `tools/phase12/cleanup` use Alire with GNAT 15.2.1 and GPRbuild.

    alr -n update
    alr -n build

From the repository root run

    tools/phase12/bin/phase12_run "$PWD/tools/phase12/cleanup/bin/scratch_guard" --self-test
    tools/phase12/bin/phase12_run /usr/bin/systemd-tmpfiles --clean "$PWD/tools/phase12/cleanup/tmp.conf"
    tools/phase12/cleanup/bin/scratch_guard --check

The self-test creates fixtures inside the private runtime directory and
advances only the test clock. It exercises both age boundaries, a dry run,
a locked directory, an open file and its release, repository markers,
backups, mixed source and output, hard links and a directory symlink.
The tmpfiles check runs with an empty private /tmp. The last command
previews host candidates without removing anything.

## Hourly cleanup

From the repository root, install as the ordinary user.

    install -Dm755 tools/phase12/cleanup/bin/scratch_guard ~/.local/bin/scratch-guard
    install -Dm644 -t ~/.config/systemd/user tools/phase12/cleanup/model-runner-scratch-clean.service tools/phase12/cleanup/model-runner-scratch-clean.timer
    systemd-analyze --user verify tools/phase12/cleanup/model-runner-scratch-clean.service tools/phase12/cleanup/model-runner-scratch-clean.timer
    systemctl --user daemon-reload
    systemctl --user enable --now model-runner-scratch-clean.timer
    systemctl --user list-timers model-runner-scratch-clean.timer
    journalctl --user -u model-runner-scratch-clean.service -n 20

The timer runs hourly while the user manager runs and catches up after
downtime. Use `systemctl --user disable --now model-runner-scratch-clean.timer`
to stop future passes.

The service runs `--clean` on /tmp as the current user. It considers
ada-quality-stage-, model-runner-build-, phase12- and p12 builds after
24 hours. After 72 hours it considers obj and objects directories in
audiolib-, videolib-, ada-dev-, pv and selected z workspaces. Age uses
the newer of metadata change and modification time. The service removes
only recognized compiler and coverage outputs and empty build directories.
It leaves source, logs, binder source, backups, caches and repositories
in place. A version control marker protects the whole directory,
including clean checkouts and uncommitted changes. Unknown directories
are outside this policy.

The cleaner checks visible process paths in /proc, takes nonblocking
directory locks, stays on one mount, avoids links and rechecks file identity
before unlinking. Process visibility depends on host permissions. For a
long idle job, hold a flock on the workspace directory or add a .keep file.
The journal lists affected workspaces, removal counts and allocated file
bytes. These bytes exclude directory overhead and are not a free-space
measurement. Preview directory counts include currently empty directories.
A real pass can also remove directories emptied by that pass.

## System fallback

On this host the vendor tmp.conf contains one active rule for /tmp.
Check for local overrides before installing. The replacement keeps the
vendor ownership and boot behavior and sets the age to seven days.
The x rules exclude recognized development trees, sessions and backups.
Elsewhere normal tmpfiles timestamp rules apply, without Git inspection.
Keep important work outside /tmp.

    sudo install -o root -g root -m 0644 tools/phase12/cleanup/tmp.conf /etc/tmpfiles.d/tmp.conf
    systemd-tmpfiles --cat-config
    systemctl list-timers systemd-tmpfiles-clean.timer

The existing system timer reads the override on its next pass. No recurring
sudo is needed. To restore the vendor default, remove only the installed
override after confirming it still matches this file.
