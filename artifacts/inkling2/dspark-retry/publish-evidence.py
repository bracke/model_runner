from pathlib import Path
import json, hashlib, shutil

root = Path('/home/bent/Projekte/Ada/model_runner')
obj = root / 'artifacts/inkling2/obj/dspark-retry'
experiment = root / 'artifacts/inkling2/obj/dspark-backoff-batch'
dest = root / 'artifacts/inkling2/dspark-retry'
attempt = obj / 'attempts/short-edit-dspark'
control = root / 'artifacts/inkling2/work-comparison/attempts/short-edit-dspark'
after = json.loads((attempt / 'result.json').read_text())
before = json.loads((control / 'result.json').read_text())
assert after['verified']
assert after['decode_tok_s'] > before['decode_tok_s'], 'Review selection: no observed decode improvement'
assert after['drafted_tokens'] < before['drafted_tokens'], 'Retry change did not reduce proposed work'
new_frames = json.loads((attempt / 'generation-metrics.json').read_text())
old_frames = json.loads((control / 'generation-metrics.json').read_text())
signature = lambda rows: [(v['prompt_sha256'],v['reply_sha256']) for v in rows]
assert signature(new_frames) == signature(old_frames)
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
source = json.loads((obj / 'candidate/source-sha256.json').read_text())
assert all(digest(root / p) == h for p,h in source.items())
binary = json.loads((obj / 'candidate/binary-sha256.json').read_text())
assert all(digest(obj / 'candidate' / p) == h for p,h in binary.items())
resources = json.loads((obj / 'candidate/resource-sha256.json').read_text())
assert all(digest(obj / 'candidate' / p) == h for p,h in resources.items())

def cp(src, name):
    target = dest / name
    target.parent.mkdir(parents=True,exist_ok=True)
    shutil.copy2(src,target)
def save(p,v):
    p.parent.mkdir(parents=True,exist_ok=True)
    p.write_text(json.dumps(v,indent=2)+'\n')
def qualification(src, prefix):
    shutil.copytree(src / 'qualification', dest / prefix / 'qualification', dirs_exist_ok=True)
    data = json.loads((src / 'qualification/evidence.json').read_text())
    for case in data['cases']:
        case['log'] = str((dest / prefix / 'qualification' / Path(case['log']).name).relative_to(root))
    save(dest / prefix / 'qualification/evidence.json',data)
    return data
def archive_attempt(src, prefix):
    for name in ('result.json','generation-metrics.json','agent-metrics.json','settings.json',
                 'running.json','stdout.log','stderr.log','time.txt'):
        cp(src / name,Path(prefix) / name)
    for log in (src / 'projects').glob('*-live.txt'):
        cp(log,Path(prefix) / log.name)
    for project in (src / 'projects').iterdir():
        if project.is_dir() and not project.name.endswith('-verifier'):
            for pattern in ('src/*','.trial*','.model_runner/tasks/*.rec'):
                for p in project.glob(pattern):
                    if p.is_file(): cp(p,Path(prefix) / 'project' / p.relative_to(project))

for name in ('source-sha256.json','binary-sha256.json','resource-sha256.json'):
    cp(obj / 'candidate' / name,'candidate-'+name)
    cp(experiment / 'candidate' / name,Path('experiments/batching') / ('candidate-'+name))
for name in ('change.patch','previous-selection.json'):
    cp(obj / name,name)
cp(obj / 'build-final.log','build.log')
cp(obj / 'dspark-generation.log','dspark-generation.log')
cp(Path('/tmp/inkling-retry-run.py'),'run-comparison.py')
cp(Path(__file__),'publish-evidence.py')
for name in ('change.patch','decision.json','protocol.json','dspark-generation.log'):
    cp(experiment / name,Path('experiments/batching') / name)
