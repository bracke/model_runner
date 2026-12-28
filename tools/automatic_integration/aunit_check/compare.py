"""Validate private AUnit copies against a clean build or the pinned Summary profile."""
from hashlib import file_digest, sha256
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

ROOT = Path("/tmp/probe")
SOURCE = Path(os.environ["PHASE12_SOURCE"])
CACHE = Path("/tmp/alire-settings/cache")
CRATE = "aunit_26.0.0_b882e96a"
RELEASE = CACHE / "releases" / CRATE
LOCAL = Path("/tmp/aunit")
OBJ = Path("lib/aunit-obj/native-full")
LIB = Path("lib/aunit/native-full")
PROJECT = LOCAL / "lib/gnat/aunit.gpr"
BUILD = ["gprbuild", "-q", "-p", "-j2", "-P"]
# Independent of the Alire builds directory. These are the input key and
# aggregate of 23 object/ALI pairs from a clean Summary coverage environment.
SUMMARY_INPUT = "d691a3723fdaa7b4e1b0aa2a4ef4e20438b6b1b1683ae1576a88671b9b01ce6f"
SUMMARY_OUTPUT = "6c7ebdd299f7d2a5b51c80ab15ae6c7346a6b00e9931e8c8922aca3ccb6770b7"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def digest(path):
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def regular(path):
    return path.resolve(strict=True) == path and path.is_file()


def sources(root):
    files = {}
    for folder in ("include", "lib/gnat"):
        base = root / folder
        require(base.resolve(strict=True) == base, "linked AUnit source root")
        for path in sorted(base.rglob("*")):
            require(not path.is_symlink(), "linked AUnit input")
            if not path.is_dir():
                require(regular(path), "invalid AUnit source")
                files[str(path.relative_to(root))] = digest(path)
    return files


def key():
    # Only native, uninstrumented Install objects are eligible here. The
    # compiler also consumes the selected Ada runtime's source declarations.
    compiler = Path(shutil.which("gcc")).resolve()

    def gcc(arg):
        return subprocess.check_output([compiler, arg], text=True).strip()

    tools = [compiler, Path(gcc("-print-prog-name=gnat1")).resolve()]
    tools += [Path(shutil.which(tool)).resolve() for tool in ("gprbuild", "as", "ar")]
    tools.append(Path(shutil.which("gprbuild")).resolve().parents[1] / "libexec/gprbuild/gprlib")
    runtime = Path(gcc("-print-file-name=adainclude"))
    require(runtime.is_absolute() and runtime.is_dir(), "unknown Ada runtime")
    inputs = {
        "schema": 1, "crate": CRATE, "path": str(LOCAL), "mode": os.getenv("AUNIT_BUILD_MODE", "Install"),
        "target": gcc("-dumpmachine"), "command": BUILD + [str(PROJECT)],
        "tools": {str(path): digest(path) for path in tools},
        "runtime": {str(path): digest(path) for path in sorted(runtime.glob("*.ad[bs]"))},
        "environment": {k: v for k, v in os.environ.items()
                        if k.startswith(("AUNIT_", "GPR_", "GNAT", "ADA_", "GCC_"))},
        "sources": sources(LOCAL),
        "timestamps": {str(p.relative_to(LOCAL)): p.stat().st_mtime_ns
                       for p in (LOCAL / "include").rglob("*.ad[bs]")},
    }
    require(inputs["runtime"], "missing runtime sources")
    return sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def manifest(root=LOCAL):
    objects = sorted((root / OBJ).glob("*.o"))
    metadata = sorted((root / LIB).glob("*.ali"))
    require(objects and {p.stem for p in objects} == {p.stem for p in metadata},
            "incomplete fresh AUnit build")
    require(len(objects) == 23 and all(regular(p) and p.stat().st_size <= 4194304
                                       for p in objects + metadata), "unexpected AUnit members")
    return {p.relative_to(root): (p.stat().st_size, digest(p)) for p in objects + metadata}


def output_key(expected):
    return sha256(json.dumps({str(p): v for p, v in expected.items()}, sort_keys=True).encode()).hexdigest()


