from pathlib import Path
import json, hashlib, shutil, difflib, datetime, re

repo = Path('/home/bent/Projekte/Ada/model_runner')
obj = repo / 'artifacts/inkling2/obj/dspark-work-trial'
dest = repo / 'artifacts/inkling2/work-comparison'
protocol = json.loads((obj / 'protocol.json').read_text())
rows = []
for case, mode in protocol['plan']:
    p = obj / 'attempts' / f'{case}-{mode}'
    assert (p / 'result.json').exists(), f'Attempt unfinished: {p.name}'
    row = json.loads((p / 'result.json').read_text())
    stdout = (p / 'stdout.log').read_text()
    work = re.findall(r'; time: ([0-9.]+) s -- prompts read', stdout)
    row['reported_work_seconds'] = [float(v) for v in work]
    row['reported_work_seconds_sum'] = sum(row['reported_work_seconds'])
    generations = json.loads((p / 'generation-metrics.json').read_text())
    completed = [v for v in generations if v['reason'] != 'cancelled']
    cancelled = [v for v in generations if v['reason'] == 'cancelled']
    prefill_ns = sum(v['prefill_ns'] for v in completed)
    decode_ns = sum(v['decode_ns'] for v in completed)
    read_tokens = sum(v['prompt_tokens'] - v['reused_tokens'] for v in completed)
    row['completed_generations'] = {
        'calls':len(completed),
        'prompt_read_tokens':read_tokens,
        'prompt_reused_tokens':sum(v['reused_tokens'] for v in completed),
        'prefill_tok_s':read_tokens * 1e9 / prefill_ns if prefill_ns else None,
        'decode_tok_s':sum(v['generated_tokens'] for v in completed) * 1e9 / decode_ns if decode_ns else None,
    }
    row['cancelled_generation_requests'] = cancelled
    row['artifact'] = f'artifacts/inkling2/work-comparison/attempts/{p.name}'
    rows.append(row)

digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
source = json.loads((obj / 'candidate/source-sha256.json').read_text())
assert all(digest(repo / p) == h for p, h in source.items()), 'Source changed during comparison'
binary = json.loads((obj / 'candidate/binary-sha256.json').read_text())
assert all(digest(obj / 'candidate' / p) == h for p, h in binary.items()), 'Frozen binary changed'
previous_source = json.loads((repo / 'artifacts/inkling2/dspark-work/candidate-source-sha256.json').read_text())
changed_inputs = sorted(p for p in source if previous_source.get(p) != source[p])
allowed_inputs = set(json.loads((obj / 'before-sha256.json').read_text()))
assert set(changed_inputs) <= allowed_inputs, 'Unexpected source changes since v32'
assert source['src/library/model_runner-quantization-integers-kernels.adb'] == 'c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
restored = json.loads((obj / 'setup-rejections/parent-project-restoration/restoration.json').read_text())
parent_hashes = {p: digest(repo / '.model_runner' / p) for p in restored['after_hashes']}
assert parent_hashes == restored['after_hashes'], 'Parent state changed after restoration'

dest.mkdir(parents=True, exist_ok=True)
def cp(src, name):
    out = dest / name
    out.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, out)
def save(p, value):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(value, indent=2) + '\n')

protocol['status'] = 'complete'
protocol['finished_at'] = max(r['finished_at'] for r in rows)
save(obj / 'protocol.json', protocol)
cp(obj / 'protocol.json', 'protocol.json')
cp(Path('/tmp/inkling-work-trial-run.py'), 'run-comparison.py')
cp(Path(__file__), 'publish-comparison.py')
for src, name in [('candidate/source-sha256.json','candidate-source-sha256.json'),
                  ('candidate/binary-sha256.json','candidate-binary-sha256.json'),
                  ('candidate/resource-sha256.json','candidate-resource-sha256.json'),
                  ('before-sha256.json','before-sha256.json'),
                  ('before-selected.json','previous-selection.json'),
                  ('build-root-guard-final.log','build.log'),
                  ('grader-controls.log','grader-controls.log'),
                  ('metrics-check.log','metrics-check.log'),
                  ('isolation-guard.log','isolation-guard.log'),
                  ('isolation-outside-smoke.log','isolation-outside-smoke.log')]:
    cp(obj / src, name)
