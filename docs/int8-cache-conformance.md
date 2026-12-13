# Int8 activation and four-bit cache conformance

`P12-A16-NUM-001` exposed a mismatch in the conformance oracle. The CPU rounds matrix inputs to signed bytes
before multiplying Q8_0 weights. The reference previously kept those inputs in binary64, then rounded its KV
cache to four bits. Activation rounding can cross a cache rounding boundary, so these compute different caches.

The original Phi3 Q8_0 trace illustrates this: element 15 of the first value row is `0.2414055794492643` in the
floating-input reference and `0.247397631` in native int8 arithmetic. Their four-bit codes are 8 and 9. This
does not demonstrate a native cache indexing or packing defect, and the repair does not change production math.

The independent transformer now optionally models Q8_0/Q4_0 matrix inputs with a binary32 max/127 scale per
32 values, signed-byte rounding and clamping, followed by its existing independent matrix and cache arithmetic.
It identifies each matrix by its stored format, including slices of fused Phi3 projections; floating-point
matrices such as LFM3's head gate retain floating inputs. It does not call production quantization or products.
Closing or loading a reference resets both this mode and the matrix metadata.

Conformance uses this composed oracle only for unrepacked CPU int8 cases with a four-bit cache side. The
floating backend still uses the original floating-input oracle. Unrounded, half and eight-bit cache comparisons
retain their original full-precision references and quality bounds. No tolerance or matrix membership changes.
This corrects the arithmetic being compared; it does not reduce int8's physical quantization loss.

The dedicated AUnit regression exercises the original Phi3 plain/windowed and LFM3 windowed Q8_0 sequences,
serial and batched execution, a session's captured arithmetic setting, floating-backend control, full-precision
quality comparison, mode toggling, and close/reload. The original failing Phi3 logit must agree within the
existing four-bit absolute bound. All logits retain the existing combined int8/four-bit bound.

## Reproduced partition

Command: `MODEL_RUNNER_REQUIRE_REFERENCE_GPU=true ./bin/tests conformance --arith int8 --part 8/64`.

| Result | Before | After |
| --- | ---: | ---: |
| Process exit | 1 | 0 |
| Sequences | 8,110 | 8,110 |
| Integer values compared | 158,272 | 158,272 |
| Failures | 30 | 0 |
| Refused / unlearned | 0 / 0 | 0 / 0 |
| Wanted / requested | 8,516 / 8,516 | 8,516 / 8,516 |
| Device sequences | 256 | 256 |
| Worst absolute disagreement | 0.743631456786439 | 0.362464868917560 |

The before run uses qualified source `8298f80fd3827b707ecaeef7a0e4ba26ff54bf2d`. This table covers the complete
reported Q8_0 partition, including its device sequences; it is not a claim about a complete int8 matrix sweep.

The Q4_0 int8 partition (`--part 4/64`) also passes: 8,110 sequences, 154,744 compared values, 256 device
sequences, wanted/requested 8,516/8,516, and zero failures, refusals or unlearned expectations. Default floating
arithmetic passes both partitions (8,200 and 8,110 sequences respectively). The default `conformance --short`
sweep passes 8,688 sequences with zero failures, refusals or unlearned expectations.