def restore(cache, expected, requested, reference, destination, *, objects_only=False):
    # The expected list and digests must match a clean build.
    # Never read a cache-provided manifest or link its existing archive.
    if requested != reference or destination.exists():
        return False
    try:
        with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
            stage = Path(tmp) / "bundle"
            stage.mkdir()
            for name, (size, fingerprint) in expected.items():
                source = cache / name
                if not regular(source):
                    return False
                with source.open("rb") as stream:
                    data = stream.read(size + 1)
                if len(data) != size or sha256(data).hexdigest() != fingerprint:
                    return False
                (stage / name.name).write_bytes(data)
            if not objects_only:
                objects = sorted(p.name for p in stage.glob("*.o"))
                subprocess.run(["ar", "rcsD", "libaunit.a", *objects], cwd=stage, check=True)
                for name in objects:
                    (stage / name).unlink()
                for path in stage.iterdir():
                    path.chmod(0o444)
            stage.rename(destination)
        return True
    except (OSError, RuntimeError, subprocess.CalledProcessError):
        return False


def consumer():
    for name in ("obj", "bin"):
        directory = ROOT / name
        if directory.exists():
            shutil.rmtree(directory)
    # Both consumers use the same linker treatment of the separate library.
    original = PROJECT.read_text()
    require(original.count("project AUnit is") == 1, "unexpected AUnit project declaration")
    try:
        PROJECT.write_text(original.replace("project AUnit is", 'project AUnit is\n   for Externally_Built use "true";'))
        subprocess.run(BUILD + ["check.gpr"], check=True)
    finally:
        PROJECT.write_text(original)
    output = subprocess.check_output(["./bin/check"])
    require(output == b"INCOMPLETE 5\n", "summary assertion failed")
    return digest(ROOT / "bin/check"), output


def isolated():
    require(os.path.ismount("/tmp") and
            os.statvfs(CACHE).f_flag & os.ST_RDONLY and os.statvfs(SOURCE).f_flag & os.ST_RDONLY,
            "requires tools/phase12-run and read-only Alire cache")
    require(not any(k.startswith("AUNIT_") for k in os.environ), "nondefault AUnit profile")


def summary():
    isolated()
    require(Path.cwd() == Path("/tmp/ada_quality_summary"), "wrong coverage project")
    require(not (LOCAL / LIB).exists() and not (LOCAL / OBJ).exists(), "expected a clean library")
    release = sources(LOCAL)
    require(release == sources(RELEASE), "staged AUnit differs from release")
    (LOCAL / OBJ).parent.mkdir(exist_ok=True)
    for folder in sorted((CACHE / "builds" / CRATE).glob("*"), reverse=True):
        try:
            expected = manifest(folder)
            if output_key(expected) != SUMMARY_OUTPUT or sources(folder) != release:
                continue
            for name in release:
                stamp = (folder / name).stat().st_mtime_ns
                os.utime(LOCAL / name, ns=(stamp, stamp))
            # Keep the original project and link order. GPRbuild performs
            # its normal dependency checks and constructs the archive itself.
            if restore(folder, expected, key(), SUMMARY_INPUT, LOCAL / OBJ, objects_only=True):
                return True
        except (OSError, RuntimeError):
            continue
    return False