shutil.copytree(obj / 'qualification', dest / 'qualification', dirs_exist_ok=True)
cp(obj / 'setup-rejections/parent-project-restoration/restoration.json', 'setup/restoration.json')

patch = []
for before in sorted((obj / 'before').rglob('*')):
    if before.is_file():
        rel = before.relative_to(obj / 'before')
        patch.extend(difflib.unified_diff(before.read_text().splitlines(True),
                                         (repo / rel).read_text().splitlines(True),
                                         fromfile='a/' + str(rel), tofile='b/' + str(rel)))
(dest / 'change.patch').write_text(''.join(patch))

parity = {}
for case in protocol['scenarios']:
    arms = {}
    for mode in protocol['modes']:
        p = obj / 'attempts' / f'{case}-{mode}'
        g = json.loads((p / 'generation-metrics.json').read_text())
        arms[mode] = [(v['prompt_sha256'],v['reply_sha256']) for v in g]
    parity[case] = {'turn_counts': {m:len(a) for m,a in arms.items()},
                    'all_prompt_and_reply_hashes_identical': all(v == arms['off'] for v in arms.values())}
    completed_arms = {}
    for mode in protocol['modes']:
        g = json.loads((obj / 'attempts' / f'{case}-{mode}' / 'generation-metrics.json').read_text())
        completed_arms[mode] = [(v['prompt_sha256'],v['reply_sha256']) for v in g if v['reason'] != 'cancelled']
    parity[case]['completed_prompt_and_reply_hashes_identical'] = all(v == completed_arms['off'] for v in completed_arms.values())

for row in rows:
    name = f"{row['case']}-{row['mode']}"
    p = obj / 'attempts' / name
    for f in ('result.json','running.json','generation-metrics.json','agent-metrics.json',
              'settings.json','stdout.log','stderr.log','time.txt'):
        cp(p / f, Path('attempts') / name / f)
    for log in (p / 'projects').glob('*-live.txt'):
        cp(log, Path('attempts') / name / log.name)
    for project in (p / 'projects').iterdir():
        if not project.is_dir() or project.name.endswith('-verifier'):
            continue
        for pattern in ('src/*','tests/*','.trial*','.model_runner/tasks/*.rec'):
            for f in project.glob(pattern):
                if f.is_file():
                    cp(f, Path('attempts') / name / 'project' / f.relative_to(project))

qualification = json.loads((obj / 'qualification/evidence.json').read_text())
for case in qualification['cases']:
    case['log'] = case['log'].replace('artifacts/inkling2/obj/dspark-work-trial/', 'artifacts/inkling2/work-comparison/')
save(dest / 'qualification/evidence.json', qualification)
evidence = {
    'schema':'model_runner.inkling2_work_comparison.v1',
    'status':'complete',
    'finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'protocol':'artifacts/inkling2/work-comparison/protocol.json',
    'checkpoint':protocol['target'],
    'binary_sha256':binary,
    'source_inputs_verified':len(source),
    'changed_source_inputs_since_v32':changed_inputs,
    'previous_fixture_and_shader_inputs_unchanged':True,
    'rows':rows,
    'parity':parity,
    'qualification':qualification,
    'parent_project_restoration':{
        'evidence':'artifacts/inkling2/work-comparison/setup/restoration.json',
        'state_still_matches_restoration':parent_hashes == restored['after_hashes'],
        'private_backups_published':False},
    'limitations':protocol['limitations'] + [
        'Native CPU only; no Vulkan throughput claim.',
        'All scenarios use the same saturating-Add requirement; this is a workflow comparison, not the planned 30-task adoption benchmark or a Qwen comparison.',
        'Ordinary context lookup, not the separate indexed n-gram mode.',
        'Scope memory charges omit already-shared file-cache pages; report peak process RSS separately.',
        'Wall time includes loading/setup/grading; reported work time is separately retained.',
        'For resumed cases, the harness stdout task timing describes the final invocation; total elapsed time and generation frames retain both invocations.',
        'Table rates and read/reuse counts exclude cancelled generation requests, whose requested token counts do not establish how many prompt tokens were actually evaluated. Raw native frames and aborted timers remain retained.',
        'Resumption discards cancelled target/draft session state under the existing lifecycle contract; it does not promise prefix reuse after cancellation.'
    ],
    'decision':'Keep drafting opt-in; use this task evidence rather than the repetitive raw benchmark to choose a mode.'
}
save(repo / 'docs/inkling2-work-comparison-evidence.json', evidence)
save(dest / 'results.json', evidence)
table = ['| Task | Drafting | Grade | Prefill tok/s | Decode tok/s | Elapsed s | Read / reused tokens | Peak RSS GiB |',
         '|---|---|---|---:|---:|---:|---:|---:|']
