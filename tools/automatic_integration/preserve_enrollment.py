"""Reproduce the installed audit and low-risk planner bindings in a private build."""
from hashlib import sha256
import os
import sys
from pathlib import Path

SOURCE = Path(os.environ["PHASE12_SOURCE"])
STAGE = Path("/tmp/model_runner/tools/automatic_integration")
UNITS = Path.home() / ".config/systemd/user"
INSTALLED = SOURCE / "bin/runner-1798292600"
AUDIT = "7dbb7fef8eef9d1d6d53269a51d9be54b7b51d03eedbcc0a65c6d88de994f52a"
REPAIR = "d47846926b38e6900bc119c36aa8565fbfbb6cca83d56035dc2a064524b047c9"
PUBLISH = "96701b2b0e4996873b812bf8cf00a727229716dc8c4bf14b0639861478d1da31"


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def profile(identity):
    root = Path.home() / ".config/quality-manager" / ("repair-" + identity[:12])
    fields = [sha256((root / (field + ".json")).read_bytes()).hexdigest()
              for field in ("production", "request", "evidence", "policy")]
    require(sha256("".join(fields).encode()).hexdigest() == identity, "installation inputs changed")
    return fields[0], fields[2]


def preserve(unit, worker, digest, pins, replacements):
    executable = INSTALLED / (worker + "-" + digest[:12])
    original = executable.read_bytes()
    require(executable.resolve() == executable and sha256(original).hexdigest() == digest,
            "original worker identity differs")
    for name in unit:
        require(str(executable) in (UNITS / name).read_text(), "service worker differs: " + name)
    require(all(pin.encode() in original for pin in pins), "installed enrollment differs")
    for filename, pairs in replacements.items():
        path = STAGE / filename
        source = SOURCE / "tools/automatic_integration" / filename
        require(path.resolve() == path and path.read_bytes() == source.read_bytes(), "unexpected build input")
        text = path.read_text()
        for before, after in pairs:
            require(after in pins and text.count(before) == 1, "unrecognized enrollment template")
            text = text.replace(before, after)
        path.write_text(text)


if __name__ == "__main__":
    require(Path.cwd() == Path("/tmp/improve") and os.path.ismount("/tmp")
            and os.statvfs(SOURCE).f_flag & os.ST_RDONLY, "requires disposable Phase 12 build")
    audit_config, evidence = profile(AUDIT)
    repair_config, second = profile(REPAIR)
    require(evidence == second, "installation evidence differs")
    default_config = "4bc86df4695734acba1df046b5f23ffb66b73760c96508a4b3fdfc593802b53b"
    default_evidence = "1be8bca44fa393547f0ff440c0c54feefbcfe6318b43fce92588d76507754dc2"
    execute = "quality-manager-audit-execute.service.d/20-enrolled.conf"
    publish = "quality-manager-audit-publish.service.d/20-enrolled.conf"
    require(AUDIT in (UNITS / execute).read_text() and PUBLISH in (UNITS / publish).read_text(),
            "audit service arguments differ")
    integration_only = sys.argv[1:] == ["--integration"]
    require(integration_only or not sys.argv[1:], "unexpected arguments")
    previous = ("e83122790f3ad909ebaf43eddb7c416e3f87e7a1482c26e722b63f9b54dd8ebf" if integration_only else
                "9c0f7ee8f123d65a004ea9f3a61104b73f73ecd0316948c5becdfe3faec3ee34")
    preserve([execute], "audit_integration", previous,
             [AUDIT, audit_config, PUBLISH], {"qm_automatic_integration.adb": [
                 ("2e937727557bf2dbe48807a1df0d79cb4e405273c39e2816fff523457ae453e4", AUDIT),
                 (default_config, audit_config),
                 ("efa9ca6b2dbf984b47a819bf134253af91e50e0444f49ffad4505f54a7cc7428", PUBLISH)]})
    if integration_only:
        sys.exit(0)
    preserve(["quality-manager-audit-measure.service", "quality-manager-audit-qualify.service"],
             "audit_qualify", "bec0763999f547c0a2865f8febb6653769c2ac3c5fa2809bd3370905c8652ac8",
             [audit_config, evidence], {"qm_audit_qualify.adb": [
                 (default_config, audit_config), (default_evidence, evidence)]})
    preserve(["quality-manager-low-risk-" + project + ".service" for project in
              ("ada_quality", "ada_quality_summary", "improve", "model_runner", "quality_manager")],
             "qm_repair_plan", "769b2cf36ed56de1f8cadb1561e4d5cb7da1d6ee8e6193a11c34bd3d486c2251",
             [repair_config, evidence], {"qm_repair_plan.adb": [
                 (default_config, repair_config), (default_evidence, evidence)]})