def main():
    if sys.argv[1:] == ["summary"]:
        start = time.monotonic()
        hit = summary()
        print(f"AUnit summary {'verified' if hit else 'miss'} lookup={time.monotonic()-start:.3f}s")
        sys.exit(0 if hit else 1)
    isolated()
    require(Path.cwd() == ROOT, "wrong probe directory")
    LOCAL.mkdir()
    os.environ["GPR_PROJECT_PATH"] = str(PROJECT.parent)
    for filename in ("check.adb", "check.gpr"):
        shutil.copyfile(Path(__file__).with_name(filename), ROOT / filename)
    for name in ("ada_quality_summary.ads", "ada_quality_summary-rules.ads",
                 "ada_quality_summary-rules-counting.ads", "ada_quality_summary-rules-counting.adb"):
        shutil.copyfile(SOURCE.parent / "ada_quality_summary/src" / name, ROOT / name)

    lookup = time.monotonic()
    release = sources(RELEASE)
    candidates = []
    builds = ROOT / "empty" if sys.argv[1:] == ["cache-miss"] else CACHE / "builds" / CRATE
    for folder in sorted(builds.glob("*")):
        try:
            if folder.resolve(strict=True) == folder and sources(folder) == release:
                candidates.append(folder)
        except (OSError, RuntimeError):
            continue
    chosen = candidates[-1] if candidates else RELEASE
    lookup = time.monotonic() - lookup
    # Use release bytes. GNAT embeds source timestamps in its ALI records.
    for name in release:
        target = LOCAL / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(RELEASE / name, target)
        stamp = (chosen / name).stat().st_mtime_ns
        os.utime(target, ns=(stamp, stamp))
    require(sources(LOCAL) == release, "release changed during staging")

    start = time.monotonic()
    reference = key()
    subprocess.run(BUILD + [PROJECT], check=True)
    expected = manifest()
    baseline = consumer()
    cold = time.monotonic() - start
    # Delete fresh outputs before linking the second consumer. A stale
    # private build must never conceal a missing cache member.
    dest = LOCAL / LIB
    shutil.rmtree(dest)
    shutil.rmtree(LOCAL / OBJ)
    start = time.monotonic()
    if not candidates or not restore(chosen, expected, key(), reference, dest):
        subprocess.run(BUILD + [PROJECT], check=True)
        require(consumer() == baseline, "clean fallback differs")
        print("AUnit cache miss, clean rebuild passed. Testing with private fixture.")
        chosen = ROOT / "fixture"
        for name in expected:
            (chosen / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(LOCAL / name, chosen / name)
        shutil.rmtree(dest)
        shutil.rmtree(LOCAL / OBJ)
        require(restore(chosen, expected, key(), reference, dest), "fixture restore failed")
        require(consumer() == baseline, "fixture consumer differs")
    else:
        require(consumer() == baseline, "cache changed the consumer executable or behavior")
        warm = time.monotonic() - start + lookup
        print(f"AUnit verified {len(expected)} members, identical consumer, cold={cold:.3f}s warm={warm:.3f}s")

    require(key() == reference, "build inputs changed during comparison")
    rejected = ROOT / "rejected"
    with patch.dict(os.environ, {"AUNIT_BUILD_MODE": "Devel"}):
        require(not restore(chosen, expected, key(), reference, rejected), "changed flags accepted")
    dependency = LOCAL / "include/aunit/framework/aunit-memory.ads"
    stamp = dependency.stat().st_mtime_ns
    dependency.write_bytes(dependency.read_bytes() + b"\n")
    os.utime(dependency, ns=(stamp, stamp))
    require(not restore(chosen, expected, key(), reference, rejected), "changed source accepted")
    shutil.copyfile(RELEASE / dependency.relative_to(LOCAL), dependency)
    os.utime(dependency, ns=(stamp, stamp))
    require(key() == reference, "fixture restoration failed")
    # Simulate interruption just before publication. No partial library or
    # temporary directory should survive stack unwinding.
    previous = set(ROOT.iterdir())
    with patch.object(Path, "rename", side_effect=InterruptedError):
        require(not restore(chosen, expected, reference, reference, rejected), "interrupt accepted")
    require(set(ROOT.iterdir()) == previous, "interrupted build leaked staging files")
    broken = ROOT / "damaged"
    for name in expected:
        (broken / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(chosen / name, broken / name)
    member = broken / sorted(expected)[-1]
    member.write_bytes(bytes(member.stat().st_size))
    require(not restore(broken, expected, reference, reference, rejected), "corruption accepted")
    member.unlink()
    require(not restore(broken, expected, reference, reference, rejected), "missing member accepted")
    member.symlink_to(chosen / member.relative_to(broken))
    require(not restore(broken, expected, reference, reference, rejected), "linked member accepted")
    member.unlink()
    require(not rejected.exists(), "incomplete publication visible")
    shutil.rmtree(dest)
    require(not restore(broken, expected, key(), reference, dest), "damaged cache restored")
    subprocess.run(BUILD + [PROJECT], check=True)
    require(consumer() == baseline, "fallback executable differs")
    shutil.rmtree(dest)
    shutil.rmtree(LOCAL / OBJ)
    subprocess.run(BUILD + [PROJECT, "-cargs:Ada", "-O1"], check=True)
    require(manifest() != expected, "optimization switch had no effect")
    require(not restore(LOCAL, expected, reference, reference, rejected),
            "O1 objects passed O2 verification")
    consumer()
    print("AUnit rejected changed profile, dependency, corrupt, linked and missing members")
    print("Interrupted publication cleaned up, clean fallback matched")


if __name__ == "__main__":
    main()
