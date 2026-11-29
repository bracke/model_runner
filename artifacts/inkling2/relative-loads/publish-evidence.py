from pathlib import Path
import json, hashlib, shutil, re
r=Path('/home/bent/Projekte/Ada/model_runner')
o=r/'artifacts/inkling2/obj/relative-loads'
d=r/'artifacts/inkling2/relative-loads'
h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
read=lambda p:json.loads(p.read_text())
rows={arm:read(o/'measurement'/arm/'result.json') for arm in ('control','candidate')}
assert all(v['status']=='passed'for v in rows.values())
assert rows['control']['comparison']['digest']==rows['candidate']['comparison']['digest']
for arm in rows:
 assert all(h(o/arm/p)==v for p,v in read(o/arm/'binary-sha256.json').items())
source=read(o/'candidate/source-sha256.json')
assert all(h(r/p)==v for p,v in source.items())
assert all(h(r/p)==v for p,v in read(o/'candidate/binary-sha256.json').items())
components={}
for arm in rows:
 text=(o/f'{arm}-component.log').read_text()
 m=re.search(r'component tok/s=\s*(\S+) seconds=\s*(\S+) checksum=\s*(\S+)',text)
 assert m
 components[arm]={'scored_position_tok_s':float(m[1]),'seconds':float(m[2]),'checksum':m[3],
                  'iterations':1000000,'scored_positions_per_iteration':8}
assert components['control']['checksum']==components['candidate']['checksum']
def cp(src,name):
 p=d/name;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(src,p)
def save(p,v):p.write_text(json.dumps(v,indent=2)+'\n')
for name in ('change.patch','previous-selection.json','prompt-sha256.json','protocol.json',
             'control-component.log','candidate-component.log','candidate-build.log','control-build-final.log'):
 cp(o/name,name)
cp(Path('/tmp/inkling-relative-run.py'),'run-comparison.py')
cp(Path(__file__),'publish-evidence.py')
cp(o/'turns/01.txt','turns/01.txt')
for arm in rows:
 for name in ('source-sha256.json','binary-sha256.json'):cp(o/arm/name,Path(arm)/name)
 shutil.copytree(o/'measurement'/arm,d/'measurement'/arm,dirs_exist_ok=True)
shutil.copytree(o/'qualification',d/'qualification',dirs_exist_ok=True)
q=read(o/'qualification/evidence.json')
for c in q['cases']:c['log']=str((d/'qualification'/Path(c['log']).name).relative_to(r))
save(d/'qualification/evidence.json',q)
rates={arm:{k:float(v['comparison'][k])for k in('prefill_tok_s','decode_tok_s','first_text_ms')}for arm,v in rows.items()}
phases={}
for arm in rows:
 text=(o/'measurement'/arm/'stderr.log').read_text()+'\n'+(o/'measurement'/arm/'stdout.log').read_text()
 phases[arm]={m[1]:float(m[2])for m in re.finditer(r'^\s+(NORMALIZING|PROJECTING|ATTENDING|FEEDING|JOINING|READING_OUT)\s+([\d.]+) s',text,re.MULTILINE)}
 m=re.search(r'4096 new prompt tokens of\s*4096,\s*([\d.]+) s reading them,\s*64 generated in\s*([\d.]+) s',
             (o/'measurement'/arm/'stderr.log').read_text())
 if m:rates[arm].update(prefill_seconds=float(m[1]),decode_seconds=float(m[2]))
e={'schema':'model_runner.inkling2_relative_loads.v1','status':'passed','selected':True,
 'finished_at':rows['candidate']['finished_at'],
 'checkpoint':read(o/'previous-selection.json')['checkpoint'],
 'source_manifest':'artifacts/inkling2/relative-loads/candidate/source-sha256.json',
 'protocol':'artifacts/inkling2/relative-loads/protocol.json',
 'change':'Width-16, fully active eight-position relative-bias tiles use contiguous row loads and an AVX2 register transpose, preserving separate binary32 channel multiplication/addition. Existing masked-gather and unsupported-host fallbacks remain.',
 'source_inputs_verified':len(source),'compiled_source_changes_since_v34':['src/library/model_runner-kernels.adb','tests/src/tests-inkling_cases.adb'],
 'qualification':q,'component':components,'measurement':rows,'rates':rates,'phase_seconds_prefill_and_decode':phases,
 'same_output_digest':True,'same_prompt_and_generated_counts':True,
 'numerical_tolerances_changed':False,'new_allocations':False,'prior_optimizations_retained':True,
 'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],
 'limitations':['One fresh session per build, in control/candidate order, without confidence intervals.',
 'Component tok/s counts eight scored positions per call; it is not model generation throughput.',
 'One 4096/64 native CPU, IQ3_S/Q4T workload with drafting off; no fresh DSpark, tool-task, Vulkan or 16K/32K throughput result.',
 'Fresh target sessions do not imply cold OS file caches.']}
