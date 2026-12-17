# Native state snapshot quiescence, version 1

`Model_Runner.Framework.State_Snapshots.Hold` retains a shared hold on the
existing native runtime lock. Native writable sessions use the same lock
exclusively. Ordinary `Stores.Open_To_Read` inspections remain available;
that existing inspection API does not acquire a lock and cannot establish
quiescence by itself.

Acquisition requires an existing project, its exact persistent native identifier,
the supported native root format, and valid owner records. Authored, runtime and
historical area carriers and the transaction-journal directory must exist as
ordinary directories; missing evidence is never treated as proof of idle work.
Derived and observational carriers may be absent. It performs no store
initialization, journal recovery, index rebuilding, execution or record changes.
Pending transaction journals, unresolved integration or recovery journals,
external process slots, nonterminal invocations or agents, running tasks and
held or uncertain execution leases prevent acquisition. The owning execution
and recovery APIs must reconcile those states before acquisition can succeed.

The noncopyable guard exposes owner identifier, schema version, native event
revision and absolute project location. Its snapshot identity binds the owner
identifier to that revision and is opaque; it is not a content checksum.
Release is idempotent and finalization releases the process hold, including
failed acquisition. A closed guard returns empty or zero descriptors.

The guard excludes supported native writers for its lifetime. Coordinated
collection must retain every required owner's guard for the entire collection
interval. This contract does not publish a backup, restore state, authorize
integration or activate production. Native security rollback snapshots retain
their existing purpose and semantics.

Permanent AUnit cases use disposable native fixtures and actual separate probe
processes. Synthetic invocation transitions are explicitly test fixtures and
provide no real-model, remediation or production evidence.
