#!/bin/bash
# tools/phase12-run bash -c 'bash "$PHASE12_SOURCE/tools/automatic_integration/test_measure_cache.sh"'
set -euo pipefail
: "${PHASE12_SOURCE:?Run inside tools/phase12-run}"
[[ $ALIRE_SETTINGS_DIR == /tmp/alire-settings && ! -w $ALIRE_SETTINGS_DIR/cache/toolchains ]]
cache=/tmp/measurement-cache
alr settings --global --set toolchain.dir "$ALIRE_SETTINGS_DIR/cache/toolchains"
alr settings --global --set cache.dir "$cache"
mkdir -p "$cache/releases"
cp -r "$HOME"/.local/share/alire/releases/aunit_* "$cache/releases/"
cp -r "$cache"/releases/aunit_26.0.0_b882e96a /tmp/aunit
# Exercise the release checker's real pins without touching the registered tree.
set -- 2
source <(sed -n '27,/^export GPR_PROJECT_PATH/p' "$PHASE12_SOURCE/tools/phase12-coverage-refresh")
cd /tmp/ada_quality_summary/tests
alr -n update
alr -n exec -- gprbuild -P ada_quality_summary_tests.gpr -p -q -j4 -c -u aqs_suite.adb
