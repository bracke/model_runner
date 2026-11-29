# Native DSpark in agent sessions

The existing loaded drafter now reaches `/work`, `/agent`, conversational tool
turns and delegated agents. Each retained target has a separate draft partner;
helper slots use their own partners. Nested serial helpers use local state when
the retained helper session is already the active parent. No new model loader,
executor, checkpoint format or tool permission path was introduced.

`Agent.Run` passes the pair to both normal generation and forced reasoning
continuations. It opens a closed partner lazily with the target capacity and
worker pool under the supplied session bounds. DSpark auxiliary KV uses the
existing exact-storage contract; the target keeps Q4T. The shared draft policy
sets proposal configuration in each CLI path. Sampling remains exactly what the
resolved task policy requests. Sampled turns omit DSpark; explicit zero proposals
do not open a draft session. Other unsupported combinations retain structured
errors from generation.

A missing, divergent or unrewindable draft prefix no longer resets a verified
target prefix. The turn runs undrafted and keeps target prompt-cache accounting.
It does not consume or alter DSpark cost-policy history. A fresh full prompt can
initialize a pair again. Existing failure, cancellation, timeout and discarded-turn
resets now clear both partners. The existing context-exhaustion path that keeps
valid cached context remains.

The final release build passed **96 focused AUnit checks**, including
native CPU/Vulkan operators, generation, agent-loop behavior, tool permissions,
delegation, work routing and task policy. The expanded native DSpark case checks
exact output with drafting on/off, missing/divergent state, positive target-prefix
reuse, preserved draft-cost history, fresh recovery, sampled and disabled turns,
and a forced reasoning continuation. A real Session_Agent /work fixture uses an
unspellable tool grammar to check generation-failure recovery and independent
conversation/work state. Its initial failure found the target-only reset bug;
the retained implementation resets both partners. This fixture does not claim
successful model-generated coding or tool calls. Existing scripted work/tool
checks cover dispatch and permissions.

All 254 original Inkling fixtures, 169 embedded shader variants and the protected
CPU integer kernel are unchanged. No numerical tolerance changed. Source and
binary hashes, the patch, build logs and test logs are retained in
[the evidence](inkling2-dspark-work-evidence.json) and
[the artifacts](../artifacts/inkling2/dspark-work/).

The saved CPU control remains **26.65 tok/s prefill /
16.59 tok/s decode** for its original benchmark protocol.
It was not rerun. The subsequent [actual `/work` comparison](inkling2-work-comparison.md)
ran one short edit, delegated edit and interrupted/resumed edit in each of three
modes. All nine attempts passed independent grading with identical prompt/reply
hashes across modes. Drafting off measured 6.59–6.77 tok/s decode, ordinary lookup
6.40–6.56 tok/s, and DSpark 5.49–5.91 tok/s. DSpark integration works through real
tool/helper/resume turns, but it did not improve these tasks' speed. Keep it
opt-in; these three versions of one edit are not the broader adoption benchmark.

A subsequent [retry-policy change](inkling2-dspark-retry.md) reduced repeated
failed probes across retained turns. Its short-edit DSpark run measured
6.23 tok/s decode against this comparison's 5.49 tok/s saved control, with exact
prompt/reply parity. The broader three-mode table above remains the original
v33 result; it was not rerun for this policy change.
