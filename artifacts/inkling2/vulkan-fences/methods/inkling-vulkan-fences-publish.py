from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-fences';d=r/'artifacts/inkling2/vulkan-fences'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==82 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==4
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json')]:shutil.copy2(o/src,d/dst)
for n in ['tests-build.log','tests-build-qualified.log','root-build.log','legacy-attention-control.log','legacy-attention-control.json']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-packing'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['qualify.py','measure.py','freeze.py','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-fences-'+kind),methods/('inkling-vulkan-fences-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if(o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
pre=d/'preliminary-validation';pre.mkdir(exist_ok=True)
for p in(o/'preliminary-validation').rglob('*'):
 if p.is_file():
  dest=pre/p.relative_to(o/'preliminary-validation');dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,dest)
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-packing/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
reuse=[int(v)for v in re.findall(r'GPU packing reuses (\d+)',s)];assert reuse==[23040,46080]
e={'schema':'model_runner.inkling2_vulkan_fences.v1','status':'selected' if selected else 'not selected; qualified shared-input baseline retained','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Track the last reference-product reader of the shared packing descriptor, local to each Run. Retain the existing pre-pack read/write barrier while any descriptor reader is outstanding, including readers of the other region.','Skip the pre-pack barrier when no reader exists or a global compute dependency already completes all preceding reference readers. The pack-to-product shader-write/read visibility barrier remains unconditional. Publish completed preceding step indices after these global barriers.','Keep shared input packing, Q4T, all previous native shader optimizations, mathematical operations and buffer sizes. Add a diagnostic counter and exact regression assertions; no GPU allocation added.'],'preliminary_validation':{'status':'revised before any performance run','log':str((pre/'00.log').relative_to(r)),'reason':'Per-region tracking removed a barrier between disjoint halves sharing one descriptor; validation models the descriptor accesses together and reported write-after-read hazards. The final candidate conservatively waits for all descriptor readers.'},'synchronization_contract':'https://docs.vulkan.org/guide/latest/synchronization_examples.html','measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'packing_reuse_counters':{'after_warmup':reuse[0],'after_measured_pass':reuse[1],'measured_pass':reuse[1]-reuse[0],'unchanged_from_saved_control':True},'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'existing Alire release build, MODEL_RUNNER_PGO=off','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'No minimum percentage cutoff. Report both token rates and loading tradeoffs. One measured candidate pass against the saved control is not a confidence interval.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU, 16K/32K, full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Counter assertions validate redundant and required barriers in focused fixtures; the real-generation benchmark reports packing reuse but does not expose the new barrier counter.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
save(r/'docs/inkling2-vulkan-fences-evidence.json',e)
report=f'''# Native reference-packing synchronization

Status: {e['status']}. GSQ-RCO IQ3_S, Q4T and fixed three-loop execution remain.

| Same 2,048-token prompt and 64 output tokens | Saved shared-input control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

One measured candidate pass follows the existing internal warmup. The saved
control was not rerun. Both use eight threads, batch 128, integer activations,
context 2304, a 12 GiB device budget and a 20 GiB process scope with no swap.
No repacking, drafting or timeline capture. Both digests are `{b['digest']}`.
Observed changes are {gain['prefill_tok_s']:+.2f}% prefill and
{gain['decode_tok_s']:+.2f}% decode. Loading varies between samples; its cause
has not been isolated. A single run does not establish repeatability.

The engine tracks the last reader of the shared packing descriptor.
A repack retains its existing barrier while any reader is outstanding, even
when it read the other half of the packing allocation. It omits the barrier
when no reader exists, or a preceding global compute dependency has already
completed every preceding reference reader. After a packing
visibility barrier, the engine records completion through the preceding
step, excluding the current product, which has not dispatched yet. Every
actual product dispatch records the descriptor's new last reader, including
products reusing a packed activation. State is local to one Run.
The pack-write to product-read visibility barrier always remains.
A preliminary per-region candidate was revised before timing after validation
reported shared-descriptor write-after-read hazards. Its log and source are
retained with the experiment; the final candidate keeps those dependencies.

This follows Vulkan's distinction between read-to-write execution ordering
and write-to-read visibility, described in the
[official synchronization examples](https://docs.vulkan.org/guide/latest/synchronization_examples.html).
The validated all-reference sequence permits no other packing-region writer.
Ordinary rounded products and normalization keep their existing logic.
No shader, quantization, route ordering or GPU allocation changes.
The engine adds one Natural diagnostic counter for skipped pre-pack barriers.

All 82 focused checks passed with the Khronos validation layer and synchronization
validation requested. All 59 native Inkling checks have no synchronization
hazards. The ordinary-attention regression test reports 18 write-after-read
and 36 read-after-write diagnostics, identical to an untimed run of that
test with the frozen pre-change binary. Its log and diagnostic counts are
retained separately; those existing issues are not fixed here. Logs also report an existing
`VUID-RuntimeSpirv-LocalSizeId-06434` initialization error: unchanged shaders
use LocalSizeId without the maintenance4 feature enabled. This is recorded
separately in the evidence; this experiment does not claim a clean core-validation
run or fix that feature-enablement issue. No unexpected validation error was allowed. The interleaved tests assert one skipped redundant barrier per chained-width
run, and no skipped barriers for independent inputs or the oversized fallback.
The A/B/B/A/B/A fixture exercises adjacent reuse, anchor reuse and a scratch
overwrite still requiring a reader barrier. Different offsets, Q8_0/Q4_K
layouts, an IQ3_S anchor and chained widths are tested at counts 1, 2, 4, 17,
and 128. There are 55,488 bitwise output comparisons over 61 successful
interleaved runs, 20 cancelled runs followed by fresh recovery, and five
invalid unchained-width refusals. Existing independent operator and weighted
mixture fixtures pass without tolerance changes. All 254 original fixtures,
169 embedded shader variants and the protected CPU kernel are unchanged.
Real generation retains 23,040 packing reuses per pass; the benchmark does
not expose the new barrier counter.

This is not a fresh full-model independent conformance suite or a full release
validation. No CPU, 16K/32K or autonomous coding benchmark was rerun.
See [evidence](inkling2-vulkan-fences-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-fences/).
'''
(r/'docs/inkling2-vulkan-fences.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the shared-input comparison](inkling2-vulkan-packing.md).';assert key in s;s=s.replace(key,key+'\nReference packing also avoids redundant pre-pack barriers when an existing\ncompute dependency completes the shared descriptor\'s readers; required barriers remain.\nSee [the synchronization comparison](inkling2-vulkan-fences.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v31';v['status']='Native IQ3_S/Q4T release avoids redundant pre-pack synchronization with shared-descriptor reader tracking. Shared caller-input packing and all previous shader, quantization, attention, projection and residency improvements retained. CPU recommendation unchanged; PGO off.';v['vulkan_fences_evaluation']='docs/inkling2-vulkan-fences-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':82,'reference_packing_reader_dependencies':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; synchronization selected' if selected else 'complete; experiment saved, qualified shared-input baseline retained','evidence':'docs/inkling2-vulkan-fences-evidence.json','qualified_candidate_cases':82,'output_digest_matches':True,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':e['status'],'candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'portable_artifact_files':len(manifest)}))
