#!/bin/bash
# Invoke one target at a time through tools/phase12-run from the checkout root.
set -euo pipefail
: "${PHASE12_SOURCE:?requires tools/phase12-run}"
[[ $PWD == /tmp && $(stat -f -c %T .) == tmpfs && $# == 1 ]]
target=$1
case $target in
    observer)
        cd "$PHASE12_SOURCE/tools/automatic_integration"
        exec python3 -B -m unittest test_repair_tools test_serial_schedule ;;
    analysis) set -- 1 a b c ;;
    runner) set -- 4 a b c ;;
    *) echo 'expected observer, analysis or runner' >&2; exit 2 ;;
esac
# Use the same source exclusions, toolchain and writable AUnit copy as coverage.
source <(sed '/^if \[\[ \$1 == 1 || \$1 == 2 \]\]; then$/,$d' "$PHASE12_SOURCE/tools/phase12-coverage-refresh")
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
build /tmp/model_runner/model_runner.gpr -c -u model_runner-quantization-integers-{plain,wide}.ads
build /tmp/model_runner/tests/tests.gpr tests_main.adb conformance_part_probe.adb -cargs:Ada -O0 -g0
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
if ./bin/tests conformance-case UNKNOWN/F32; then exit 1; fi
./bin/tests test --only 'memory accounting and clocks : conformance process failure' 2>&1 |
    grep -F 'OK memory accounting and clocks : conformance process failure'
./bin/tests conformance --part 1/32 --short | grep -Fx 'host-v1 LLAMA/F32'
mv ../LICENSE ../LICENSE.disabled
if ./bin/tests check > /tmp/refusal 2>&1; then exit 1; fi
grep -F 'LICENSE is missing' /tmp/refusal
grep -F 'check: failed at repository' /tmp/refusal
if grep -Eq 'conformance-part:|suite: passed|fuzz: cases' /tmp/refusal; then exit 1; fi
mv ../LICENSE.disabled ../LICENSE
./bin/tests fuzz --seed 1 --cases 2000 2>&1 | tail -5
