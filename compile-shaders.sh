#!/bin/sh
#  Compile every device shader and write src/library/model_runner-shaders.ads.
#
#  The Ada package holds each compiled shader as a Word_Array named for the
#  compiled file, with the digest of its source beside it; `tests shader`
#  writes the package whole from the (source, compiled) pairs it is given, so
#  every variant must be named on one call or the package loses the ones left
#  out.  A shader source is compiled once, or several times with different
#  defines where the engine binds it as several pipelines -- attention.comp
#  six ways, matrix_product.comp six, and the two subgroup pairs.
#
#  The defines and the SPIR-V version each variant needs are below.  This
#  recipe was checked by regenerating the package from it and finding it byte
#  for byte the one in the tree, so a build from here is the build that is
#  committed.  glslangValidator picks the SPIR-V version from --target-env:
#  vulkan1.0 gives 1.0, vulkan1.1 gives 1.3 (the subgroup and fp16 kernels),
#  vulkan1.3 gives 1.6 (the cooperative-matrix kernels).
#
#  Run from the repository root.  Needs glslangValidator and a built tests
#  tool (tests/bin/tests).  The integer-dot walks need a glslangValidator
#  that knows GL_EXT_integer_dot_product (16 or later); name it in
#  DOT_GLSLANG where the one on the path is older.

#  With --check nothing in the tree is written: the packages are made in a
#  scratch root and compared with the committed ones, and the script exits 1
#  naming each that differs.  A source digest can be brought up to date by
#  hand while the words beside it stay those of an older source -- two
#  packages were found so on 2026-12-09 -- and only compiling again shows it.
#  Exit 3 means it could not be asked here: no compiler that knows the
#  integer dot, or no spirv-as.

set -e

CHECK=false
if [ "$1" = "--check" ]; then
    CHECK=true
fi

ROOT=$(cd "$(dirname "$0")" && pwd)
SPV=$(mktemp -d)
trap 'rm -rf "$SPV"' EXIT

#  Every variant needs a compiler; the integer-dot walks need version 16 or
#  later, and the controlled-arithmetic kernels the SPIR-V tools.
DOT="${DOT_GLSLANG:-glslangValidator}"
dot_major=$("$DOT" --version 2>/dev/null | sed -n 's/^Glslang Version: [0-9]*:\([0-9]*\)\..*/\1/p')
if [ -z "$dot_major" ] || [ "$dot_major" -lt 16 ] \
   || ! command -v glslangValidator > /dev/null \
   || ! command -v spirv-as > /dev/null || ! command -v spirv-dis > /dev/null \
   || ! command -v spirv-val > /dev/null; then
    echo "no glslang 16 or later (name it in DOT_GLSLANG) or no SPIR-V tools" >&2
    exit 3
fi

#  The compiler names every source it reads; a check reports only what
#  differs, on the error stream.
if $CHECK; then
    exec > /dev/null
fi

TESTS="$ROOT/tests/bin/tests"
if [ ! -x "$TESTS" ]; then
    echo "build the tests tool first: (cd tests && alr build)" >&2
    exit 1
fi

PAIRS=""

#  compile NAME SOURCE TARGET [DEFINE ...]
#    NAME is the compiled file's stem, which is the Ada constant's name; the
#    source is named to `tests shader` so the digest is the source's.
compile () {
    name=$1; src=$2; target=$3; shift 3
    out="$SPV/$name.spv"
    defs=""
    for d in "$@"; do defs="$defs -D$d"; done
    # shellcheck disable=SC2086
    glslangValidator --target-env "$target" $defs "$ROOT/src/shaders/$src" -o "$out"
    PAIRS="$PAIRS ../src/shaders/$src $out"
}

#  compile_dots NAME SOURCE TARGET [DEFINE ...] -- as compile, with the
#  compiler that knows the integer dot.
compile_dots () {
    name=$1; src=$2; target=$3; shift 3
    out="$SPV/$name.spv"
    defs=""
    for d in "$@"; do defs="$defs -D$d"; done
    if $CHECK; then
        # shellcheck disable=SC2086
        "$DOT" --target-env "$target" $defs "$ROOT/src/shaders/$src" -o "$out" 2>&1
    else
        # shellcheck disable=SC2086
        "$DOT" --target-env "$target" $defs "$ROOT/src/shaders/$src" -o "$out"
    fi
    PAIRS="$PAIRS ../src/shaders/$src $out"
}

