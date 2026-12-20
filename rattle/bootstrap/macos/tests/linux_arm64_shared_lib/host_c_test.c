// Copyright 2026 Anthropic PBC
// SPDX-License-Identifier: Apache-2.0

#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef USE_DLOPEN
#include <dlfcn.h>
#endif

typedef struct { uint8_t a, b, c; } Small3;
typedef struct { uint32_t lo, hi; } Small8;
typedef struct { uint64_t a, b; } Pair16;
typedef struct { uint64_t a, b, c, d; } Wide32;
typedef struct { float x, y; } PairF32;
typedef struct { double x, y; } Vec2;
typedef struct { float a, b, c, d; } Vec4F32;

typedef int32_t  (*fn_add_i32)(int32_t, int32_t);
typedef int8_t   (*fn_sub_i8)(int8_t, int8_t);
typedef uint64_t (*fn_mul_u64)(uint64_t, uint64_t);
typedef bool     (*fn_bool_xor)(uint8_t, uint8_t);
typedef float    (*fn_f32_fma)(float, float, float);
typedef double   (*fn_f64_mix)(double, double, double);
typedef uint64_t (*fn_sum10_u64)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                 uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
typedef double   (*fn_sum10_f64)(double, double, double, double, double,
                                 double, double, double, double, double);
typedef __uint128_t (*fn_u128_step)(uint32_t, __uint128_t);
typedef int64_t  (*fn_ptr_add)(const int32_t *, int64_t *, int64_t);
typedef uint64_t (*fn_slice_sum_u32)(const uint32_t *, size_t);
typedef size_t   (*fn_slice_scale_mut)(uint32_t *, size_t, uint32_t);
typedef Small3   (*fn_small3_rot)(Small3);
typedef Small8   (*fn_small8_swap)(Small8);
typedef Pair16   (*fn_pair16_mix)(Pair16, uint64_t);
typedef Wide32   (*fn_wide32_transform)(Wide32, uint64_t);
typedef PairF32  (*fn_hfa_pair_f32)(PairF32, float);
typedef Vec2     (*fn_hfa_vec2)(Vec2, double, double);
typedef Vec4F32  (*fn_hfa_vec4_f32)(Vec4F32);
typedef uint64_t (*fn_custom_alias)(uint64_t);

