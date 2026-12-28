#!/bin/bash
# Invoke one target at a time through tools/phase12-run from the checkout root.
set -euo pipefail
: "${PHASE12_SOURCE:?requires tools/phase12-run}"
[[ $PWD == /tmp && $(stat -f -c %T .) == tmpfs && $# == 1 ]]
# Bash may reread the file between long-running steps. Freeze it just like
# the Ada sources so an edit cannot shift offsets under a running shell.
if [[ ${BASH_SOURCE[0]:-} == "$PHASE12_SOURCE/"* ]]; then
    cp -- "${BASH_SOURCE[0]}" /tmp/assessment-steps
    exec bash /tmp/assessment-steps "$@"
fi
target=$1
case $target in
    cache|cache-miss)
        mkdir /tmp/probe
        cd /tmp/probe
        printf '%s\n' 'name = "probe"' 'version = "0.1.0"' 'description = "Private AUnit consumer"' \
            '[[depends-on]]' 'gnat_native = "=15.2.1"' > alire.toml
        exec alr -n exec -- python3 -I -B "$PHASE12_SOURCE/tools/automatic_integration/aunit_check/compare.py" "$target" ;;
    observer)
        cd "$PHASE12_SOURCE/tools/automatic_integration"
        exec python3 -B -m unittest test_repair_tools test_serial_schedule test_repair_feedback ;;
    summary-cache|summary-clean) set -- 2 a b c ;;
    audit|enrolled) set -- 5 a b c ;;
    analysis) set -- 1 a b c ;;
    device)
        [[ -c ${PHASE12_RENDER_DEVICE:-} && -w $PHASE12_RENDER_DEVICE ]] ||
            { echo 'device checks need a render node through tools/phase12-run' >&2; exit 1; }
        set -- 4 a b c ;;
    runner|feedback) set -- 4 a b c ;;
    *) echo 'expected cache, cache-miss, summary-cache, summary-clean, observer, audit, enrolled, analysis, runner, feedback or device' >&2; exit 2 ;;
