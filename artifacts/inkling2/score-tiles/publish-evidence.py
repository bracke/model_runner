from pathlib import Path
import json, hashlib, shutil, re, sys
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/score-tiles';d=r/'artifacts/inkling2/score-tiles'
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
selected=len(sys.argv)>1 and sys.argv[1]=='select'
rows={a:read(o/'measurement'/a/'result.json')for a in('control','candidate')}
assert all(v['status']=='passed'for v in rows.values())
assert rows['control']['comparison']['digest']==rows['candidate']['comparison']['digest']
source=read(o/'candidate/source-sha256.json')
installed='candidate'if selected else'control'
assert all(h(r/p)==v for p,v in read(o/installed/'source-sha256.json').items())
for a in rows:assert all(h(o/a/p)==v for p,v in read(o/a/'binary-sha256.json').items())
assert all(h(r/p)==v for p,v in read(o/installed/'binary-sha256.json').items())
def cp(src,name):
 p=d/name;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(src,p)
def save(p,v):p.write_text(json.dumps(v,indent=2)+'\n')
for name in ('change.patch','previous-selection.json','prompt-sha256.json','protocol.json','control-exact.log','control-build.log','candidate-build.log'):
 cp(o/name,name)
cp(Path('/tmp/inkling-score-tiles-run.py'),'run-comparison.py');cp(Path(__file__),'publish-evidence.py');cp(o/'turns/01.txt','turns/01.txt')
for a in rows:
 for name in ('source-sha256.json','binary-sha256.json'):cp(o/a/name,Path(a)/name)
 shutil.copytree(o/'measurement'/a,d/'measurement'/a,dirs_exist_ok=True)
shutil.copytree(o/'setup-rejections',d/'setup-rejections',dirs_exist_ok=True)
shutil.copytree(o/'diagnostics',d/'diagnostics',dirs_exist_ok=True)
cp(Path('/tmp/inkling-score-tiles-warm-control.py'),'run-warm-control.py')
shutil.copytree(o/'qualification',d/'qualification',dirs_exist_ok=True)
q=read(o/'qualification/evidence.json')
for c in q['cases']:c['log']=str((d/'qualification'/Path(c['log']).name).relative_to(r))
save(d/'qualification/evidence.json',q)
restored=None
if not selected:
 shutil.copytree(o/'qualification-restored',d/'qualification-restored',dirs_exist_ok=True)
 restored=read(o/'qualification-restored/evidence.json');assert restored['status']=='passed'
 for c in restored['cases']:c['log']=str((d/'qualification-restored'/Path(c['log']).name).relative_to(r))
 save(d/'qualification-restored/evidence.json',restored)
rates={a:{k:float(v['comparison'][k])for k in('prefill_tok_s','decode_tok_s','first_text_ms')}for a,v in rows.items()}
phases={}
io={}
for a in rows:
 text=(o/'measurement'/a/'stderr.log').read_text()+'\n'+(o/'measurement'/a/'stdout.log').read_text()
 phases[a]={m[1]:float(m[2])for m in re.finditer(r'^\s+(NORMALIZING|PROJECTING|ATTENDING|FEEDING|JOINING|READING_OUT)\s+([\d.]+) s',text,re.MULTILINE)}
 timing=(o/'measurement'/a/'time.txt').read_text()
 io[a]={}
 for key,label in [('major_faults','Major (requiring I/O) page faults'),('file_system_inputs','File system inputs')]:
  m=re.search(re.escape(label)+r':\s*(\d+)',timing)
  if m:io[a][key]=int(m[1])
gain=100*(rates['candidate']['prefill_tok_s']/rates['control']['prefill_tok_s']-1)
e={'schema':'model_runner.inkling2_score_tiles.v1','status':'passed','selected':selected,'finished_at':max(v['finished_at']for v in rows.values()),
 'change':'Grouped CPU attention proves complete eight-position score tiles once, finishes them without per-lane window checks and stores the contiguous row. Checked boundary tiles and exact chronological arithmetic remain.',
 'source_manifest':'artifacts/inkling2/score-tiles/candidate/source-sha256.json','source_inputs_verified':len(source),
 'installed_source_manifest':'artifacts/inkling2/score-tiles/'+installed+'/source-sha256.json',
 'installed_source_changes_since_v35':(['src/library/model_runner-llama-inkling_evaluate.adb','tests/src/tests-inkling_cases.adb']if selected else['tests/src/tests-inkling_cases.adb']),
 'compiled_source_changes_since_v35':['src/library/model_runner-llama-inkling_evaluate.adb','tests/src/tests-inkling_cases.adb'],
 'checkpoint':read(o/'previous-selection.json')['checkpoint'],'qualification':q,'restored_qualification':restored,'installed_build':installed,'measurement':rows,'rates':rates,'phase_seconds_prefill_and_decode':phases,'io_counters':io,
 'same_output_digest':True,'same_prompt_and_generated_counts':True,'numerical_tolerances_changed':False,'new_allocations':False,
 'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],'prior_optimizations_retained':True,
 'observed_prefill_change_percent':gain,
 'limitations':['One warmed fresh session per build, candidate then control, without confidence intervals. An initial cold-control run incurred 38228 major faults and is retained separately, excluded from this pair.',
 'One rejected control preflight loaded no model; it is retained separately. Both measured arms honor the existing host-idle guard with --wait 5.',
 '4K/64 native CPU IQ3_S/Q4T with drafting off only; no new DSpark, tool-task, Vulkan, or 16K/32K performance result.',
 'OS file caches are not reset. Scope peaks count charged pages and can omit already-shared mapped weights; process RSS is recorded separately.']}
