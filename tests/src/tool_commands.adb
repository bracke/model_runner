with Ada.Strings.Unbounded;

package body Tool_Commands is

   Name_Test           : aliased constant String := "test";
   Name_Check          : aliased constant String := "check";
   Name_Inventory      : aliased constant String := "conformance-inventory";
   Name_Case           : aliased constant String := "conformance-case";
   Takes_Case          : aliased constant String := "ARCHITECTURE/FORMAT [--arith int8]";
   Opts_Case           : aliased constant String := " --arith ";
   Says_Inventory      : aliased constant String := "list the host conformance groups";
   Says_Case           : aliased constant String := "check one host group for repair feedback";
   Name_Conformance    : aliased constant String := "conformance";
   Name_Fixture_Check  : aliased constant String := "fixture-check";
   Name_Fuzz           : aliased constant String := "fuzz";
   Name_Speed          : aliased constant String := "speed";
   Name_Speed_Guard    : aliased constant String := "speed-guard";
   Name_Benchmark      : aliased constant String := "benchmark";
   Name_External       : aliased constant String := "external-model";
   Name_Outside        : aliased constant String := "outside";
   Name_Tokenize       : aliased constant String := "tokenize";
   Name_Render         : aliased constant String := "render";
   Name_Cross          : aliased constant String := "cross";
   Name_See            : aliased constant String := "see";
   Name_Image          : aliased constant String := "image";
   Name_Whisper_Convert : aliased constant String := "whisper-convert";
   Name_Hear           : aliased constant String := "hear";
   Name_Speech_Corpus  : aliased constant String := "speech-corpus";
   Name_Records        : aliased constant String := "records";
   Name_Cut            : aliased constant String := "cut";
   Name_Docs           : aliased constant String := "docs";
   Name_Shader         : aliased constant String := "shader";
   Name_Restamp        : aliased constant String := "restamp";
   Name_Fixtures       : aliased constant String := "fixtures";
   Name_Adapter_Fixture : aliased constant String := "adapter-fixture";
   Takes_Adapter_Fixture : aliased constant String :=
     "--model PATH --out PATH [--tensor NAME] [--rank N] [--all-targets]";
   Says_Adapter_Fixture : aliased constant String := "write a synthetic adapter for execution checks, not training";
   Opts_Adapter_Fixture : aliased constant String := " --model --out --tensor --rank --all-targets ";
   Name_Adapter_Bench : aliased constant String := "adapter-bench";
   Takes_Adapter_Bench : aliased constant String :=
     "--model PATH --adapter PATH --prompt-file PATH --out PATH [--repeats N] [--max-tokens N]"
     & " [--threads N] [--batch-size N] [--context-size N] [--include-merge]";
   Says_Adapter_Bench : aliased constant String := "paired CPU base, zero-scale, runtime and optional F32 merge timing";
   Opts_Adapter_Bench : aliased constant String :=
     " --model --adapter --prompt-file --out --repeats --max-tokens --threads --batch-size --context-size"
     & " --include-merge ";
   Name_Package        : aliased constant String := "package";
   Name_Pristine       : aliased constant String := "pristine";
   Name_Schema         : aliased constant String := "schema";
   Name_Session        : aliased constant String := "session-command";
   Name_Likeness       : aliased constant String := "fixture-likeness";
   Name_Slow           : aliased constant String := "slow";
   Name_Device_Bench   : aliased constant String := "device-bench";
   Name_Device_Tune    : aliased constant String := "device-tune";
   Name_Perplexity     : aliased constant String := "perplexity";
   Name_Dump_States    : aliased constant String := "dump-states";
   Name_Token_Cross    : aliased constant String := "tokenizer-cross";
   Name_Agent_Eval     : aliased constant String := "agent-eval";
   Name_Agent_Trial    : aliased constant String := "agent-trial";
   Name_Agent_Campaign : aliased constant String := "agent-campaign";
   Name_Trajectories : aliased constant String := "trajectories";
   Takes_Trajectories : aliased constant String :=
     "--episode PATH [--mode validate|validate-export|export --out PATH --verification PATH --include-content]";
   Says_Trajectories : aliased constant String := "validate exact local trajectory evidence or explicitly export it";
   Opts_Trajectories : aliased constant String := " --episode --mode --out --verification --include-content ";
   Name_Quantize       : aliased constant String := "quantize";
   Name_Imatrix        : aliased constant String := "imatrix";
   Name_Probe          : aliased constant String := "probe";
   Name_Approve_Probe  : aliased constant String := "approve-probe";
   Name_Fake_MCP       : aliased constant String := "fake-mcp";
   Name_Fake_LSP       : aliased constant String := "fake-lsp";
   Name_Knowledge      : aliased constant String := "knowledge-bench";
   Name_Retrieval      : aliased constant String := "retrieval-bench";
   Name_Run_Stand_In   : aliased constant String := "run";
   Name_Editor_Probe   : aliased constant String := "editor-probe";

   Nothing : aliased constant String := "";

   Opts_None      : aliased constant String := " ";
   Opts_Knowledge : aliased constant String := " --tasks --files --observations ";
   Opts_Restamp   : aliased constant String := " --all --root ";
   Opts_Bench     : aliased constant String := " --formats --rounds --tiles --vectors ";
   Opts_Device_Tune : aliased constant String :=
     " --rounds --write --check --anyway ";
   Opts_Check     : aliased constant String :=
     " --repository --record-warnings --short --require-device --after-aunit ";
   Opts_Fuzz      : aliased constant String :=
     " --seed --cases --require-device --text-only --container-only ";
   Opts_Conform   : aliased constant String := " --arith --part --short --require-device ";
   Opts_Trial     : aliased constant String :=
     " --model --program --task --options --repeats --isolation --knowledge --carry --max-seconds --accept"
     & " --context-size --retrieval --inference --out --resume-work ";
   Opts_Speed     : aliased constant String :=
     " --model --prompt-file --prompt-set --max-tokens --threads --batch-size --repack"
     & " --backend --arith --repeat-penalty --draft-model --draft-tokens"
     & " --draft-lookup --draft-ngram --compare-drafts --full-turns --repeat-draft-mode --no-bos --draft-next"
     & " --draft-floor --draft-adapts"
     & " --kv-cache --repeats --turns --host-depth"
     & " --paged --no-paged --memory-limit --no-cache"
     & " --cache-hit-min --evaluated-max --prompt-seconds-max --expect-digest"
     & " --warmup"
     & " --anyway --wait"
     & " --budget --device-timeline --context-size --device-memory"
     & " --expert-cache --ignore-eos ";
   Opts_Benchmark : aliased constant String := " --seconds --rounds --anyway --wait ";
   --  The bare "--" is in this list because the command really does
   --  accept it -- it is what separates this tool's options from the
   --  ones it hands on -- and the check that reads a usage line against
   --  its options is right to ask.
   Opts_Outside   : aliased constant String := " --anyway --wait -- ";
   Opts_Speed_Guard : aliased constant String := " --only --ledger --record --anyway ";
   Opts_External  : aliased constant String :=
     " --model --prompt --max-tokens --threads --expect --repack --backend"
     & " --draft-model --draft-tokens --shard --ple --kv-cache"
     & " --expert-cache --panel-cache ";
   Opts_Tokenize  : aliased constant String := " --model --prompt --prompt-file --special ";
   Opts_Cut       : aliased constant String := " --pre --texts ";
   Opts_Render    : aliased constant String :=
     " --model --system --developer --prompt --prompt-file --tool-file --prompt-parts"
     & " --assistant-parts --tool-parts --assistant"
     & " --calls --tool --tools --template --format --generation-prompt"
     & " --think --no-think --show-template --show-tokens ";
   Opts_Likeness  : aliased constant String := " --model --names ";
   Opts_Imatrix   : aliased constant String :=
     " --model --text --chunk --chunks --threads --out --backend"
     & " --process-output ";
   Opts_Quantize  : aliased constant String :=
     " --model --format --out --against --imatrix ";
   Opts_Perplex   : aliased constant String :=
     " --model --against --text --chunk --chunks --threads --backend"
     & " --anyway --wait --rope-scaling --rope-scale --arith"
     & " --kv-cache --kv-values --against-kv-cache"
     & " --against-kv-values ";

   Takes_Check     : aliased constant String :=
     "[ROOT] [--repository] [--record-warnings] [--short] [--require-device] [--after-aunit]";
   Takes_Fuzz      : aliased constant String :=
     "[--seed N] [--cases N] [--require-device | --text-only | --container-only]";
   Takes_Conform   : aliased constant String := "[--arith MODE] [--short] [--part K/N | --require-device]";
   Takes_Trial     : aliased constant String :=
     "--model PATH [--program PATH] [--task edit|find|delegate|styled|convention|large[,...]]"
     & " [--options ""OPTIONS""] [--repeats N]"
     & " [--isolation workspace] [--knowledge off] [--carry on] [--accept on] [--max-seconds N]"
     & " [--context-size N] [--retrieval whole]"
     & " [--out DIR] [--resume-work on]"
     & " [--inference fixed|adaptive|reasoning|temperature|thinking-off|helpers-off|PROFILE]";
   Takes_Speed     : aliased constant String :=
     "--model PATH [--prompt-file PATH] [--prompt-set DIR] [--max-tokens N]"
     & " [--threads N] [--batch-size N] [--repack MODE] [--backend NAME] [--arith MODE]"
     & " [--repeat-penalty X] [--draft-model PATH] [--draft-tokens N]"
     & " [--draft-lookup] [--draft-ngram] [--compare-drafts] [--full-turns] [--repeat-draft-mode] [--no-bos]"
     & " [--draft-next] [--draft-floor P] [--draft-adapts]"
     & " [--kv-cache MODE] [--repeats N] [--turns DIR] [--host-depth N] [--paged] [--no-paged]"
     & " [--anyway] [--wait MINUTES]"
     & " [--budget] [--device-timeline] [--context-size N] [--ignore-eos]"
     & " [--device-memory BYTES] [--expert-cache BYTES]"
     & " [--memory-limit BYTES] [--no-cache]"
     & " [--cache-hit-min PERCENT] [--evaluated-max N]"
     & " [--prompt-seconds-max SECONDS] [--expect-digest HEX] [--warmup]";
   Takes_Benchmark : aliased constant String := "[--seconds N] [--rounds N] [--anyway] [--wait MINUTES]";
   Takes_Speed_Guard : aliased constant String := "[--only NAME] [--ledger PATH] [--record] [--anyway]";
   Takes_Outside   : aliased constant String :=
     "[--anyway] [--wait MINUTES] -- COMMAND [ARGUMENT ...]";
   Takes_External  : aliased constant String :=
     "--model PATH [--prompt TEXT] [--max-tokens N] [--threads N]"
     & " [--expect TEXT] [--repack MODE] [--backend NAME]"
     & " [--draft-model PATH] [--draft-tokens N]"
     & " [--shard PATH] [--ple PATH] [--kv-cache MODE]"
     & " [--expert-cache BYTES] [--panel-cache PATH]";
   Takes_Tokenize  : aliased constant String :=
     "--model PATH [--prompt TEXT | --prompt-file PATH] [--special]";
   Takes_Cut       : aliased constant String := "--pre NAME --texts PATH";
   Takes_Render    : aliased constant String :=
     "--model PATH [--system TEXT] [--developer TEXT] [--prompt TEXT | --prompt-file PATH]"
     & " [--prompt-parts JSON] [--assistant TEXT] [--assistant-parts JSON]"
     & " [--calls JSON] [--tool TEXT | --tool-file PATH] [--tool-parts JSON] [--tools JSON]"
     & " [--template PATH]"
     & " [--format NAME] [--generation-prompt] [--think | --no-think]"
     & " [--show-template | --show-tokens]";
   Takes_Docs      : aliased constant String := "[ROOT]";
   Takes_Shader    : aliased constant String :=
     "SOURCE.comp COMPILED.spv [ROOT]";
   Takes_Fixtures  : aliased constant String := "[DIR]";
   Takes_Restamp   : aliased constant String :=
     "WHY (GROUP ... | --all) [--root ROOT]";
   Takes_Package   : aliased constant String := "[ROOT] [INTO]";
   Takes_Pristine  : aliased constant String := "[ROOT]";
   Takes_Schema    : aliased constant String := "SCHEMA";
   Takes_Session   : aliased constant String := "/COMMAND [WORDS]";
   Takes_Likeness  : aliased constant String := "--model PATH [--names]";
   Takes_Slow      : aliased constant String := "[NAME]";
   Takes_Bench     : aliased constant String := "[--formats] [--rounds N] [--tiles] [--vectors N]";
   Takes_Device_Tune : aliased constant String :=
     "[--rounds N] [--write | --check PROFILE [--anyway] | --anyway]";
   Takes_Probe     : aliased constant String := "leave-signals | processors | hold-screen";
   Takes_Approve   : aliased constant String := "NAME ARGUMENTS [NAME ARGUMENTS ...]";
   Takes_Fake      : aliased constant String := "[MODE]";
   Takes_Knowledge : aliased constant String := "[--tasks N] [--files N] [--observations N]";
   Takes_Run_Stand_In : aliased constant String :=
     "simulated-work-model.gguf --trace-file PATH [RUN OPTIONS]";
   Opts_Run_Stand_In  : aliased constant String := " --trace-file ";

   Says_Retrieval : aliased constant String :=
     "what a task's context holds of the code it is about, case by case and room by room";
   Says_Knowledge : aliased constant String :=
     "time what the knowledge layer costs on a project of many tasks, files and observations";
   Says_Probe : aliased constant String :=
     "a process for the suite to watch from outside: one that ends with its"
     & " interrupt handling still installed, or one that says how many"
     & " processors and cores it would take";
   Says_Approve : aliased constant String :=
     "drive the interactive tool approver through a pseudo-terminal";
   Says_Fake_MCP : aliased constant String :=
     "serve deterministic Model Context Protocol replies for integration tests";
   Says_Fake_LSP : aliased constant String :=
     "serve deterministic language-server diagnostics for integration tests";
   Says_Run_Stand_In : aliased constant String :=
     "stand in for model_runner's run when a test asks /work to start the program again";
   Says_Editor_Probe : aliased constant String :=
     "run the line editor at this process's terminal, for pseudo-terminal tests";

   Says_Speed_Guard : aliased constant String :=
     "run the main models' speed against the rates docs/speed-guard.txt records, a process each, and fail one"
     & " more than 7% below its rate; --record writes the measured rates";
   Says_Outside : aliased constant String :=
     "run somebody else's measuring tool through this repository's load"
     & " gate, so both sides of a published comparison pass the same"
     & " bound";

   Says_Bench : aliased constant String :=
     "what one attention call costs on a device, at several shapes, with the"
     & " arithmetic done beside the seconds taken, and every format's"
     & " product at one, four and eight vectors, each the median of its"
     & " rounds; with --tiles, every format's prompt tile at --vectors"
     & " vectors (128)";
   Says_Device_Tune : aliased constant String :=
     "correctness-gate and compare device launch choices over representative products";
   Says_Slow : aliased constant String :=
     "where the suite's time goes: each case on its own, or one test named"
     & " by the prefix AUnit's filter understands";
   Says_Likeness : aliased constant String :=
     "compare a published model's tensor list against the fixture this"
     & " repository builds for its architecture";
   Says_Test : aliased constant String :=
     "run the mandatory suite";
   Says_Check : aliased constant String :=
     "the gate: suite, repository checks, conformance and a short fuzzing"
     & " campaign";
   Says_Conformance : aliased constant String :=
     "compare the engine against the independent reference transformer";
   Says_Fixture_Check : aliased constant String :=
     "move every tensor of every fixture and report the ones nothing reads";
   Says_Fuzz : aliased constant String :=
     "throw malformed containers at the reader";
   Says_Speed : aliased constant String :=
     "take the published speed figures again, on a model you have";
   Says_Benchmark : aliased constant String :=
     "measure the kernels; medians of three rounds, best of three "
     & "for device ratios";
   Says_External : aliased constant String :=
     "validate a model you already have, and say what it produced";
   Says_Tokenize : aliased constant String :=
     "tokenize text with a model's own vocabulary";
   Says_Cut : aliased constant String :=
     "cut hex-encoded lines by a named pre-tokenizer rule, a piece length "
     & "each";
   Says_Render : aliased constant String :=
     "render a conversation through a model's own chat template";
   Says_Docs : aliased constant String :=
     "regenerate the documentation derived from the Ada registries";
   Says_Shader : aliased constant String :=
     "turn a compiled shader into the Ada constant the engine hands a device";
   Says_Restamp : aliased constant String :=
     "record the measured figures' moved fingerprints, saying why they stand";
   Says_Trial : aliased constant String :=
     "run a real model on /work tasks in fresh projects and say how each went";
   Says_Campaign : aliased constant String :=
     "compare original and adapted models in four paired /work arms, with resumable JSON results";
   Takes_Campaign : aliased constant String :=
     "--base PATH --adapted PATH --out DIR [--program PATH] [--task NAMES]"
     & " [--options OPTIONS] [--repeats N] [--max-seconds N] [--context-size N] [--seed N] [--mode run|check|inspect]"
     & " [--adapter PATH] [--base-bytes N] [--adapted-bytes N] [--adapter-bytes N]"
     & " [--base-adapter PATH] [--adapted-adapter PATH] [--base-scale N] [--adapted-scale N]"
     & " [--thinking both|off]";
   Opts_Campaign : aliased constant String :=
     " --base --adapted --out --program --task --options --repeats --max-seconds --context-size --seed --mode"
     & " --adapter --base-bytes --adapted-bytes --adapter-bytes"
     & " --base-adapter --adapted-adapter --base-scale --adapted-scale --thinking ";
   Says_Fixtures : aliased constant String :=
     "write the committed test fixtures";
   Says_Package : aliased constant String :=
     "assemble the distributable archive from what is already built";
   Says_Schema : aliased constant String :=
     "write the grammar a JSON schema becomes";
   Says_Session : aliased constant String :=
     "run one of a session's project commands, no model loaded, at this terminal";
   Says_Pristine : aliased constant String :=
     "clone what git carries, build it, and run the suite and checks there";
   Says_Perplexity : aliased constant String :=
     "what a quantization costs the model's predictions";

   Says_Dump_States : aliased constant String :=
     "write a model's final states and likeliest next tokens over texts";

   Takes_Dump_States : aliased constant String :=
     "--model PATH --texts LIST --out PATH [--backend NAME] [--top N]"
     & " [--most N] [--arith int8|f32] [--check-block]"
     & "  (int8, run's default, unless f32)";

   Opts_Dump_States : aliased constant String :=
     " --model --texts --out --backend --top --most --arith --check-block ";

   Says_Token_Cross : aliased constant String :=
     "tokenize a corpus with each model, here and with llama-tokenize";

   Takes_Token_Cross : aliased constant String :=
     "--models LIST [--llama PATH] [--corpus PATH]  (PATH defaults to llama-tokenize on the PATH)";

   Opts_Token_Cross : aliased constant String :=
     " --models --llama --corpus ";

   Says_Imatrix : aliased constant String :=
     "collect an importance matrix by running a corpus";

   Takes_Imatrix : aliased constant String :=
     "--model PATH --out PATH [--text PATH] [--chunk N] [--chunks N]"
     & " [--threads N] [--backend cpu|device] [--process-output]";

   Says_Quantize : aliased constant String :=
     "write a model out again in another format";

   Takes_Quantize : aliased constant String :=
     "--model PATH --format NAME [--out PATH] [--against PATH]"
     & " [--imatrix PATH]  (NAME is a format or a k-quant mixture)";

   Takes_Perplexity : aliased constant String :=
     "--model PATH [--against PATH] [--text PATH] [--chunk N] [--chunks N]"
     & " [--threads N] [--backend NAME] [--anyway] [--wait MINUTES]"
     & " [--rope-scaling NAME] [--rope-scale N] [--arith MODE]"
     & " [--kv-cache MODE] [--kv-values q8|q4]"
     & " [--against-kv-cache MODE] [--against-kv-values q8|q4]";

   Says_Agent_Eval : aliased constant String :=
     "score the agent loop on tool-use tasks against a real model";

   Takes_Agent_Eval : aliased constant String :=
     "--model PATH [--threads N] [--backend NAME] [--anyway] [--wait MINUTES]"
     & " [--trace] [--report PATH] [--chat-template NAME] [--context-size N]"
     & " [--arith MODE]";

   Opts_Agent_Eval : aliased constant String :=
     " --model --threads --backend --anyway --wait --trace --report "
     & "--chat-template --context-size --arith ";

   Takes_Test : aliased constant String := "[--only PREFIX | --sandbox-coverage] [--times N] [--timed]";
   Opts_Test  : aliased constant String := " --only --sandbox-coverage --times --timed ";

   Says_Cross  : aliased constant String :=
     "set a chat template beside Python's jinja2, conversation for "
     & "conversation";
   Takes_Cross : aliased constant String :=
     "--model PATH [--template FILE | --format NAME | --expressions]"
     & " [--think | --no-think] [--without-tools] [--without-reasoning]"
     & " [--record FILE] [--bos TEXT] [--eos TEXT]";
   Opts_Cross  : aliased constant String :=
     " --model --template --format --expressions --think --no-think"
     & " --without-tools --without-reasoning --record --bos --eos ";

   Says_Records : aliased constant String :=
     "write every fixture's jinja2 record afresh, the nine crossings "
     & "the suite compares against";
   Takes_Records : aliased constant String := "--model PATH";
   Opts_Records  : aliased constant String := " --model ";

   Says_See  : aliased constant String :=
     "run a picture, or a video's frames, through a vision projector and "
     & "report its rows";
   Takes_See : aliased constant String :=
     "--mmproj PATH (--image FILE | --frames DIR-OR-FILE [--fps X]) "
     & "[--threads N] [--device] [--dump FILE] [--expect FILE] [--repeats N]";
   Opts_See  : aliased constant String :=
     " --mmproj --image --frames --fps --threads --device --dump --expect"
     & " --repeats ";

   Says_Image  : aliased constant String :=
     "draw a picture's first two steps with Qwen-Image 2.1 and hold its "
     & "rows and velocities to the reference's";
   Takes_Image : aliased constant String :=
     "--expect FILE [--device] [--model PATH] [--text-encoder PATH] "
     & "[--vae PATH] [--mmproj PATH] [--reference DIR] [--stripe-bytes N] [--device-timeline]";
   Opts_Image  : aliased constant String :=
     " --expect --device --model --text-encoder --vae --mmproj --reference --stripe-bytes --device-timeline ";

   Says_Whisper_Convert  : aliased constant String :=
     "write OpenAI's Whisper checkpoint, as Hugging Face publishes it, as the GGUF file the "
     & "speech model reads";
   Takes_Whisper_Convert : aliased constant String := "--from DIR --out FILE [--type f32|f16|q8_0]";
   Opts_Whisper_Convert  : aliased constant String := " --from --out --type ";

   Says_Hear  : aliased constant String :=
     "transcribe a recording with a Whisper model, and hold its encoder and first logits to the reference's";
   Takes_Hear : aliased constant String :=
     "--model PATH --audio FILE [--language CODE] [--detect-from-window] [--word-timestamps] [--device]"
     & " [--reference DIR]"
     & " [--threads N] [--repeats N]";
   Opts_Hear  : aliased constant String :=
     " --model --audio --language --detect-from-window --word-timestamps --device --reference --threads --repeats ";

   Says_Speech_Corpus  : aliased constant String :=
     "hear the speech corpus with a Whisper model and score it: word and character error rates by language";
   Takes_Speech_Corpus : aliased constant String := "--model PATH [--corpus FILE] [--threads N] [--device]";
   Opts_Speech_Corpus  : aliased constant String := " --model --corpus --threads --device ";

   type Command_List is array (Positive range <>) of Command;
   Held : constant Command_List :=
     [(Name_Test'Access, Takes_Test'Access, Says_Test'Access,
       Opts_Test'Access),
      (Name_Check'Access, Takes_Check'Access, Says_Check'Access,
       Opts_Check'Access),
      (Name_Inventory'Access, Nothing'Access, Says_Inventory'Access, Opts_None'Access),
      (Name_Case'Access, Takes_Case'Access, Says_Case'Access, Opts_Case'Access),
      (Name_Conformance'Access, Takes_Conform'Access,
       Says_Conformance'Access, Opts_Conform'Access),
      (Name_Fixture_Check'Access, Nothing'Access, Says_Fixture_Check'Access,
       Opts_None'Access),
      (Name_Fuzz'Access, Takes_Fuzz'Access, Says_Fuzz'Access,
       Opts_Fuzz'Access),
      (Name_Speed'Access, Takes_Speed'Access, Says_Speed'Access,
       Opts_Speed'Access),
      (Name_Perplexity'Access, Takes_Perplexity'Access,
       Says_Perplexity'Access, Opts_Perplex'Access),
      (Name_Dump_States'Access, Takes_Dump_States'Access,
       Says_Dump_States'Access, Opts_Dump_States'Access),
      (Name_Token_Cross'Access, Takes_Token_Cross'Access,
       Says_Token_Cross'Access, Opts_Token_Cross'Access),
      (Name_Quantize'Access, Takes_Quantize'Access,
       Says_Quantize'Access, Opts_Quantize'Access),
      (Name_Imatrix'Access, Takes_Imatrix'Access,
       Says_Imatrix'Access, Opts_Imatrix'Access),
      (Name_Benchmark'Access, Takes_Benchmark'Access, Says_Benchmark'Access,
       Opts_Benchmark'Access),
      (Name_External'Access, Takes_External'Access, Says_External'Access,
       Opts_External'Access),
      (Name_Outside'Access, Takes_Outside'Access, Says_Outside'Access,
       Opts_Outside'Access),
      (Name_Speed_Guard'Access, Takes_Speed_Guard'Access, Says_Speed_Guard'Access,
       Opts_Speed_Guard'Access),
      (Name_Tokenize'Access, Takes_Tokenize'Access, Says_Tokenize'Access,
       Opts_Tokenize'Access),
      (Name_Cut'Access, Takes_Cut'Access, Says_Cut'Access, Opts_Cut'Access),
      (Name_Cross'Access, Takes_Cross'Access, Says_Cross'Access,
       Opts_Cross'Access),
      (Name_See'Access, Takes_See'Access, Says_See'Access,
       Opts_See'Access),
      (Name_Image'Access, Takes_Image'Access, Says_Image'Access,
       Opts_Image'Access),
      (Name_Whisper_Convert'Access, Takes_Whisper_Convert'Access, Says_Whisper_Convert'Access,
       Opts_Whisper_Convert'Access),
      (Name_Hear'Access, Takes_Hear'Access, Says_Hear'Access, Opts_Hear'Access),
      (Name_Speech_Corpus'Access, Takes_Speech_Corpus'Access, Says_Speech_Corpus'Access, Opts_Speech_Corpus'Access),
      (Name_Records'Access, Takes_Records'Access, Says_Records'Access,
       Opts_Records'Access),
      (Name_Render'Access, Takes_Render'Access, Says_Render'Access,
       Opts_Render'Access),
      (Name_Docs'Access, Takes_Docs'Access, Says_Docs'Access,
       Opts_None'Access),
      (Name_Shader'Access, Takes_Shader'Access, Says_Shader'Access,
       Opts_None'Access),
      (Name_Restamp'Access, Takes_Restamp'Access, Says_Restamp'Access,
       Opts_Restamp'Access),
      (Name_Fixtures'Access, Takes_Fixtures'Access, Says_Fixtures'Access,
       Opts_None'Access),
      (Name_Adapter_Fixture'Access, Takes_Adapter_Fixture'Access, Says_Adapter_Fixture'Access,
       Opts_Adapter_Fixture'Access),
      (Name_Adapter_Bench'Access, Takes_Adapter_Bench'Access, Says_Adapter_Bench'Access, Opts_Adapter_Bench'Access),
      (Name_Package'Access, Takes_Package'Access, Says_Package'Access,
       Opts_None'Access),
      (Name_Pristine'Access, Takes_Pristine'Access, Says_Pristine'Access,
       Opts_None'Access),
      (Name_Schema'Access, Takes_Schema'Access, Says_Schema'Access,
       Opts_None'Access),
      (Name_Session'Access, Takes_Session'Access, Says_Session'Access,
       Opts_None'Access),
      (Name_Likeness'Access, Takes_Likeness'Access, Says_Likeness'Access,
       Opts_Likeness'Access),
      (Name_Slow'Access, Takes_Slow'Access, Says_Slow'Access,
       Opts_None'Access),
      (Name_Device_Bench'Access, Takes_Bench'Access, Says_Bench'Access,
       Opts_Bench'Access),
      (Name_Device_Tune'Access, Takes_Device_Tune'Access,
       Says_Device_Tune'Access, Opts_Device_Tune'Access),
      (Name_Agent_Eval'Access, Takes_Agent_Eval'Access,
       Says_Agent_Eval'Access, Opts_Agent_Eval'Access),
      (Name_Agent_Trial'Access, Takes_Trial'Access,
       Says_Trial'Access, Opts_Trial'Access),
      (Name_Agent_Campaign'Access, Takes_Campaign'Access,
       Says_Campaign'Access, Opts_Campaign'Access),
      (Name_Trajectories'Access, Takes_Trajectories'Access, Says_Trajectories'Access, Opts_Trajectories'Access),
      (Name_Probe'Access, Takes_Probe'Access, Says_Probe'Access,
       Opts_None'Access),
      (Name_Approve_Probe'Access, Takes_Approve'Access, Says_Approve'Access,
       Opts_None'Access),
      (Name_Fake_MCP'Access, Takes_Fake'Access, Says_Fake_MCP'Access,
       Opts_None'Access),
      (Name_Fake_LSP'Access, Takes_Fake'Access, Says_Fake_LSP'Access,
       Opts_None'Access),
      (Name_Knowledge'Access, Takes_Knowledge'Access, Says_Knowledge'Access,
       Opts_Knowledge'Access),
      (Name_Retrieval'Access, Nothing'Access, Says_Retrieval'Access,
       Opts_None'Access),
      (Name_Run_Stand_In'Access, Takes_Run_Stand_In'Access,
       Says_Run_Stand_In'Access, Opts_Run_Stand_In'Access),
      (Name_Editor_Probe'Access, Nothing'Access, Says_Editor_Probe'Access,
       Opts_None'Access)];

   -----------
   -- Count --
   -----------

   function Count return Natural is (Held'Length);

   ----------
   -- Item --
   ----------

   function Item (Index : Positive) return Command is (Held (Index));

   ----------------
   -- Options_Of --
   ----------------

   function Options_Of (Name : String) return String is
   begin
      for Index in Held'Range loop
         if Held (Index).Name.all = Name then
            return Held (Index).Options.all;
         end if;
      end loop;
      return " ";
   end Options_Of;

   ----------------
   -- Usage_Line --
   ----------------

   --  Grown rather than fixed, because a fixed one was silently short.
   --  The buffer here was a thousand and twenty-four characters and Add
   --  dropped whatever did not fit, so the listing stopped after
   --  `external-model` and had done for as long as `speed` carried its
   --  eighteen options -- the line for that one command is a third of the
   --  room. Nobody noticed because the thing that goes missing is the end
   --  of a list, which looks like the end of a list.
   function Usage_Line return String is
      Room : Ada.Strings.Unbounded.Unbounded_String;

      procedure Add (Value : String) is
      begin
         Ada.Strings.Unbounded.Append (Room, Value);
      end Add;
   begin
      Add ("usage: tests <command>");
      for Index in Held'Range loop
         Add (Character'Val (10) & "  " & Held (Index).Name.all);

         --  The name is padded to a column so the summaries line up, which
         --  is what makes a list of eleven readable rather than a wall.
         for Filler in Held (Index).Name.all'Length .. 14 loop
            Add (" ");
         end loop;

         Add (Held (Index).Summary.all);

         if Held (Index).Takes.all /= "" then
            Add (Character'Val (10) & "                 "
                 & Held (Index).Takes.all);
         end if;
      end loop;
      return Ada.Strings.Unbounded.To_String (Room);
   end Usage_Line;

end Tool_Commands;
