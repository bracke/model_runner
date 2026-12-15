# Conversation compaction in headless work

Native headless work and work that names a model now enable the existing agent conversation compaction.
Previously the subprocess launched with `--agent` but omitted `--compact`, so successive tool results could
exhaust the context even though older conversation turns could be summarized. The interactive work path already
enabled this behavior.

Compaction retains the governing instructions, task and recent tool exchanges through the existing conversation
machinery. Its retained work record and synopsis remain context, not verification or integration authority.
The model profile, context size, permissions, step, token and time limits and durable attempt count are unchanged.
Failed invocations remain failed and replay cannot start another attempt. Independent checks remain mandatory.

The native headless regression runs a real tiny model subprocess, checks the launch contract and retains the
independent failed-check, repaired-check and exact-replay assertions. Existing agent-loop tests exercise actual
compaction and the preservation of tool-call/result pairs. Neither fixture replaces a real-model maintenance run.