save(r/'docs/inkling2-score-tiles-evidence.json',e);save(d/'results.json',e)
report=f'''# Complete attention score tiles

The native CPU 4K/64 comparison measured **{rates['control']['prefill_tok_s']:.2f} → {rates['candidate']['prefill_tok_s']:.2f} tok/s prefill**
and **{rates['control']['decode_tok_s']:.2f} → {rates['candidate']['decode_tok_s']:.2f} tok/s decode**.
Both builds read 4,096 new prompt tokens, generated 64 tokens and produced the
same output digest. Selection: **{'retained' if selected else 'not retained'}**.

| Measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | {rates['control']['prefill_tok_s']:.3f} | {rates['candidate']['prefill_tok_s']:.3f} |
| Decode tok/s | {rates['control']['decode_tok_s']:.3f} | {rates['candidate']['decode_tok_s']:.3f} |
| Attention, prefill plus decode seconds | {phases['control']['ATTENDING']:.3f} | {phases['candidate']['ATTENDING']:.3f} |
| Major page faults | {io['control']['major_faults']} | {io['candidate']['major_faults']} |
| First emitted text, seconds | {rates['control']['first_text_ms']/1000:.3f} | {rates['candidate']['first_text_ms']/1000:.3f} |
| Peak process RSS, GiB | {rows['control']['peak_process_rss_bytes']/2**30:.3f} | {rows['candidate']['peak_process_rss_bytes']/2**30:.3f} |

The observed prefill change is {gain:.2f}%. This is one warmed fresh session per
build, candidate then control, not an estimate of repeatability. Both use the same
pinned code prompt, IQ3_S checkpoint, Q4T cache, three loops, eight CPU workers,
batch 128, context 4,352, int8 arithmetic, no repacking and drafting off. The
existing full-turn benchmark skips automatic warmup and diagnostic reruns. No
build, test or other model workload was launched concurrently with a measurement.

An initial control preflight was refused by the existing host-load guard before
model loading. It is retained as a rejected setup, not a measured inference run.
An initial full control then incurred 38,228 major page faults reading weights;
that cold-cache run is retained under diagnostics and excluded from the paired
speed claim. The already-warmed candidate was followed by one warmed control.
All measured arms use `--wait 5` and honor that same guard.
Each process has a 22 GiB scope with swap disabled. Scope memory can undercount
shared mapped weights; the table reports peak process RSS.

The candidate changed the existing adapter's grouped attention loop. A complete
eight-position tile proves its causal and sliding-window bounds once per query.
It retains the original learned bias, sink, scaling and chronological maximum
fold, then copies the contiguous score row. Boundary tiles retain the checked
per-position path. Non-fused attention still stores raw scores before its normal
finish. No allocation, cache format, physical/logical layer mapping, backend
ownership or quantization changes are introduced.

The unchanged control first passed expanded scalar and partition comparisons.
The candidate passed all {q['total']} focused native CPU/Vulkan, generation, sampling
and agent cases. Added checks compare scalar execution with partitions of 2, 3,
4, 7, 8, 9, 15, 16, 17, 31 and 32 tokens, using exact logits under exact and Q4T
caches. Existing independent fixture files and tolerances are unchanged. The
v35 relative-load kernel and earlier DSpark retry optimization remain intact.
The production executable was restored byte-for-byte to v35. The additional
passing exact-partition tests remain, and the restored build passed the same
96 focused cases. The candidate's slower result is not retained in inference.
No new full release or full-checkpoint independent conformance result is claimed.

[Structured evidence](inkling2-score-tiles-evidence.json) and
[prompt, commands, source patch, hashes and logs](../artifacts/inkling2/score-tiles/)
retain the experiment. Executables and model weights remain outside the portable
artifact bundle.
'''
(r/'docs/inkling2-score-tiles.md').write_text(report)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'selected':selected,'rates':rates,'phases':phases,'prefill_change_percent':gain},indent=2))