esac
# Use the same source exclusions, toolchain and writable AUnit copy as coverage.
source <(sed '/^if \[\[ \$1 == 1 || \$1 == 2 \]\]; then$/,$d' "$PHASE12_SOURCE/tools/phase12-coverage-refresh")
if [[ $target == summary-* ]]; then
    cd /tmp/ada_quality_summary
    if [[ $target == summary-cache ]]; then
        alr -n exec -- python3 -IB "$PHASE12_SOURCE/tools/automatic_integration/aunit_check/compare.py" summary
        touch /tmp/restored
    fi
    build tests/ada_quality_summary_tests.gpr aqs_coverage.adb
    build tests/coverage.gpr
    (cd tests
     export AQS_BINARY=$PWD/cov-bin/ada-quality-summary AQS_TOOLS=$PWD/cov-bin
     quiet ./cov-bin/ada_quality_summary_tests
     quiet ./cov-bin/snapshot_quiescence_tests)
    quiet alr -n exec -- ./tests/bin/aqs_coverage --report-only
    grep -Fxq 'complete=true' coverage/gcov-summary.txt
    grep -E '^(complete|covered|total|source_fingerprint|toolchain_fingerprint)=' coverage/gcov-summary.txt
    sha256sum tests/cov-bin/ada_quality_summary_tests tests/cov-bin/snapshot_quiescence_tests
    grep -E '^(covered|total|file_)' coverage/gcov-summary.txt | sha256sum
    if [[ $target == summary-cache ]]; then
        # gcov stamps vary across compilations. Hold consumer objects fixed
        # and relink against independently compiled AUnit objects.
        [[ $(find /tmp/aunit/lib/aunit-obj -name '*.o' -newer /tmp/restored | wc -l) == 0 ]]
        sha256sum tests/cov-bin/{ada_quality_summary_tests,snapshot_quiescence_tests} >/tmp/warm
        sha256sum /tmp/aunit/lib/aunit-obj/native-full/*.{o,ali} >/tmp/members
        sha256sum tests/cov-obj/*.o >/tmp/consumers
        rm -r /tmp/aunit/lib/{aunit-obj,aunit}
        build /tmp/aunit/lib/gnat/aunit.gpr
        sha256sum -c --quiet /tmp/members
        rm tests/cov-bin/{ada_quality_summary_tests,snapshot_quiescence_tests}
        # A normal rebuild regenerates the instrumented binder too. Only
        # the dependency may vary in this comparison.
        build tests/coverage.gpr -l
        sha256sum -c --quiet /tmp/consumers
        sha256sum -c /tmp/warm
    fi
    exit
fi
if [[ $target == analysis ]]; then
    cd /tmp/ada_quality
    build tests/ada_quality_tests.gpr ada_quality_tests.adb -cargs:Ada -O0 -g0
    cd tests
    for mode in local-v1 full-v1; do
        ADA_QUALITY_ANALYSIS_MODE="$mode" ./bin/ada_quality_tests SOURCE_ANALYSIS_TEST |
            grep -E '^OK SOURCE_ANALYSIS_TEST$'
    done
    exit
fi
cd /tmp/improve
export GPR_PROJECT_PATH=$GPR_PROJECT_PATH:/tmp/tarlib
if [[ $target == audit || $target == enrolled ]]; then
    dir=/tmp/model_runner/tools/automatic_integration
    mkdir -p "$dir"
    cp "$PHASE12_SOURCE"/tools/automatic_integration/*.{ads,adb,gpr} "$dir/"
    if [[ $target == enrolled ]]; then
        python3 -I -B "$PHASE12_SOURCE/tools/automatic_integration/preserve_enrollment.py"
    fi
    export GPR_PROJECT_PATH=$GPR_PROJECT_PATH:/tmp/model_runner/framework:/tmp/ada_quality:/tmp/improve
    build "$dir/automatic_integration.gpr" -c -u qm_automatic_integration.adb
    build "$dir/audit_owners.gpr" -c -u qm_audit_qualify.adb
    build /tmp/quality_manager/tests/quality_manager_tests.gpr quality_manager_tests.adb qm_adapter_fixture.adb
    (cd /tmp/quality_manager/tests
     ./bin/quality_manager_tests 'deployment inspection' | grep -Fx 'OK deployment inspection')
    build "$dir/automatic_integration.gpr"
    build "$dir/audit_owners.gpr" qm_audit_qualify.adb qm_repair_tests.adb qm_repair_plan.adb
    cd "$dir"
    ./bin/qm_automatic_integration --self-test
    ./bin/qm_repair_tests
    sha256sum bin/qm_automatic_integration bin/qm_audit_qualify bin/qm_repair_plan
    exit
fi
build /tmp/model_runner/model_runner.gpr -c -u model_runner-quantization-integers-{plain,wide}.ads
build /tmp/model_runner/tests/tests.gpr tests_main.adb conformance_part_probe.adb -cargs:Ada -O0 -g0
if [[ $target == feedback ]]; then
    cd /tmp/model_runner/tests
    exec python3 -IB "$PHASE12_SOURCE/tools/automatic_integration/repair_feedback.py"
fi
build /tmp/model_runner/tools/model_runner_check_all.gpr -cargs:Ada -O0 -g0
cd /tmp/model_runner
tools/bin/check_all_selftest
tools/bin/check_all --assessment --plan | grep -E '^gate-plan-v1 acceptance .+'
tools/bin/check_all --plan | grep -E '^gate-plan-v1 release .+'
tools/bin/check_all --short --plan | grep -E '^gate-plan-v1 feedback .*check-short '
tools/bin/check_all --only 'the checklist refuses' | grep -E '^gate-receipt-v1 feedback selftest [a-f0-9]{64}$'
cd tests
./bin/tests conformance-inventory > /tmp/ids
[[ $(sort -u /tmp/ids | wc -l) == 896 && $(wc -l < /tmp/ids) == 896 ]]
./bin/tests conformance-case LLAMA/F32
./bin/tests conformance-case QWEN2/Q4_0
if [[ $target == runner ]]; then
    ./bin/tests fuzz --seed 1 --cases 200 --text-only > /tmp/text-only 2>&1
    ./bin/tests conformance-case MAMBA/F32 --arith int8 | grep '^host case MAMBA/F32 int8 sequences '
    if ./bin/tests conformance-case MAMBA/F32 --arith unknown; then exit 1; fi
    grep '^text fuzz seed' /tmp/text-only
    if grep -q '^fuzz seed' /tmp/text-only; then exit 1; fi
    ./bin/tests fuzz --seed 1 --cases 200 --container-only > /tmp/container-only 2>&1
    grep '^fuzz seed' /tmp/container-only
    if grep -q '^text fuzz seed' /tmp/container-only; then exit 1; fi
    if ./bin/tests fuzz --text-only --require-device; then exit 1; fi
    if ./bin/tests fuzz --text-only --container-only; then exit 1; fi
    python3 -IB - "$PHASE12_SOURCE/tools/automatic_integration/repair_feedback.py" <<'PY'
import runpy, sys
feedback = runpy.run_path(sys.argv[1])
feedback['run'](feedback['plan']({'src/library/model_runner-cli-choosers.adb'}, []))
feedback['run']([('test', '--only', feedback['REGRESSION'])])
PY
fi
if ./bin/tests conformance-case UNKNOWN/F32; then exit 1; fi
./bin/tests test --only 'memory accounting and clocks : conformance process failure' 2>&1 |
    awk '/^OK memory accounting and clocks : conformance process failure/{ok=1;print} /^(FAIL |ERROR |raised )/{print} END{exit !ok}'
./bin/tests conformance --part 1/32 --short | grep -Fx 'host-v1 LLAMA/F32'
mv ../LICENSE ../LICENSE.disabled
if ./bin/tests check > /tmp/refusal 2>&1; then exit 1; fi
grep -F 'LICENSE is missing' /tmp/refusal
grep -F 'check: failed at repository' /tmp/refusal
if grep -Eq 'conformance-part:|suite: passed|fuzz: cases' /tmp/refusal; then exit 1; fi
mv ../LICENSE.disabled ../LICENSE
if ./bin/tests check --require-device --repository >/tmp/options 2>&1; then exit 1; fi
grep -F 'incompatible device and repository options' /tmp/options
if [[ $target == device ]]; then
    ./bin/tests conformance --short --require-device 2>&1 |
        awk '/^conformance: sequences [0-9]+, on a device [1-9]/{ok=1}
             NR<=12 || /^conformance: sequences/ {print substr($0,1,195)}
             END{exit !ok}'
    ./bin/tests fuzz --seed 1 --cases 2000 --require-device 2>&1 | tail -5
else
    ./bin/tests fuzz --seed 1 --cases 2000 2>&1 | tail -5
fi