checks = qualification(obj,Path('.'))
qualification(experiment,Path('experiments/batching'))
archive_attempt(attempt,Path('measurement'))
archive_attempt(experiment / 'attempts/short-edit-dspark',Path('experiments/batching/measurement'))
protocol = json.loads((obj / 'protocol.json').read_text())
protocol['status'] = 'complete'; protocol['finished_at'] = after['finished_at']
save(obj / 'protocol.json',protocol);save(dest / 'protocol.json',protocol)
decode_gain = 100 * (after['decode_tok_s']/before['decode_tok_s']-1)
wall_gain = 100 * (1-after['elapsed_seconds']/before['elapsed_seconds'])
data = {
    'schema':'model_runner.inkling2_dspark_retry.v1',
    'status':'passed',
    'finished_at':after['finished_at'],
    'selected':True,
    'change':'Inkling native DSpark timed-loss retry interval 64 -> 256 tokens; restored partial intervals retain the native minimum before doubling, capped at 1024. No batching experiment retained.',
    'source_manifest':'artifacts/inkling2/dspark-retry/candidate-source-sha256.json',
    'binary_sha256':binary,
    'qualification':checks,
    'source_inputs_verified':len(source),
    'frozen_resources_verified':len(resources),
    'control_artifact':'artifacts/inkling2/work-comparison/attempts/short-edit-dspark',
    'control':before,
    'measurement':after,
    'same_prompt_and_reply_hashes':True,
    'matched_generation_calls':len(new_frames),
    'observed_decode_change_percent':decode_gain,
    'observed_elapsed_reduction_percent':wall_gain,
    'unselected_batching_experiment':json.loads((experiment / 'decision.json').read_text()),
    'previous_optimizations_retained':True,
    'numerical_tolerances_changed':False,
    'limitations':[
        'One candidate run versus a previously saved same-protocol control, not a fresh paired control or confidence interval.',
        'Prefill code is unchanged; observed prefill variation is not attributed to this policy.',
        'Longer pauses can delay discovery of newly profitable drafts until the bounded retry interval expires.',
        'No fresh Vulkan, drafting-off, delegated-task or resumed-task throughput measurement.',
        'The short edit is one workflow fixture, not the 30-task adoption benchmark.'
    ]
}
save(root / 'docs/inkling2-dspark-retry-evidence.json',data)
save(dest / 'results.json',data)
report = f'''# Native DSpark retry intervals

The short-edit `/work` run measured **{after['decode_tok_s']:.2f} tok/s decode**, versus **{before['decode_tok_s']:.2f} tok/s**
in the saved control, with identical prompts and replies and a passing independent
grade. Proposals fell from {before['drafted_tokens']} to {after['drafted_tokens']}. This is one candidate run against a saved
control; drafting remains opt-in.

The selected change keeps the native Inkling verifier, IQ3_S weights, Q4T target
cache and fixed three loops. After timing establishes that plain decoding is
faster, DSpark waits 256 tokens instead of 64 before probing again. A restored
partial pause does not shrink the next interval below its native minimum.
Existing doubling and the 1,024-token cap remain. Other architectures retain
their policy; optional hashed Inkling drafting already used this minimum.

The source-specific decision persists through retained agent turns and expires
normally. Fresh prefixes discard stale decisions. Sampling, permissions, session
ownership, target verification and numerical tolerances are unchanged. The
tradeoff is delaying a newly profitable drafting opportunity until the next probe.
There are no new allocations or model-weight copies.

One candidate short-edit `/work` attempt used exactly the prior task/settings,
including eight workers, batch 128, 8K context and greedy low-effort generation.
It passed independent grading. All {len(new_frames)} prompt/reply SHA-256 pairs match
the saved control; {after['generated_tokens']} generated tokens and {after['tool_calls']} tool calls match.

| Measurement | Saved control | Retry candidate |
|---|---:|---:|
| Prefill tok/s | {before['prefill_tok_s']:.2f} | {after['prefill_tok_s']:.2f} |
| Decode tok/s | {before['decode_tok_s']:.2f} | {after['decode_tok_s']:.2f} |
| Elapsed seconds, including setup and grade | {before['elapsed_seconds']:.1f} | {after['elapsed_seconds']:.1f} |
| Proposals / accepted | {before['drafted_tokens']} / {before['accepted_drafts']} | {after['drafted_tokens']} / {after['accepted_drafts']} |
| Prompt tokens read / reused | {before['prompt_read_tokens']} / {before['prompt_reused_tokens']} | {after['prompt_read_tokens']} / {after['prompt_reused_tokens']} |
| Peak process RSS, GiB | {before['peak_process_rss_bytes']/2**30:.2f} | {after['peak_process_rss_bytes']/2**30:.2f} |

The observed decode change is {decode_gain:.1f}%; elapsed time fell {wall_gain:.1f}%.
This is one candidate measurement against a saved same-protocol control, not a
fresh paired estimate. Prefill also varies despite unchanged prefill code, so
its difference is not claimed as an optimization. The earlier drafting-off
control remains 6.59 tok/s decode. Drafting remains opt-in.

The final release build passed 96 focused AUnit cases. Added native assertions
cover long-pause consumption, exact greedy output, paired positions, expiry,
renewed proposals and fresh-prefix invalidation. Existing fixtures, CPU/Vulkan
operators, agent dispatch, sampling and tool permissions remain covered. Only
generation policy and its tests differ from v33; decoder, quantization and shader
source inputs are unchanged. No full release qualification is claimed.

A preceding batching experiment passed the same 96 cases, including exact
auxiliary logits and cancellation recovery, but measured only 5.57 tok/s against
the 5.49 tok/s saved control while prefill also varied. That added state-management
complexity was not selected. Its patch, hashes, checks and measured attempt are
retained alongside this result; all earlier v33 work remains intact.

[Structured evidence](inkling2-dspark-retry-evidence.json) and
[reproducible commands, patches and logs](../artifacts/inkling2/dspark-retry/)
retain both candidates. Checkpoints and compiled executables remain outside the
portable artifact bundle.
'''
(root / 'docs/inkling2-dspark-retry.md').write_text(report)
save(dest / 'checksums.json',{str(p.relative_to(dest)):digest(p) for p in sorted(dest.rglob('*')) if p.is_file() and p.name != 'checksums.json'})
print(json.dumps({'decode_tok_s':after['decode_tok_s'],'decode_change_percent':decode_gain,
                  'elapsed_seconds':after['elapsed_seconds'],'proposed':after['drafted_tokens'],
                  'accepted':after['accepted_drafts'],'parity':True},indent=2))
