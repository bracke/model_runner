# Native process fixtures

From this directory run `alr build`. When selecting individual mains include
`test_fixture.adb` alongside `tests_main.adb` and `qualification_authority_probe.adb`.
Keep the executables in the same directory. The private coverage build also
selects the fixture main.

`Fixture_Programs.Install` copies the compiled `test_fixture` program into a
test workspace. The copy carries an action identifier and data such as an
expected message or the path to the version file. It works after a workspace
copy and needs no shell interpreter. Add new process behaviors as fixed Ada
actions. Use plain data when a test only checks permission bits.

Focused checks from this directory include

```text
alr exec -- bin/test_fixture --self-test
bin/tests test --only "the project state : a tool that will not say its version"
bin/tests test --only "the project state : held strict to its toolchain"
bin/tests test --only "Code Health contracts : automatic checks cannot broaden authority"
bin/tests test --only "command line and generation : /model goes on"
```

The interactive case also needs a built `../bin/model_runner` and a pseudo-terminal.
