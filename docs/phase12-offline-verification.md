# Replaying the supervised Summary candidate

Build the [Ada tools](../tools/phase12/README.md) and run from the Model Runner root

```sh
tools/phase12/bin/phase12_run --offline-guest "$receipt"
```

Set `receipt` to the retained TASK-065 directory containing `candidate.patch`.
This mode supports only the second IMP-000001 candidate. It checks the
Summary commit, patch digest and both versions of the target file. It
requires the registered owner's confined `checks` profile and qualified
integration policy. It never writes to that project.

The producer builds the verifier from the checkout and stages the local
Alire toolchains, community index, sibling dependency revisions, working
Regexp sources and i18n data. Record these inputs with any retained result.
The host needs Linux x86-64, a readable running kernel image, user KVM
access, Bubblewrap, QEMU, BusyBox, cpio, GNU build utilities and the
toolchain versions named in `tools/phase12/src/summary_image.adb`.

The producer and VM launcher have separate private temporary filesystems
limited to 5 GiB and 1 GiB respectively. Only QEMU receives KVM access.
The VM has 4 GiB RAM, no network adapter, no host shares and no persistent
disk. The guest runs the native profile as an unprivileged user after a
Bubblewrap namespace probe. Temporary files disappear on exit.

Require a successful launcher exit. The output contains a SHA-256 digest
and a base64 verification record between `BEGIN_NATIVE_RECEIPT` and
`END_NATIVE_RECEIPT`. Check the digest after decoding. Keep this evidence
separate from the original failed verification. The replay has a fresh
project identity and cannot attest the original workspace, authorize
integration or activate production.
