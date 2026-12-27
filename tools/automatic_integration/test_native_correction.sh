#!/bin/bash
# Use the scripted agent and actual task, workspace, export and retry APIs.
set -euo pipefail
: "${PHASE12_SOURCE:?Run inside tools/phase12-run with both projects staged under /tmp}"
root=$(mktemp -d /tmp/repair-test-XXXXXX)/owner
mkdir -p "$root/src"
printf 'procedure Hello is begin null; end Hello;\n' >"$root/src/hello.adb"
printf 'procedure Hello is begin null; end Hello; -- unresolved\n' >"$root/../first"
printf 'procedure Hello is begin null; end Hello; -- corrected\n' >"$root/../second"
fixture=/tmp/quality_manager/tools/bin/qm_owner_native_fixture
correct=/tmp/model_runner/tools/automatic_integration/bin/qm_native_correct
"$fixture" initialize "$root"
task=$("$fixture" create-task "$root")
first=$("$fixture" execute "$root" "$task" "$root/../first")
fields=$(echo "$first" | jq -er '[.candidate_id,.native_project,.native_task,.native_generation,.native_workspace,.native_invocation] | join(" ")')
read -r -a args <<<"$fields"
state="$root/.model_runner/tasks/$task.state.rec"
previous=$(awk '/^last_result /{getline; print; exit}' "$state")
test -n "$previous"
result="$root/.model_runner/results/$previous.rec"
saved=$(sha256sum "$result")
id=$(printf "%s" "$fields"|sha256sum|cut -c1-64)
deadline=$(($(date +%s)+300))
reason=${1:-MISSED_TARGET}
detail='Baseline 79 to candidate 110. Original target unmet. DOC-01 baseline 0 candidate 978.'
if [[ $reason == COMPILATION ]]; then detail='hello.adb:23:25 undefined Sort_Scope_Image. Declare before use.'; fi
if "$correct" "$root" "${args[@]}" "$reason" "$id" "$deadline"; then exit 5; fi
if "$correct" "$root" "${args[@]}" "$reason" "$id" "$deadline" $'bad\nline'; then exit 6; fi
if "$correct" "$root" "${args[@]}" "$reason" "$id" 0 "$detail"; then exit 2; fi
for i in 1 2; do "$correct" "$root" "${args[@]}" "$reason" "$id" "$deadline" "$detail";done
grep -Fq "$detail" "$state"
if grep -Eq '^(last_result|current_verification) ' "$state"; then exit 8; fi
test "$(sha256sum "$result")" = "$saved"
if "$correct" "$root" "${args[@]}" "$reason" "$id" "$deadline" "changed"; then exit 7; fi
if "$correct" "$root" "${args[@]}" INTRODUCED_REGRESSION "$id" "$deadline" "$detail"; then exit 3; fi
second=$("$fixture" retry "$root" "$task" "$root/../second")
if "$correct" "$root" "${args[@]}" "$reason" "$id" "$deadline" "$detail"; then exit 4; fi
echo "$second"|jq -e --arg initial "${args[0]}" '.native_generation=="2" and .candidate_id!=$initial'
grep -Fx 'procedure Hello is begin null; end Hello;' "$root/src/hello.adb"
echo NATIVE_CORRECTION_TEST_OK
