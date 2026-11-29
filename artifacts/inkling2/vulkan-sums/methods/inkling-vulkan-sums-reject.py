from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-sums';d=r/'artifacts/inkling2/vulkan-sums'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed'and a['digest']==b['digest']and q['status']=='passed'and q['total']==80 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items())and all(sha(r/n)==h for n,h in bins.items())
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==10
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n]
 patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);(d/'rejected-candidate.patch').write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','restored-source-sha256.json'),('candidate/source-sha256.json','rejected-source-sha256.json'),('candidate/binary-sha256.json','rejected-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json')]:shutil.copy2(o/src,d/dst)
for n in ['restored-regression.log','integer-regression.log','probe-regression.log','pipeline-proof.log','tests-build.log','restored-tests-build.log','root-build.log','shader-generation-restored.log','compact-bits.json']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-query'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for n in ['inkling-vulkan-sums-shaders.py','inkling-vulkan-sums-bits.py','inkling-vulkan-sums-qualify.py','inkling-vulkan-sums-measure.py','inkling-vulkan-sums-freeze.py','inkling-vulkan-sums-proof.gdb','inkling-vulkan-sums-reject.py']:shutil.copy2(Path('/tmp')/n,methods/n)
import subprocess
compilers=[]
for name in ['/usr/bin/glslangValidator','/home/bent/.local/share/claude-scratch/model_runner/glslang/inst/bin/glslang']:
 p=Path(name);compilers.append({'path':name,'sha256':sha(p),'version':subprocess.run([name,'--version'],capture_output=True,text=True,check=True).stdout})
save(d/'shader-compilers.json',compilers)
for label,manifest in [('before',base),('candidate',cur)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n)
   archive.add(p,arcname=n,recursive=False)
# Restore only this experiment's ten inputs and the previously qualified native binaries.
prior=r/'artifacts/inkling2/obj/gsq-vulkan-query/candidate';priorbins=load(prior/'binary-sha256.json')
for n,h in priorbins.items():assert sha(prior/n)==h
for n in changes:shutil.copy2(o/'before'/n,r/n)
for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
assert all(sha(r/n)==h for n,h in base.items())
save(d/'restoration.json',{'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'native_binaries_restored_from_previous_qualified_snapshot':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')})
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']}
e={'schema':'model_runner.inkling2_vulkan_sums.v1','status':'rejected; no measured speed improvement; previous qualified native source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'experiment':['Precompute sixteen exact signed 12-bit activation sums per256-code block in six existing duplicate-scale words.','Consume cached sums in Q4_K/Q5_K/Q6_K single-query and four-query correction terms, preserving floating accumulation order.','Track layout validity through mixed GSQ/K packing reuse and preserve all164previous SPIR-V variants.','An initial constant-folded precision branch failed exact comparison by two ULP. Restoring the dynamic branch corrected it before model timing.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'pipeline_handles':str((d/'pipeline-proof.log').relative_to(r)),'compact_bits':str((d/'compact-bits.json').relative_to(r)),'real_generation':'Same64-token digest as saved native build; no new independent full-checkpoint conformance run.','restoration':str((d/'restoration.json').relative_to(r))},'rejected_build':{'source_manifest':str((d/'rejected-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'rejected-binary-sha256.json').relative_to(r)),'patch':str((d/'rejected-candidate.patch').relative_to(r)),'compilers':str((d/'shader-compilers.json').relative_to(r))},'selection':'Previous native four-query projection build retained. No performance change selected from this experiment.','limitations':['One candidate warmup and one measured2048/64pass compared with saved control. No control rerun or confidence intervals; sub-percent differences do not establish a statistically significant regression, but provide no evidence for selecting extra complexity.','No fresh CPU,16K/32K,full-release or coding-quality benchmark.','Process RSS excludes some driver allocations on the shared-memory GPU.']}
for key in ['experiment','limitations']:
 e[key]=[s.replace('per256','per 256').replace('all164previous','all 164 previous').replace('measured2048/64pass','measured 2048/64 pass').replace('CPU,16K/32K,full-release','CPU, 16K/32K, full-release')for s in e[key]]
e['verification']['real_generation']=e['verification']['real_generation'].replace('Same64-token','Same 64-token')
save(r/'docs/inkling2-vulkan-sums-evidence.json',e)
(r/'docs/inkling2-vulkan-sums.md').write_text(f'''# Cached Vulkan activation sums: not selected

Caching exact activation correction sums did not improve the measured native
Inkling run. The previous qualified GPU source and binaries have been restored.
IQ3_S weights, Q4T and three loops are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Experiment |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

Both outputs have digest `{b['digest']}`. This is one measured candidate pass
following the existing internal warmup, compared with the saved previous GPU
measurement. The control was not rerun. Differences are {gain['prefill_tok_s']:+.2f}%
prefill and {gain['decode_tok_s']:+.2f}% decode; they are too small to establish
a regression without repeated measurements, and offer no evidence of a gain.
No extra performance run was started.

Both configurations use eight threads, batch 128, integer activations,
context 2304, a 12 GiB device budget and a 20 GiB process scope with swap
disabled. Repacking, drafting and timeline capture are off. CPU remains the
prior recommendation; it was not timed again.

The experiment packed sixteen exact signed 12-bit sums of sixteen activation
codes into six existing duplicate-scale words per 256-code block, preserving
the first scale and buffer offsets. Q4_K/Q5_K/Q6_K single-query and four-query
kernels read those sums instead of recomputing integer correction terms for
every weight row. No tensor buffer growth or floating weight expansion was
needed. A layout-validity flag protected input reuse across GSQ/K consumers.
All 164 original SPIR-V variants remained byte-identical.

The corrected candidate passed all 80 focused registered checks and exact
scalar comparisons across five formats, counts 1..17 and tile boundaries to
128, 2/10 matrix rows, extreme scales, untouched tails and mixed-format reuse.
Another 2,448 exact comparisons isolated minimum coefficients. The compact
encoding passed 65,536 position/value cases and 1,048,576 decoded-value checks.
The protected CPU integer kernel and all 254 original fixture files stayed
unchanged. GDB confirmed live cached-sum pipeline handles.

An initial constant-folded packer precision branch caused a two-ULP Q5_K
mismatch. Restoring the original dynamic branch fixed the exact comparisons
before timing. No tolerance was relaxed. Correctness alone did not justify
keeping an optimization without a measured benefit.

The rejected patch, logs, exact build manifests and reproducible methods are
retained in [the experiment artifacts](../artifacts/inkling2/vulkan-sums/).
[Restoration evidence](../artifacts/inkling2/vulkan-sums/restoration.json)
checks every task-start source/fixture hash and both restored native binaries.
The canonical selected evidence and previous performance result are unchanged.
See [the machine-readable report](inkling2-vulkan-sums-evidence.json).

These focused tests and a matching generation digest are not a new independent
full-checkpoint conformance suite. Optional checkpoint tests retain their
existing environment requirements. No full release, 16K/32K, comparative CPU
or autonomous coding benchmark is claimed.
''')
save(o/'state.json',{'status':'complete; experiment rejected, previous qualified native build restored','evidence':'docs/inkling2-vulkan-sums-evidence.json','qualified_candidate_cases':80,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'rejected and restored','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':a['prefill_tok_s'],'selected_decode_tok_s':a['decode_tok_s'],'single_sample_change_percent':gain}))
