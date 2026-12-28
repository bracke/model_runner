#!/bin/bash
# Run through tools/phase12-run. Only the compiled checker may be exported.
set -euo pipefail
[[ $PWD == /tmp && $(stat -f -c %T .) == tmpfs && -n ${PHASE12_SOURCE:-} ]]
mkdir /tmp/guard
cd /tmp/guard
cp "$PHASE12_SOURCE/tools/automatic_integration/qm_coverage_groups.adb" .
cat >alire.toml <<'MANIFEST'
name = "guard"
version = "0.1.0"
description = "Verification guard"
[[depends-on]]
gnat_native = "=15.2.1"
MANIFEST
alr -n exec -- gnatmake -q -gnat2022 -gnatwa -gnatwe -gnatyM120 qm_coverage_groups.adb
key=$(printf '%064d' 0)
target=tests/src/improve_coverage_units_test_suite.adb
verify_mask() {
    printf '%s\n' "$key" codec "$key" "${2:-$key}" 4 4 3 "$1" 3 4 |
        ./qm_coverage_groups 3 "$target" "$key" 1 3 4
}
verify_mask 6
if verify_mask 3 || verify_mask 16 || verify_mask 6 invalid; then
    echo "Inconsistent coverage accepted" >&2
    exit 1
fi
target=src/improve_coverage_units_test_suite.adb
if verify_mask 6; then
    echo "Production change accepted as a test" >&2
    exit 1
fi