for row in rows:
    c = row['completed_generations']
    table.append(f"| {row['case']} | {row['mode']} | {row['independent_grade'] or row['status']} | {c['prefill_tok_s']:.2f} | {c['decode_tok_s']:.2f} | {row['elapsed_seconds']:.1f} | {c['prompt_read_tokens']} / {c['prompt_reused_tokens']} | {row['peak_process_rss_bytes']/2**30:.2f} |")
report = '''# Native Inkling `/work` comparison

All nine attempts passed independent grading, with identical prompt and reply
hashes across modes for every scenario. Drafting off had the highest decode rate
in each scenario. Lookup stayed close to the control; DSpark was slower and used
more memory. Keep drafting opt-in for these workloads. These single attempts do
not establish a general ranking across coding tasks.

One actual Ada task attempt per mode and scenario, using the same frozen native
build. Modes are drafting off, four-token ordinary context lookup, and seven-token
DSpark. The checkpoint is GSQ-RCO IQ3_S, with Q4T target KV, int8 arithmetic,
eight CPU workers, batch 128, 8K context, greedy sampling and low reasoning effort.
Fixed model loop count remains three. No external model executor was used.

The tasks are the existing `agent-trial edit` and `delegate-edit` fixtures. The
resumed edit is interrupted at its first tool announcement, reaccepted, then
continued in the same interactive process. Its two invocations have the same
900-second limit in every mode. Success requires the independent hidden grader;
model completion text alone is insufficient.

''' + '\n'.join(table) + '''

Prefill and decode rates sum completed native generation timers across root and
helpers. Cancelled requests are retained separately: their requested token counts
do not prove how many prompt tokens were actually evaluated. They remain included
in elapsed time, and raw counters are preserved in the evidence.
Elapsed time includes startup, loading, setup, work and grading. Native work
figures, prompt/reply SHA-256s, proposals, acceptance and per-role metrics are in
the linked evidence. Root work figures already include helper wall time and must
not be added to helper wall time again. For resumed cases the stdout task timing
describes the final invocation; elapsed time includes both invocations.
Peak RSS is the largest process RSS;
sampled scope memory can undercount shared mapped weights.

This is one attempt per cell, without a confidence interval or task warmup.
All scenarios use the same saturating-Add requirement, so this is a workflow
comparison rather than the planned 30-task adoption benchmark or a Qwen comparison.
The saved raw CPU control remains
26.65 tok/s prefill / 16.59 tok/s decode under its different 2048/512 protocol.
These actual coding prompts do not reproduce that decode rate.

Generation instrumentation is opt-in under `MODEL_RUNNER_REPORT_SETTINGS=1`;
it hashes existing prompt/reply strings and records existing timers without token
capture or changes to inference mathematics. The trial harness now forwards its
existing output-directory option, supports interruption/resumption, writes a live
log outside the actor tree, and refuses an unconfined actor beneath an initialized
parent project. The same frozen binary passed 96 focused AUnit checks and grader
controls before measurement. No build or other model workload ran alongside a
timed attempt.

An initial rejected setup inherited the repository's project and changed its
configuration. That state was restored before any measured attempt; no task or
requirement was changed. All measured actors ran under `/tmp`, with a new parent
project guard. The restoration hashes still match after the comparison. Private
parent-state backups remain excluded from the portable artifacts.

See [machine-readable evidence](inkling2-work-comparison-evidence.json),
[protocol and retained logs](../artifacts/inkling2/work-comparison/), and the
[implementation](inkling2-dspark-work.md).
'''
(repo / 'docs/inkling2-work-comparison.md').write_text(report)
save(dest / 'checksums.json', {str(p.relative_to(dest)):digest(p) for p in sorted(dest.rglob('*')) if p.is_file() and p.name != 'checksums.json'})
print(json.dumps({'attempts':len(rows),'passed':sum(r['verified']for r in rows),'parity':parity},indent=2))