e['limitations'].append('Sampled scope peaks count cgroup-charged pages and can omit already-shared mapped weights; peak process RSS is recorded separately.')
save(r/'docs/inkling2-relative-loads-evidence.json',e);save(d/'results.json',e)
gain=100*(rates['candidate']['prefill_tok_s']/rates['control']['prefill_tok_s']-1)
report=f'''# Contiguous relative-bias loads

Native CPU inference with IQ3_S weights and Q4T measured
**{rates['control']['prefill_tok_s']:.2f} → {rates['candidate']['prefill_tok_s']:.2f} tok/s prefill**
on one fresh 4,096-token code prompt per build. Both generated 64 tokens with
the same output digest. Drafting was off; fixed three-loop execution, eight
workers, batch 128, context 4,352, int8 arithmetic and no repacking were retained.

| Full-model measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | {rates['control']['prefill_tok_s']:.3f} | {rates['candidate']['prefill_tok_s']:.3f} |
| Decode tok/s | {rates['control']['decode_tok_s']:.3f} | {rates['candidate']['decode_tok_s']:.3f} |
| Attention phase, prefill plus decode seconds | {phases['control']['ATTENDING']:.3f} | {phases['candidate']['ATTENDING']:.3f} |
| First text, seconds | {rates['control']['first_text_ms']/1000:.3f} | {rates['candidate']['first_text_ms']/1000:.3f} |
| Peak process RSS, GiB | {rows['control']['peak_process_rss_bytes']/2**30:.3f} | {rows['candidate']['peak_process_rss_bytes']/2**30:.3f} |

The observed prefill change is {gain:.2f}%. This is a single control/candidate
pair in that order, not a repeatability estimate. The existing turn-file mode
executes one fresh session per build without an automatic warmup or diagnostic
rerun. There is no prompt reuse. Both arms use the same pinned prompt hash and
checkpoint; no build, test or other model job ran during either measurement.
Each process ran under a 22 GiB scope with swap disabled.
Scope peaks count cgroup-charged pages and can omit already-shared mapped weights;
the table reports peak process RSS separately.

The existing relative-score operator now handles full eight-position tiles at
relative width 16 by loading complete row halves and transposing in registers.
It preserves all sixteen channel multiplies and adds in the original binary32
order; no FMA contraction or approximation is introduced. Partial relative
windows retain masked gathers. Other widths, dimensions and unsupported hosts
retain their existing behavior. There are no new persistent or temporary tensor
allocations, weight copies, cache layouts or backend abstractions.

The same test driver measured the relative-score component at
{components['control']['scored_position_tok_s']/1e6:.1f}M → {components['candidate']['scored_position_tok_s']/1e6:.1f}M tok/s.
Those units count eight scored positions per call and must not be presented as
model generation throughput. Both component checksums match. Exact scalar-oracle
checks now include width 16 as well as 1, 4, 8 and 32, full and partial extents,
nonzero array bounds and malformed calls that must not write output.

All 96 focused native CPU/Vulkan, sampler, generation and agent regression cases
passed. Existing independent Inkling fixtures, protected integer kernels and
shader inputs are unchanged. The prior native DSpark retry improvement and all
other v34 optimizations remain. No new full release or full-checkpoint independent
conformance result is claimed. DSpark, tool tasks, Vulkan and 16K/32K performance
were not remeasured for this CPU kernel change.

[Machine-readable evidence](inkling2-relative-loads-evidence.json) and
[commands, source patches, prompt, hashes and logs](../artifacts/inkling2/relative-loads/)
retain the comparison. Model weights and executables remain outside the portable
artifact bundle.
'''
(r/'docs/inkling2-relative-loads.md').write_text(report)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'rates':rates,'prefill_change_percent':gain,'digest':rows['candidate']['comparison']['digest']},indent=2))