# Controlled reference arithmetic needs explicit IEEE modes in SPIR-V.
# The source is ordinary GLSL; these modes are part of its recorded build.
compile_controlled () {
    name=$1; src=$2
    out="$SPV/$name.spv"
    glslangValidator --target-env vulkan1.1 "$ROOT/src/shaders/$src" -o "$out"
    spirv-dis "$out" -o "$SPV/controlled.asm"
    entry_point=$(awk '$1 == "OpEntryPoint" && $2 == "GLCompute" { print $3; exit }' "$SPV/controlled.asm")
    awk -v entry="$entry_point" '
      /OpCapability Shader/ {
        print; print "OpCapability DenormPreserve"; print "OpCapability SignedZeroInfNanPreserve";
        print "OpCapability RoundingModeRTE"; next
      }
      /OpExtInstImport/ { print "OpExtension \"SPV_KHR_float_controls\"" }
      { print }
      /OpExecutionMode .* LocalSize/ {
        print "OpExecutionMode " entry " DenormPreserve 32";
        print "OpExecutionMode " entry " DenormPreserve 64";
        print "OpExecutionMode " entry " SignedZeroInfNanPreserve 32";
        print "OpExecutionMode " entry " SignedZeroInfNanPreserve 64";
        print "OpExecutionMode " entry " RoundingModeRTE 32";
        print "OpExecutionMode " entry " RoundingModeRTE 64"
      }
    ' "$SPV/controlled.asm" > "$SPV/controlled-modes.asm"
    spirv-as --target-env vulkan1.1 "$SPV/controlled-modes.asm" -o "$out"
    spirv-val --target-env vulkan1.1 "$out"
    PAIRS="$PAIRS ../src/shaders/$src $out"
}

