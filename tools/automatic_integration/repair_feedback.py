"""Plan host feedback from a checkout diff. No result here is a release receipt."""
from pathlib import Path
import os
import re
import subprocess

CHOOSER = (
    "command line and generation : the shared selector moves, filters, explains and fits its window",
    "command line and generation : Tab at the prompt completes a command, its action and its arguments",
    "command line and generation : the harness's screen takes keys and text whole",
    "speech : what is heard goes in at the cursor, spaced, one line, never as a command",
)
REGRESSION = "gguf container : a mutation campaign produces only controlled outcomes"
# Changes to shared dispatch, references, fixture generators and shape rules
# deliberately have no entry. A mixed change containing one runs the whole gate.
HOST = {
    "src/library/model_runner-llama-mamba_batch.adb": {"MAMBA", "JAMBA"},
    "src/library/model_runner-llama-mamba2_batch.adb": {"MAMBA2"},
    "src/library/model_runner-llama-rwkv6_batch.adb": {"RWKV6"},
}
FULL = [("check",), ("fuzz", "--seed", "1", "--cases", "2000")]


def inventory(lines):
    pairs = [line.split("/") for line in lines]
    if any(len(pair) != 2 or not all(re.fullmatch("[A-Z0-9_]+", v) for v in pair) for pair in pairs):
        raise ValueError("invalid host case")
    arches = {a for a, _ in pairs}
    formats = {f for _, f in pairs}
    expected = {a + "/" + f for a in arches for f in formats}
    if len(arches) != 32 or len(formats) != 28 or len(lines) != len(expected) or set(lines) != expected:
        raise ValueError("incomplete or duplicate host inventory")
    return expected


def plan(changes, lines):
    if not changes:
        return FULL
    groups = set()
    suites = set()
    campaigns = set()
    for path in changes:
        if path in HOST:
            groups.update(HOST[path])
            campaigns.add("container")
        elif path == "src/library/model_runner-cli-choosers.adb":
            suites.update(CHOOSER)
        elif path == "tests/src/text_fuzzing.adb":
            campaigns.add("text")
        elif path == "tests/src/fuzzing.adb":
            campaigns.add("container")
        else:
            return FULL
    if "container" in campaigns:
        suites.add(REGRESSION)
    checks = [("test", "--only", name) for name in sorted(suites)]
    if campaigns:
        flags = () if len(campaigns) == 2 else ("--" + next(iter(campaigns)) + "-only",)
        checks.append(("fuzz", "--seed", "1", "--cases", "2000", *flags))
    if groups:
        cases = inventory(lines)
        selected = sorted(name for name in cases if name.split("/")[0] in groups)
        if len(selected) != len(groups) * 28:
            raise ValueError("missing architecture")
        checks.extend(("conformance-case", name, *mode) for name in selected
                      for mode in ((), ("--arith", "int8")))
    return checks


def changed(source, staged):
    # Compare staged bytes with HEAD, including staged Git changes. A deletion,
    # addition or change during staging cannot select the fast path.
    def git(*args):
        return subprocess.check_output(["git", "-C", source, *args])
    paths = git("diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", "HEAD", "--")
    extra = git("ls-files", "--others", "--exclude-standard", "-z", "--", ".",
                ":(exclude)coverage/**", ":(exclude)tests/GNAT-TEMP-*.TMP")
    names = {os.fsdecode(p) for p in (paths + extra).split(b"\0") if p}
    for path in names:
        if not (path in HOST or path in {"src/library/model_runner-cli-choosers.adb",
                                         "tests/src/text_fuzzing.adb", "tests/src/fuzzing.adb"}):
            return set()
        if (source / path).resolve() != source / path or (staged / path).resolve() != staged / path:
            return set()
        if (source / path).read_bytes() != (staged / path).read_bytes():
            return set()
        if not git("ls-tree", "-z", "HEAD", "--", path).startswith(b"100644 blob "):
            return set()
    return names


def run(checks):
    for args in checks:
        print("repair feedback", *args, flush=True)
        if args[0] == "conformance-case":
            result = subprocess.check_output(["./bin/tests", *args], text=True)
            identity = args[1] + (" int8" if len(args) == 4 else "")
            if not re.fullmatch(r"host case " + re.escape(identity) + r" sequences [1-9][0-9]*\n", result):
                raise ValueError("wrong or missing host comparison")
        else:
            subprocess.run(["./bin/tests", *args], check=True)


if __name__ == "__main__":
    source = Path(os.environ["PHASE12_SOURCE"])
    if Path.cwd() != Path("/tmp/model_runner/tests") or not os.path.ismount("/tmp"):
        raise SystemExit("use tools/phase12-run")
    try:
        paths = (changed(source, Path.cwd().parent)
                 if os.getenv("PHASE12_PRODUCTION_MODE", "observe-v1") == "observe-v1" else set())
        lines = (subprocess.check_output(["./bin/tests", "conformance-inventory"], text=True).splitlines()
                 if paths.intersection(HOST) else [])
        checks = plan(paths, lines)
    except (OSError, ValueError, subprocess.CalledProcessError):
        checks = FULL
    run(checks)
