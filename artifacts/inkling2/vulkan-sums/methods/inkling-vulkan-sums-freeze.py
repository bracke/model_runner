from pathlib import Path
import hashlib,json,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-sums';c=o/'candidate'
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
base=json.loads((o/'before/source-sha256.json').read_text());cur={n:sha(r/n)for n in base};q=json.loads((o/'qualification/evidence.json').read_text());assert q['status']=='passed'and q['total']==80
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n in bins:
 assert sha(c/n)==bins[n]
 z=subprocess.run(['nm',str(c/n)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in z.stdout.splitlines()if s.split())
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
g=json.loads((o/'shaders/generation.json').read_text());assert len(g)==167 and sum(v['new']for v in g)==3 and all(v['new']or v['before_sha256']==v['sha256']for v in g)
proof=(o/'pipeline-proof.log').read_text();assert 'suite: passed'in proof and 'REFERENCE_SUMS_CALL'in proof
integrity={'focused_cases':80,'unchanged_original_fixtures':254,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'old_spirv_variants_unchanged':164,'new_spirv_variants':3,'compact_sum_bits_exhaustive':'compact-bits.json','minimum_only_basis_values_exact':2448,'scalar_oracle':'Exact bits, five native formats, counts1..17 and tile boundaries to128, rows2/10, tails, mixed GSQ/K packing transitions, extreme scales.'}
for n,v in [('source-sha256.json',cur),('binary-sha256.json',bins),('integrity.json',integrity)]: (c/n).write_text(json.dumps(v,indent=2)+'\n')
print(json.dumps({'frozen':bins,'changed':[n for n in cur if cur[n]!=base[n]],'integrity':integrity},indent=2))