compile attention                    attention.comp        vulkan1.0
compile attention_subgroups          attention.comp        vulkan1.1 SUBGROUPS WIDE
compile attention_tiled              attention.comp        vulkan1.1 SUBGROUPS QUERY_TILE
compile attention_halved             attention.comp        vulkan1.1 SUBGROUPS HALVED WIDE
compile attention_bundled            attention.comp        vulkan1.1 SUBGROUPS HALVED WIDE GROUPED
compile attention_bundle_exact       attention.comp        vulkan1.1 SUBGROUPS WIDE FOURS GROUPED
compile attention_grouped_exact      attention.comp        vulkan1.1 SUBGROUPS WIDE GROUPED
compile combine                      combine.comp          vulkan1.0
compile combine_native               combine.comp          vulkan1.0 NATIVE_CONTROLS=1
compile row_product                  row_product.comp      vulkan1.0
compile row_product_low              row_product.comp      vulkan1.0 LOW_BITS
compile row_product_super            row_product_super.comp vulkan1.1 NUM_ROWS=2u
compile row_product_super_long       row_product_super.comp vulkan1.1 NUM_ROWS=2u KSPLIT=2u
compile row_product_super_multi      row_product_super.comp vulkan1.1 NUM_ROWS=8u MULTI
compile row_product_super_glu        row_product_super.comp vulkan1.1 NUM_ROWS=1u GLU
compile row_product_super_glu_multi  row_product_super.comp vulkan1.1 NUM_ROWS=4u MULTI GLU
compile_dots row_product_super_reference row_product_reference.comp vulkan1.1
compile_dots row_product_super_reference_batch row_product_reference.comp vulkan1.1 QUERY_TILE=4
compile_dots row_product_super_multi_dots     row_product_super.comp vulkan1.1 NUM_ROWS=8u MULTI DOTS
compile_dots row_product_super_glu_multi_dots row_product_super.comp vulkan1.1 NUM_ROWS=4u MULTI GLU DOTS
compile row_product_gsq_reference row_product_gsq_reference.comp vulkan1.1
compile_dots row_product_gsq_reference_dots row_product_gsq_reference.comp vulkan1.1 PACKED_DOTS PACKED_SIGNS PACKED_READS PACKED_SMALL PACKED_FACTORS
compile_dots row_product_gsq_reference_iq3_s row_product_gsq_reference.comp vulkan1.1 PACKED_DOTS PACKED_SIGNS PACKED_READS PACKED_SMALL PACKED_FACTORS FIXED_GSQ_FORMAT=16
compile round_vectors                round_vectors.comp    vulkan1.0
compile round_reference              round_reference.comp  vulkan1.1
compile_controlled reference_activation reference_activation.comp
compile row_product_super5           row_product_super5.comp vulkan1.1 NUM_ROWS=2u
compile row_product_super5_long      row_product_super5.comp vulkan1.1 NUM_ROWS=2u KSPLIT=2u
compile row_product_super5_multi     row_product_super5.comp vulkan1.1 NUM_ROWS=8u MULTI
compile_dots row_product_super5_multi_dots row_product_super5.comp vulkan1.1 NUM_ROWS=8u MULTI DOTS
compile row_product_super6           row_product_super6.comp vulkan1.1 NUM_ROWS=2u
compile row_product_super6_mid       row_product_super6.comp vulkan1.1 NUM_ROWS=2u SHARED_SCALES
compile row_product_super6_long      row_product_super6.comp vulkan1.1 NUM_ROWS=2u KSPLIT=2u SHARED_SCALES
compile row_product_super6_multi     row_product_super6.comp vulkan1.1 NUM_ROWS=8u MULTI SHARED_SCALES
compile_dots row_product_super6_multi_dots row_product_super6.comp vulkan1.1 NUM_ROWS=8u MULTI SHARED_SCALES DOTS
compile row_product_wave_iq3_s       row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ3_S MANY_ROWS=8u
compile row_product_wave_iq2_xxs     row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_XXS MANY_ROWS=8u
compile row_product_wave_iq2_xs      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_XS MANY_ROWS=8u
compile row_product_wave_iq2_s       row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_S MANY_ROWS=8u
compile row_product_wave_iq3_xxs     row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ3_XXS MANY_ROWS=8u
compile row_product_wave_iq1_s       row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u IQ1_S
compile row_product_wave_iq1_m       row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u IQ1_M
compile_dots row_product_wave_iq3_s_dots     row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ3_S MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq2_xxs_dots   row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_XXS MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq2_xs_dots    row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_XS MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq2_s_dots     row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ2_S MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq3_xxs_dots   row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ3_XXS MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq1_s_dots     row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u IQ1_S DOTS
compile_dots row_product_wave_iq1_m_dots     row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u IQ1_M DOTS
compile row_product_wave_tq1_0       row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u TQ1_0
compile row_product_wave_tq2_0       row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u TQ2_0
compile row_product_wave_q1_0        row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u Q1_0
compile row_product_wave_q2_0        row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u Q2_0
compile row_product_wave_q8_0         row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0
compile row_product_wave_q8_0_short   row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0
compile row_product_wave_q8_0_v2      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=2u
compile row_product_wave_q8_0_v3      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=3u
compile row_product_wave_q8_0_v4      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=4u
compile row_product_wave_q8_0_v5      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=5u
compile row_product_wave_q8_0_v6      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=6u
compile row_product_wave_q8_0_v7      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=7u
compile row_product_wave_q8_0_v8      row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=8u
compile row_product_wave_q8_0_glu     row_product_wave_low.comp vulkan1.1 NUM_ROWS=1u Q8_0 GLU
compile row_product_wave_q8_0_short_glu row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 GLU
compile row_product_wave_q8_0_v2_glu  row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=2u GLU
compile row_product_wave_q8_0_v3_glu  row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=3u GLU
compile row_product_wave_q8_0_v4_glu  row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=4u GLU
compile_dots row_product_wave_q8_0_v2_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=2u DOTS
compile_dots row_product_wave_q8_0_v3_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=3u DOTS
compile_dots row_product_wave_q8_0_v4_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=4u DOTS
compile_dots row_product_wave_q8_0_v5_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=5u DOTS
compile_dots row_product_wave_q8_0_v6_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=6u DOTS
compile_dots row_product_wave_q8_0_v7_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=7u DOTS
compile_dots row_product_wave_q8_0_v8_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q8_0 VEC=8u DOTS
compile_dots row_product_wave_q8_0_v2_dots_glu row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=2u GLU DOTS
compile_dots row_product_wave_q8_0_v3_dots_glu row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=3u GLU DOTS
compile_dots row_product_wave_q8_0_v4_dots_glu row_product_wave_low.comp vulkan1.1 NUM_ROWS=2u Q8_0 VEC=4u GLU DOTS
compile row_product_wave_iq4_nl       row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ4_NL MANY_ROWS=8u
compile row_product_wave_iq4_xs       row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ4_XS MANY_ROWS=8u
compile row_product_wave_mxfp4        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u MXFP4 MANY_ROWS=8u
compile row_product_wave_mxfp4_glu    row_product_wave_low.comp vulkan1.1 NUM_ROWS=1u MXFP4 GLU
compile_dots row_product_wave_iq4_nl_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ4_NL MANY_ROWS=8u DOTS
compile_dots row_product_wave_iq4_xs_dots row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u IQ4_XS MANY_ROWS=8u DOTS
compile_dots row_product_wave_mxfp4_dots  row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u MXFP4 MANY_ROWS=8u DOTS
compile row_product_wave_nvfp4       row_product_wave_low.comp vulkan1.1 NUM_ROWS=8u NVFP4
compile row_product_wave_q2_k        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q2_K MANY_ROWS=8u MANY_ROWS_FEW=4u
compile_dots row_product_wave_q2_k_dots  row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q2_K MANY_ROWS=8u MANY_ROWS_FEW=4u DOTS
compile row_product_wave_q3_k        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q3_K MANY_ROWS=8u
compile_dots row_product_wave_q3_k_dots  row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q3_K MANY_ROWS=8u DOTS
compile row_product_wave_q4_0        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q4_0 MANY_ROWS=8u MANY_ROWS_FEW=4u
compile row_product_wave_q4_1        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q4_1 MANY_ROWS=8u MANY_ROWS_FEW=4u
compile row_product_wave_q5_0        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q5_0 MANY_ROWS=8u MANY_ROWS_FEW=4u
compile row_product_wave_q5_1        row_product_wave_low.comp vulkan1.1 NUM_ROWS=4u Q5_1 MANY_ROWS=8u MANY_ROWS_FEW=4u
compile row_product_half_f16         row_product_half.comp vulkan1.1 NUM_ROWS=2u
compile row_product_half_bf16        row_product_half.comp vulkan1.1 NUM_ROWS=2u BF16
compile half_batch                   half_batch.comp       vulkan1.0
compile matrix_product               matrix_product.comp   vulkan1.3
compile matrix_extra                 matrix_product.comp   vulkan1.3 MORE_FORMATS
compile matrix_narrow                matrix_product.comp   vulkan1.3 NARROW
compile matrix_narrow_extra          matrix_product.comp   vulkan1.3 MORE_FORMATS NARROW
compile matrix_listed                matrix_product.comp   vulkan1.3 LISTED
compile matrix_listed_extra          matrix_product.comp   vulkan1.3 MORE_FORMATS LISTED
compile matrix_listed_five           matrix_product.comp   vulkan1.3 MORE_FORMATS LISTED Q50_AHEAD
compile matrix_listed_wide           matrix_product.comp   vulkan1.3 LISTED LISTED_WIDE
compile matrix_listed_wide_extra     matrix_product.comp   vulkan1.3 MORE_FORMATS LISTED LISTED_WIDE
compile matrix_low                   matrix_product.comp   vulkan1.3 LOW_BITS
compile matrix_narrow_low            matrix_product.comp   vulkan1.3 LOW_BITS NARROW
compile matrix_mid                   matrix_product.comp   vulkan1.3 NARROW MID
compile matrix_mid_extra             matrix_product.comp   vulkan1.3 MORE_FORMATS NARROW MID
compile matrix_mid_low               matrix_product.comp   vulkan1.3 LOW_BITS NARROW MID
compile matrix_mid_wide              matrix_product.comp   vulkan1.3 NARROW MID MID_WIDE
compile matrix_mid_wide_extra        matrix_product.comp   vulkan1.3 MORE_FORMATS NARROW MID MID_WIDE
compile matrix_mid_wide_low          matrix_product.comp   vulkan1.3 LOW_BITS NARROW MID MID_WIDE
compile matrix_listed_low            matrix_product.comp   vulkan1.3 LOW_BITS LISTED
compile matrix_wider                 matrix_product.comp   vulkan1.3 WIDER
compile matrix_wider_extra           matrix_product.comp   vulkan1.3 MORE_FORMATS WIDER
compile matrix_wider_low             matrix_product.comp   vulkan1.3 LOW_BITS WIDER
compile matrix_tap_short             matrix_product.comp   vulkan1.3 TAP_ROWS=32u
compile matrix_tap_tall              matrix_product.comp   vulkan1.3 TAP_ROWS=96u
compile attention_matrix             attention_matrix.comp vulkan1.3
compile attention_matrix_wide        attention_matrix.comp vulkan1.3 WIDE_HEAD
compile attention_matrix_mid         attention_matrix.comp vulkan1.3 MID_HEAD
compile attention_matrix_wider       attention_matrix.comp vulkan1.3 WIDER_HEAD
compile attention_split              attention_split.comp  vulkan1.3
compile attention_split_narrow       attention_split.comp  vulkan1.3 HEAD_64
compile attention_split_mid          attention_split.comp  vulkan1.3 HEAD_80
compile attention_split_wider        attention_split.comp  vulkan1.3 HEAD_256
compile attention_latent             attention_latent.comp vulkan1.3
compile attention_latent_batch       attention_latent.comp vulkan1.3 WIDE_TILE
compile attention_latent_split       attention_latent.comp vulkan1.3 SPLIT_DEPTH
compile attention_latent_packed      attention_latent.comp vulkan1.3 PACK_PAIR
compile attention_token              attention_token.comp  vulkan1.1
compile attention_token_packed       attention_token.comp  vulkan1.1 PACKED
compile norm                         norm.comp             vulkan1.1
compile norm_rounds                  norm.comp             vulkan1.1 ROUNDS
compile rotate                       rotate.comp           vulkan1.0
compile place                        place.comp            vulkan1.0
compile place_fetch                  place.comp            vulkan1.0 FETCH
compile route                        route.comp            vulkan1.1
compile mix                          mix.comp              vulkan1.0
compile heads                        heads.comp            vulkan1.1
compile merge                        merge.comp            vulkan1.0
compile thin                         thin.comp             vulkan1.0
compile fold                         fold.comp             vulkan1.0
compile f32_tile                     f32_tile.comp         vulkan1.0
compile invert                       invert.comp           vulkan1.0
compile attention_packed             attention_packed.comp vulkan1.0
compile pack                         pack.comp             vulkan1.0
compile unpack                       unpack.comp           vulkan1.1
compile bias                         bias.comp             vulkan1.0
compile attention_packed_subgroups   attention_packed.comp vulkan1.1 SUBGROUPS
compile attention_packed_single      attention_packed.comp vulkan1.1 SUBGROUPS ROW_ROOM=1
compile attention_packed_head_128    attention_packed.comp vulkan1.1 SUBGROUPS HEAD_ROOM=128 RELATIVE_ONLY
compile attention_packed_wave_128    attention_packed.comp vulkan1.1 SUBGROUPS HEAD_ROOM=128 RELATIVE_ONLY ONE_SUBGROUP
compile attention_packed_shuffle_128 attention_packed.comp vulkan1.1 SUBGROUPS HEAD_ROOM=128 RELATIVE_ONLY ONE_SUBGROUP SHUFFLE_WEIGHTS
compile pack_subgroups               pack.comp             vulkan1.1 SUBGROUPS
compile pick                         pick.comp             vulkan1.0
compile assemble                     assemble.comp         vulkan1.0
compile rwkv                         rwkv.comp             vulkan1.0
compile rwkv_wkv                     rwkv_wkv.comp         vulkan1.0
compile mamba2                       mamba2.comp           vulkan1.0
compile mamba2_scan                  mamba2_scan.comp      vulkan1.0
compile mamba_scan                   mamba_scan.comp       vulkan1.0
compile qwen4                        qwen4.comp            vulkan1.0
compile qwen4_select                 qwen4.comp            vulkan1.0 SELECT
compile conv                         conv.comp             vulkan1.0
compile rule                         rule.comp             vulkan1.0
compile rule_held                    rule_held.comp        vulkan1.1
compile rule_held_single             rule_held.comp        vulkan1.1 SINGLE
compile rule_replay                  rule_replay.comp      vulkan1.0
compile keep_clock                   keep_clock.comp       vulkan1.0

if ! $CHECK; then
    # shellcheck disable=SC2086
    (cd "$ROOT/tests" && "$TESTS" shader $PAIRS)
    exit 0
fi

#  The same packages into a scratch root, then compared.
mkdir -p "$SPV/root/src/library"
# shellcheck disable=SC2086
(cd "$ROOT/tests" && "$TESTS" shader $PAIRS "$SPV/root") 2>&1
stale=0
for made in "$SPV"/root/src/library/*.ads; do
    name=$(basename "$made")
    if ! cmp -s "$made" "$ROOT/src/library/$name"; then
        echo "src/library/$name differs from what its sources compile to; run ./compile-shaders.sh" >&2
        stale=1
    fi
done
exit $stale
