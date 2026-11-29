#!/usr/bin/env bash
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
profile_dir="$repo_dir/artifacts/inkling2/obj/pgo-current/pgo-data"
cd -- "$repo_dir/tests"
MODEL_RUNNER_PGO=use MODEL_RUNNER_PGO_DIR="$profile_dir" MODEL_RUNNER_PGO_UNITS=decoder alr build --release -- -s
