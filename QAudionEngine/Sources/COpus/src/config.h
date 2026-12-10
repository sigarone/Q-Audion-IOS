// Q-Audion iOS: libopus configuration for SPM
// Replaces autoconf-generated config.h

#ifndef OPUS_CONFIG_H
#define OPUS_CONFIG_H

#define OPUS_BUILD 1

// Use floating-point implementation (better for iOS/Apple Silicon)
#define FLOAT_APPROX 1
#define FLOATING_POINT 1

// Package info
#define PACKAGE_VERSION "1.6.1-qaudion"

// Standard features available on Apple platforms
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_MEMORY_H 1
#define HAVE_STRINGS_H 1
#define HAVE_ALLOCA_H 1
#define HAVE_DLFCN_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_UNISTD_H 1
#define HAVE_LRINTF 1
#define HAVE_LRINT 1

// Use alloca for stack allocation
#define USE_ALLOCA 1

// Restrict keyword
#define OPUS_RESTRICT restrict

// Variable-length arrays
#define VAR_ARRAYS 1

// No custom modes (standard Opus only)
// #define CUSTOM_MODES 1

// No fixed-point (using float)
// #define FIXED_POINT 1

// ARM NEON intrinsics (arm64 devices and Apple-silicon simulators).
//
// 2026-12-10. The celt/arm and silk/arm NEON sources are vendored (guarded by
// __aarch64__ so an x86_64 simulator build still compiles) and every arm64
// target presumes NEON, which is part of the ARMv8 baseline, so no runtime
// detection is needed: OPUS_HAVE_RTCD stays undefined and the headers in
// celt/arm and silk/arm bind the NEON functions directly. OPUS_ARM_PRESUME_NEON
// is required as well: without it the PRESUME_NEON() name macro in armcpu.h falls
// back to the _c variants (silk_NSQ_del_dec_c, ...). Similar to the intrinsic set
// the Android engine builds (which adds runtime detection and dotprod). The DNN dotprod kernels are NOT
// part of this (they need a per-file -march that SwiftPM cannot express); the
// FARGAN path keeps using vec_neon.h, selected by __ARM_NEON in dnn/vec.h.
#if defined(__aarch64__)
#define OPUS_ARM_MAY_HAVE_NEON_INTR 1
#define OPUS_ARM_PRESUME_NEON 1
#define OPUS_ARM_PRESUME_NEON_INTR 1
#define OPUS_ARM_PRESUME_AARCH64_NEON_INTR 1
#endif

// Deep PLC (FARGAN) — the neural concealment from Opus 1.5.
//
// 2026-08-11. Android has had this since `2312fa00`; iOS did not, and the
// difference is audible rather than theoretical. When a packet is missing the
// two platforms conceal it differently: Android synthesises plausible continuing
// speech, iOS falls back to classic libopus concealment, whose own comment in
// `AudioCapture` describes it decaying into audible ringing. A user on a real
// device called it "metallico" on the first long-profile call, and the long
// profile makes it worse in the obvious way — every concealment event lasts
// 60 ms instead of 20, so the worse method is also exposed three times longer.
//
// Compiled WITHOUT the SIMD kernels, unlike Android. This build defines no
// `OPUS_HAVE_RTCD` (see the block above — the whole codec is generic C here),
// so `nnet.c` dispatches straight to the C implementations in `nnet_default.c`
// and the `dnn/arm/` sources Android needs would have nothing to dispatch to.
// That also sidesteps the per-file `-march=armv8.2-a+dotprod` those kernels
// require, which SwiftPM cannot express — cSettings apply to a whole target.
//
// The C path is slower, and that is affordable HERE specifically: FARGAN runs
// only while concealing, not on every frame, so its duty cycle is the packet
// loss rate rather than 100%. If profiling ever says otherwise, the fix is a
// separate SwiftPM target for the dotprod kernel, not turning this off.
//
// Decoder-side only. Nothing changes on the wire and a peer without it is
// unaffected. Activation is NOT automatic: the model links in and never runs
// until `OPUS_SET_COMPLEXITY(5)` is set on the decoder — see `OpusCodec`, and
// see Android's `opus_jni.c:333` for the same call and the same warning.
#define ENABLE_DEEP_PLC 1

#endif // OPUS_CONFIG_H
