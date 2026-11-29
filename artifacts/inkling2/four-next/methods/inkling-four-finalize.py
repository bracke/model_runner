from pathlib import Path
import json,hashlib,re,shutil
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next';d=r/'artifacts/inkling2/four-next';load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');e=load(r/'docs/inkling2-four-next-evidence.json')
flags={}
for n in ['llama','backend-cpu']:
 p=r/('obj/release/model_runner-'+n+'.ali');flags[n]=[s[2:]for s in p.read_text().splitlines()if s.startswith('A ')]
save(d/'compiled-switches.json',flags)
s=r/'docs/inkling2-gsq-selected-evidence.json';old=load(s);save(d/'previous-selected-evidence.json',old)
q=load(d/'qualification.json');by_filter={x['filter']:x for x in q['cases']}
old['schema']='model_runner.inkling2_gsq_selected.v16';old['status']='Current native IQ3_S/Q4T build retains prefix fallback, timed draft memo and coding profiles; eight-query attention selected. Legacy measurement fields preserve the previous committed benchmark; use current_measurement for this source.'
old['previous_committed_pgo']=old['pgo']
old['pgo']={'selected':True,'environment':load(d/'build-environment.json'),'profiled_units':['llama','backend-cpu'],'profile_manifest':str((d/'profile-sha256.json').relative_to(r)),'profile_archive':str((d/'profiles.tar').relative_to(r)),'archive_sha256':hashlib.sha256((d/'profiles.tar').read_bytes()).hexdigest(),'compiled_flags':str((d/'compiled-switches.json').relative_to(r)),'production_has_gcov_instrumentation':False,'scope':'Fresh decoder and CPU profiles; 2K/4K Ada edits plus912-token tool input and80 focused cases. Source and profile effects are coupled; no isolated profile speedup claimed.','matched_training':load(o/'training-command.json')}
old['pgo']['matched_training']['status']='completed';old['pgo']['matched_training']['actual_tool_prompt']=load(o/'corpus/tool-training-manifest.json')
old['historical_measurements_note']='measurement and latest_baseline_confirmation identify the preceding compiled source by their saved hashes; they are not measurements of this source.'
old['current_measurement']=e['measurements']['candidate-nested'];old['four_next_evaluation']='docs/inkling2-four-next-evidence.json';old['current_native_build']={'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'full_qualification':str((d/'qualification.json').relative_to(r)),'qualified_cases':80,'selected_query_tile':8}
# Keep the original core filter set for existing qualification callers; their
# seven generation/CLI checks remain separate in the full80-case report.
old['validation']['binary_sha256']=q['binary_sha256'];old['validation']['cases']=[by_filter[x['filter']]for x in old['validation']['cases']]
save(s,old)
report=r/'docs/inkling2-four-next.md';text=report.read_text().replace('The regression renders a 193-token','The regression encodes a 193-token').replace('The production build will undergo\nthe same qualification.','The production build also passed the same 80 focused checks and contains no\nprofile-generation runtime symbols.')
text+='''
## Results and selection

The source and new compiler profiles are measured together. The protected
quantization kernel and all254original Inkling fixture files are unchanged.
Both complete native sequences produced the same output digests and generated
counts, under the same IQ3_S/Q4T, int8, no-repack settings. Peak resident memory
across the full-checkpoint measurements was11.568GiB within the20GiB scope.

The nested sequence took313.980s for the frozen preceding build and248.606s
for this build:20.8% less elapsed time. The4K priming turn's first emitted text
arrived after166.706s versus98.159s, a41.1% reduction. The new diagnostic counted
exactly50target tokens reconstructed before that turn's new-token prefill.
These are measurements of2K/4K prompts; the earlier32K trial was not repeated,
and its previously observed755seconds must not be claimed as a newly measured
saving.

| Decode setting | Previous2K, tok/s | Current2K, tok/s | Previous4K, tok/s | Current4K, tok/s |
| --- | ---: | ---: | ---: | ---: |
| Plain | 7.175 | 7.104 | 6.781 | 6.915 |
| DSpark | 6.589 | 6.263 | 6.035 | 5.822 |
| Hashed | 5.945 | 6.024 | 5.303 | 5.380 |

The rates are mixed, so no general decode improvement or independent compiler-
profile speedup is claimed. The clear improvement is prefix preparation.

The synthetic D=128 attention test was slower with16queries: attention took
1.972s versus1.925s with8queries, with identical output. Eight-query execution
remains selected. Synthetic prefill was578.07versus569.78tok/s and decode was
237.61versus230.48tok/s; these are tiny Q8_0 fixture rates, not IQ3_S checkpoint
rates. The validated16-query implementation remains an explicit diagnostic
setting and is not enabled by default.

At4K, the repeated-request test demonstrated policy reuse:

| Request | Decode, tok/s | Proposed / accepted | Reused decision |
| --- | ---: | ---: | --- |
| Plain control | 6.853 | 0 / 0 | No |
| First DSpark | 5.903 | 42 / 18 | No |
| Next DSpark | 6.308 | 28 / 13 | Yes |
| First hashed | 5.326 | 64 / 7 | No |
| Next hashed | 6.875 | 0 / 0 | Yes |
| Hashed after pause expiry | 5.269 | 64 / 7 | No |
| Hashed paused again | 6.858 | 0 / 0 | Yes |

All generated64tokens with the same output digest. This shows bounded pause
reuse and re-probing; it does not establish a repeatability estimate or a
universal advantage over explicit plain decoding. Inference defaults retain
compressed weights and Q4T, with the existing target verifier and sampling
contracts. No full release qualification or new independent full-checkpoint
conformance run is claimed.

[Structured evidence](inkling2-four-next-evidence.json) and the
[recovery bundle](../artifacts/inkling2/four-next/README.md) retain exact commands,
source/executable/profile hashes, raw logs, compiler warnings and qualification.
Use this bundle's current profile directory when rebuilding the changed decoder;
the preceding committed profile archive belongs to its recorded source.
'''
for a,b in [('all254original','all 254 original'),('was11.568GiB','was 11.568 GiB'),('the20GiB','the 20 GiB'),('took313.980s','took 313.980 s'),('and248.606s','and 248.606 s'),('build:20.8%','build: 20.8%'),('The4K','The 4K'),('after166.706s versus98.159s, a41.1%','after 166.706 s versus 98.159 s, a 41.1%'),('exactly50target','exactly 50 target'),('of2K/4K','of 2K/4K'),('earlier32K','earlier 32K'),('observed755seconds','observed 755 seconds'),('Previous2K','Previous 2K'),('Current2K','Current 2K'),('Previous4K','Previous 4K'),('Current4K','Current 4K'),('with16queries','with 16 queries'),('1.972s versus1.925s with8queries','1.972 s versus 1.925 s with 8 queries'),('was578.07versus569.78tok/s','was 578.07 versus 569.78 tok/s'),('237.61versus230.48tok/s','237.61 versus 230.48 tok/s'),('validated16-query','validated 16-query'),('At4K','At 4K'),('generated64tokens','generated 64 tokens')]:text=text.replace(a,b)
report.write_text(text)
p=r/'docs/inference-api.md';text=p.read_text();needle='Native CPU integer Inkling generation can project only a narrow grammar\'s';add='''Inkling prefix reuse retains an earlier fallback in a second existing rewind
slot. `Mark_Checkpoint (Fallback => True)` supplies that boundary explicitly;
`Expert_Cache_Stats.Replayed_Tokens` reports actual reconstruction work. Timed
plain/draft decisions can carry across nearby retained prefixes through the
existing session memo; seeded sampled runs ignore those decisions. Generation
reports `Reused_Draft_Policy`. See the [four-candidate report](inkling2-four-next.md)
for measured prefix latency, mixed decode rates and current compiler profiles.

''';assert needle in text;text=text.replace(needle,add+needle,1);p.write_text(text)
print('Updated measured report, canonical current-profile metadata and inference API documentation.')