#ifndef USE_DLOPEN
extern int32_t     rt_add_i32(int32_t, int32_t);
extern int8_t      rt_sub_i8(int8_t, int8_t);
extern uint64_t    rt_mul_u64(uint64_t, uint64_t);
extern bool        rt_bool_xor(uint8_t, uint8_t);
extern float       rt_f32_fma(float, float, float);
extern double      rt_f64_mix(double, double, double);
extern uint64_t    rt_sum10_u64(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
extern double      rt_sum10_f64(double, double, double, double, double,
                                double, double, double, double, double);
extern __uint128_t rt_u128_step(uint32_t, __uint128_t);
extern int64_t     rt_ptr_add(const int32_t *, int64_t *, int64_t);
extern uint64_t    rt_slice_sum_u32(const uint32_t *, size_t);
extern size_t      rt_slice_scale_mut(uint32_t *, size_t, uint32_t);
extern Small3      rt_small3_rot(Small3);
extern Small8      rt_small8_swap(Small8);
extern Pair16      rt_pair16_mix(Pair16, uint64_t);
extern Wide32      rt_wide32_transform(Wide32, uint64_t);
extern PairF32     rt_hfa_pair_f32(PairF32, float);
extern Vec2        rt_hfa_vec2(Vec2, double, double);
extern Vec4F32     rt_hfa_vec4_f32(Vec4F32);
extern uint64_t    rattle_custom_alias(uint64_t);
#endif

static int near_f32(float a, float b) { return fabsf(a - b) < 1e-5f; }
static int near_f64(double a, double b) { return fabs(a - b) < 1e-9; }

int main(int argc, char **argv) {
#ifdef USE_DLOPEN
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path-to-shared-lib>\n", argv[0]);
        return 2;
    }
    void *h = dlopen(argv[1], RTLD_NOW);
    if (!h) {
        fprintf(stderr, "dlopen(%s) failed: %s\n", argv[1], dlerror());
        return 1;
    }
#define LOAD(var, ty, sym) \
    ty var = (ty)dlsym(h, sym); \
    if (!(var)) { fprintf(stderr, "dlsym(%s) failed: %s\n", sym, dlerror()); return 1; }
    LOAD(p_add_i32, fn_add_i32, "rt_add_i32");
    LOAD(p_sub_i8, fn_sub_i8, "rt_sub_i8");
    LOAD(p_mul_u64, fn_mul_u64, "rt_mul_u64");
    LOAD(p_bool_xor, fn_bool_xor, "rt_bool_xor");
    LOAD(p_f32_fma, fn_f32_fma, "rt_f32_fma");
    LOAD(p_f64_mix, fn_f64_mix, "rt_f64_mix");
    LOAD(p_sum10_u64, fn_sum10_u64, "rt_sum10_u64");
    LOAD(p_sum10_f64, fn_sum10_f64, "rt_sum10_f64");
    LOAD(p_u128_step, fn_u128_step, "rt_u128_step");
    LOAD(p_ptr_add, fn_ptr_add, "rt_ptr_add");
    LOAD(p_slice_sum_u32, fn_slice_sum_u32, "rt_slice_sum_u32");
    LOAD(p_slice_scale_mut, fn_slice_scale_mut, "rt_slice_scale_mut");
    LOAD(p_small3_rot, fn_small3_rot, "rt_small3_rot");
    LOAD(p_small8_swap, fn_small8_swap, "rt_small8_swap");
    LOAD(p_pair16_mix, fn_pair16_mix, "rt_pair16_mix");
    LOAD(p_wide32_transform, fn_wide32_transform, "rt_wide32_transform");
    LOAD(p_hfa_pair_f32, fn_hfa_pair_f32, "rt_hfa_pair_f32");
    LOAD(p_hfa_vec2, fn_hfa_vec2, "rt_hfa_vec2");
    LOAD(p_hfa_vec4_f32, fn_hfa_vec4_f32, "rt_hfa_vec4_f32");
    LOAD(p_custom_alias, fn_custom_alias, "rattle_custom_alias");
#else
    (void)argc;
    (void)argv;
    fn_add_i32 p_add_i32 = rt_add_i32;
    fn_sub_i8 p_sub_i8 = rt_sub_i8;
    fn_mul_u64 p_mul_u64 = rt_mul_u64;
    fn_bool_xor p_bool_xor = rt_bool_xor;
    fn_f32_fma p_f32_fma = rt_f32_fma;
    fn_f64_mix p_f64_mix = rt_f64_mix;
    fn_sum10_u64 p_sum10_u64 = rt_sum10_u64;
    fn_sum10_f64 p_sum10_f64 = rt_sum10_f64;
    fn_u128_step p_u128_step = rt_u128_step;
    fn_ptr_add p_ptr_add = rt_ptr_add;
    fn_slice_sum_u32 p_slice_sum_u32 = rt_slice_sum_u32;
    fn_slice_scale_mut p_slice_scale_mut = rt_slice_scale_mut;
    fn_small3_rot p_small3_rot = rt_small3_rot;
    fn_small8_swap p_small8_swap = rt_small8_swap;
    fn_pair16_mix p_pair16_mix = rt_pair16_mix;
    fn_wide32_transform p_wide32_transform = rt_wide32_transform;
    fn_hfa_pair_f32 p_hfa_pair_f32 = rt_hfa_pair_f32;
    fn_hfa_vec2 p_hfa_vec2 = rt_hfa_vec2;
    fn_hfa_vec4_f32 p_hfa_vec4_f32 = rt_hfa_vec4_f32;
    fn_custom_alias p_custom_alias = rattle_custom_alias;
#endif

    // 1. Scalars + narrow sign extension + bool high-bit masking
    assert(p_add_i32(-100, 42) == -58);
    assert(p_sub_i8(10, 25) == -15);
    assert(p_mul_u64(0x100000003ULL, 7ULL) == 0x700000015ULL);
    assert(p_bool_xor(0xFE, 0x03) == true);   // (0 ^ 1) == 1
    assert(p_bool_xor(0xFD, 0x05) == false);  // (1 ^ 1) == 0
    assert(near_f32(p_f32_fma(2.5f, 4.0f, -1.5f), 8.5f));
    assert(near_f64(p_f64_mix(1.25, 2.75, 3.5), 14.0));

    // 2. >8 GPR and >8 FP stack-spilled args
    assert(p_sum10_u64(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) == 55);
    assert(near_f64(p_sum10_f64(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0), 55.0));

    // 3. u128 register pair (tests Linux Rule C.8 even-GPR alignment vs Darwin unaligned pair!)
    __uint128_t big = (((__uint128_t)0x0123456789ABCDEFULL) << 64) | 0xFEDCBA9876543210ULL;
    __uint128_t big_out = p_u128_step(16, big);
    assert(big_out == big + 16);

    // 4. Raw pointers & slices (including empty NULL slice)
    int32_t src_val = -30;
    int64_t dst_val = 0;
    assert(p_ptr_add(&src_val, &dst_val, 100) == 70);
    assert(dst_val == 70);

    uint32_t arr[5] = { 10, 20, 30, 40, 50 };
    assert(p_slice_sum_u32(arr, 5) == 150);
    assert(p_slice_sum_u32(NULL, 0) == 0);
    assert(p_slice_scale_mut(arr, 5, 3) == 5);
    assert(arr[0] == 30 && arr[4] == 150);
    assert(p_slice_scale_mut(NULL, 0, 9) == 0);

    // 5. #[repr(C)] structs: 3-byte, 8-byte, 16-byte, and >16-byte (Rule B.4 + X8 indirect return)
    Small3 s3 = p_small3_rot((Small3){ 10, 20, 30 });
    assert(s3.a == 21 && s3.b == 32 && s3.c == 13);

    Small8 s8 = p_small8_swap((Small8){ 100, 200 });
    assert(s8.lo == 210 && s8.hi == 120);

    Pair16 p16 = p_pair16_mix((Pair16){ 1000, 250 }, 7);
    assert(p16.a == 1250 && p16.b == 507);

    Wide32 orig_w = { 10, 20, 30, 40 };
    Wide32 out_w = p_wide32_transform(orig_w, 5);
    assert(orig_w.a == 10 && orig_w.b == 20 && orig_w.c == 30 && orig_w.d == 40);
    assert(out_w.a == 15 && out_w.b == 30 && out_w.c == 45 && out_w.d == 60);

    // 6. HFAs: 2x f32 (8B word), 2x f64 (16B), 4x f32 (16B)
    PairF32 pf = p_hfa_pair_f32((PairF32){ 3.0f, 5.0f }, 2.0f);
    assert(near_f32(pf.x, 7.0f) && near_f32(pf.y, 9.0f));

    Vec2 v2 = p_hfa_vec2((Vec2){ 1.5, -2.5 }, 0.5, 4.5);
    assert(near_f64(v2.x, 2.0) && near_f64(v2.y, 2.0));

    Vec4F32 v4 = p_hfa_vec4_f32((Vec4F32){ 1.0f, 2.0f, 3.0f, 4.0f });
    assert(near_f32(v4.a, 4.0f) && near_f32(v4.b, 3.0f) &&
           near_f32(v4.c, 2.0f) && near_f32(v4.d, 1.0f));

    // 7. Custom export_name + .data pointer relocation + ARMv8.0-A LL/SC AtomicU64 counter
    // 'R' (82) + '4' (52) = 134
    uint64_t c0 = p_custom_alias(1000);
    uint64_t c1 = p_custom_alias(1000);
    assert(c0 == 1134);
    assert(c1 == 1135);

#ifdef USE_DLOPEN
    dlclose(h);
    printf("ALL AAPCS64 DLOPEN TESTS PASSED OK!\n");
#else
    printf("ALL AAPCS64 LINKED TESTS PASSED OK!\n");
#endif
    return 0;
}
