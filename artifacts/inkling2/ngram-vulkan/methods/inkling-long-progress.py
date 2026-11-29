from pathlib import Path
import re,json,datetime
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-ngram-vulkan';log=(o/'coding-long.stderr').read_text();rows=[]
for g in re.finditer(r'comparison result: mode=\s*(\d+) prefill_tok_s=([0-9.]+) decode_tok_s=([0-9.]+) first_text_ms=([0-9.]+) digest=([0-9a-f]+) proposed=\s*(\d+) accepted=\s*(\d+) cache=([A-Z_]+)',log):
 rows.append({'turn':len(rows)+1,'mode':int(g[1]),'prefill_tok_s':float(g[2]),'decode_tok_s':float(g[3]),'first_text_ms':float(g[4]),'digest':g[5],'proposed':int(g[6]),'accepted':int(g[7]),'cache':g[8]})
stages=list(re.finditer(r'draft comparison turn (\d+): (\w+)',log));stage=stages[-1];progress=list(re.finditer(r'comparison prefill progress:\s*(\d+) of\s*(\d+) tokens',log[stage.end():]));v={'updated_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'completed_rows':rows,'current_turn':int(stage[1]),'current_mode':stage[2],'current_prefill':{'completed':int(progress[-1][1]),'total':int(progress[-1][2])}if progress else None}
(o/'coding-long-progress.json').write_text(json.dumps(v,indent=2)+'\n');print(json.dumps({'completed_rows':len(rows),'current_turn':v['current_turn'],'current_prefill':v['current_prefill']}))
