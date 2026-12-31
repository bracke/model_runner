# Image and vision reference tools

Build from the Model Runner root with
`alr exec -- gprbuild -P tools/reference/reference_tools.gpr`.
The Ada recorder reads little-endian binary32 tensors from a reference
dump. It requires a fresh output path and leaves the original dump intact.

```text
tools/bin/record_image RUN_DIR OUT.expect --file qwen-image-2.1-Q8_0.gguf --prompt "a red apple on a wooden table" --size 512x512 --seed 42 --steps 40
```

The default text width is 4096 with 14 leading rows dropped. Override
these using `--width` and `--dropped`. The output samples the first,
middle and last retained rows and velocities from the first two steps.

- For the saved guided dump add `--cfg 4 --negative "blurry, dark" --away-second`.
  Omit `--away-second` for dumps that store the negative velocity first.
- For image input use `--init apple-512.png --strength 0.6`. For a reference
  edit use `--ref apple-512.png` instead.
- Use `--sigmas` with a comma-separated sequence for explicit noise levels.

To verify a conversion, compare lines 2 onward against the corresponding
file in `tests/fixtures/image-crossing/`. The first line identifies the
recorder that produced the file. Preserve historical fixture provenance.

## MiniCPM-V 2.6

Run `tools/bin/check_minicpmv` from the checkout. It compares the first
and last three columns of the rows printed by llama.cpp for white squares
of 448 and 224 pixels and a 448-pixel rainbow. Each cosine must reach
0.999. Missing inputs or a reference without printed rows produce a skip.

Set `LLAMACPP` to the llama.cpp checkout with a CPU build of
`build/bin/llama-mtmd-debug` (default `~/llama.cpp`). The defaults for
`MMPROJ` and `TEXT` are `~/models/minicpmv-2.6-mmproj-f16.gguf` and
`~/models/minicpmv-2.6-text-Q2_K.gguf`. Set `SEE` to override
`tests/bin/tests` and `THREADS` to override 8.

Run `tools/bin/check_minicpmv --self-test` to check row selection,
agreement, sign reversal, zero norms and PPM size without models.
`tools/bin/check_minicpmv --encoder-only` checks the local encoder's
64 × 3584 values on all three inputs without comparing to llama.cpp.

## Qwen vision fixtures

Build the optional CPU recorder from the repository root on little-endian
Linux with GNAT, GdkPixbuf development files and libopenblas.so.0.

```text
alr exec -- gprbuild -P tools/reference/qwen_reference.gpr
tools/bin/record_qwen_vision VL_DIR NEW_VL.expect qwen3vl
tools/bin/record_qwen_vision Q35_DIR NEW_IMAGE.expect qwen35
tools/bin/record_qwen_vision Q35_DIR NEW_VIDEO.expect frames
```

Use the original BF16 shards from the respective model directories.

- Qwen/Qwen3-VL-8B-Instruct uses `model-00004-of-00004.safetensors`.
- Qwen/Qwen3.5-0.8B uses `model.safetensors-00001-of-00001.safetensors`.

The recorder reads only the vision tensors. It implements the fixed fixture
dimensions and processor settings for these models. Both image modes use
`plaza.png` at 352 × 224. The video mode processes the five plaza frames at
192 × 128 in pairs, repeating the last frame. Qwen3-VL appends the three
deepstack outputs to the main output. Choose a new file for every run.
Keep the original Transformers files as independent references.

Build `reference_tools.gpr` as above and compare the metadata and every
value of the three sampled rows. The relative L2 limit comes from each
original fixture. A mismatch returns a failing exit status.

```text
tools/bin/check_vision_rows tests/fixtures/vision-crossing/qwen3vl-8b.expect NEW_VL.expect
tools/bin/check_vision_rows tests/fixtures/vision-crossing/qwen35-0.8b.expect NEW_IMAGE.expect
tools/bin/check_vision_rows tests/fixtures/vision-crossing/qwen35-0.8b-frames.expect NEW_VIDEO.expect
```

## Qwen3.5 image comparison

Use an unmodified Qwen3.5-0.8B shard in Q35_DIR. Run the following from
the checkout with a picture readable by both Model Runner and GdkPixbuf.

```text
tests/bin/tests see --mmproj MMPROJ --image PICTURE --dump PICTURE.rows
tools/bin/record_qwen_vision Q35_DIR PICTURE.rows --check-image PICTURE
```

The check uses the published Qwen3.5-0.8B token IDs for the fixed image
question, with thinking disabled. It verifies both the template and its
expanded image pads through `tests/bin/tests tokenize` and checks the
flattened grid positions against the reference mesh. Use `SEE` for another
compiled tests binary and `TEXT` for another matching vocabulary. The
default text model is `~/models/qwen3.5-0.8b-q8_0.gguf`.
The comparison reports the minimum cosine across all rows and the largest
distance divided by the median reference norm. These are measurements
without a pass threshold. Invalid dimensions or malformed dumps fail.

## Gemma 3 prompt tokens

Run `tools/bin/check_gemma3 PICTURE [PICTURE ...]` with ImageMagick's
compiled `identify` on PATH. The tool reads the image dimensions and
checks the whole and pan-and-scan versions of the fixed question
“Read every word of text in this picture.” It invokes the compiled
`tests/bin/tests tokenize` with special tokens and the vocabulary in
`~/models/gemma-3-4b-it-Q4_K_M.gguf`. Override those paths with `SEE`
and `TEXT`.

The expected token IDs come from the vocabulary of
`unsloth/gemma-3-4b-it` and the recorded Gemma 3 processor framing.
They are fixed in the checker. Future processor changes require a
separate review. Run `tools/bin/check_gemma3 --self-test` to check the
crop boundaries and the 278, 817, 1078 and 1339 token sequences.

## Qwen3.5 video comparison

Build `qwen_reference.gpr` as shown above. The two video checks run on CPU.
They use the original Qwen/Qwen3.5-0.8B shard and `tokenizer.json` in
Q35_DIR. The quantized projector is used only by the program being tested.
The reference reads the original vision and language weights directly.
Allow several GiB of RAM for the binary32 weights, caches and vocabulary.

Run `tools/bin/test_video_reference` from the repository root for the
weight-free regression test. It checks the five plaza frames, a generated
75-frame clip, odd-frame padding, image dimensions, timestamps, vision
markers and the 121- and 289-token prompts. The file test uses the compiled
`/usr/bin/ffprobe` and `/usr/bin/ffmpeg` executables on Linux.

For an end-to-end comparison, use a fresh dump path for each input.

```text
tests/bin/tests see --mmproj MMPROJ --frames tests/fixtures/vision-crossing/plaza-frames --dump plaza.rows
tools/bin/record_qwen_vision Q35_DIR plaza.rows --check-frames tests/fixtures/vision-crossing/plaza-frames
tests/bin/tests see --mmproj MMPROJ --frames VIDEO --dump clip.rows
tools/bin/record_qwen_vision Q35_DIR clip.rows --check-video VIDEO
```

The directory check reads non-hidden files in lexical order at two frames
per second. The file check samples uniformly at the target rate of two
frames per second, bounded by the available frame count and the range
4 to 768. Temporary decoded images are removed on exit. Both modes use the
recorder's bicubic resampler. FFmpeg decoding and resampling can differ
from historical TorchCodec and torchvision measurements.

Each check prints the grid, row count, minimum cosine, worst row distance
relative to the median reference norm, expanded prompt, token count and a
greedy answer of at most 60 tokens. The decoder uses the fixed questions
and Qwen3.5-0.8B vocabulary, with thinking disabled. It runs the recurrent
and full attention layers independently of Model Runner. The row metrics
and answer are for comparison. Malformed dumps and missing inputs fail.
