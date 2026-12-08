// ============================================================================
// Header-harness fixture: iMMERSE / MartysMods/mmx_fft.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the FFT compute library
// that no in-tree effect file includes. This is harness instrumentation, not
// a shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires a consumer to provide.
// mmx_fft.fxh is deliberately not #pragma once-guarded ("allow including
// multiple times so we can create multiple instances of the same shader");
// every inclusion requires FFT_WORKING_SIZE, FFT_INSTANCE, FFT_AXIS and
// FFT_CHANNELS to be predefined (the header #errors otherwise) and expects
// TAU to already exist, i.e. the consumer includes mmx_math.fxh first.
// Each instance only declares functions plus one groupshared scratch buffer
// (tgsm); all data flows through the sampler (s_in) and storage (s_out)
// parameters of fft_pass_mixed_radix, so this fixture provides one input
// texture + sampler and one output texture + storage per instance, exactly
// like a real ping-pong FFT chain.
//
// Three instances are instantiated so every tail of the mixed-radix
// decomposition is code-generated: FFT_WORKING_SIZE 256 ends in the
// "2x radix4 in parallel" branch, 128 in the "4x radix2 in parallel"
// branch and 64 in the plain radix8 branch; the second instance exercises
// the vertical axis (FFT_AXIS 1) and the 4-channel (RGBA) variant, and both
// transform directions (forward/inverse) are dispatched. Thread groups hold
// exactly FFT_WORKING_SIZE / 8 = group_size threads, one group per image
// row (axis 0) or column (axis 1), which is what the stockham_transpose
// scratch indexing assumes.
//
// NOTE: ReShade.fxh is deliberately NOT included. Like every real MartysMods
// consumer (MartysMods_MXAO.fx, MartysMods_FILMGRAIN.fx, ...), the fixture
// must not pull it in: ReShade.fxh's legacy compat macros BUFFER_PIXEL_SIZE /
// BUFFER_SCREEN_SIZE / BUFFER_ASPECT_RATIO collide with the equally named
// static constants in mmx_global.fxh and turn its declarations into syntax
// errors. The compute entry shape below is copied from those consumers.
// ============================================================================

#include "iMMERSE/MartysMods/mmx_math.fxh" // TAU etc., required by mmx_fft.fxh

//--- instance A: 256 point, horizontal, 2 channels ---------------------------

#define FFT_WORKING_SIZE 256
#define FFT_INSTANCE FFT_HARNESS_A
#define FFT_AXIS 0
#define FFT_CHANNELS 2
#include "iMMERSE/MartysMods/mmx_fft.fxh"

texture2D __harnessFFT_A_In  < pooled = true; > { Width = 256; Height = 256; Format = RGBA16F; };
texture2D __harnessFFT_A_Out < pooled = true; > { Width = 256; Height = 256; Format = RGBA16F; };
sampler2D sHarnessFFT_A_In   { Texture = __harnessFFT_A_In; };
sampler2D sHarnessFFT_A_Out  { Texture = __harnessFFT_A_Out; };
storage2D stHarnessFFT_A_In  { Texture = __harnessFFT_A_In; };
storage2D stHarnessFFT_A_Out { Texture = __harnessFFT_A_Out; };

//--- instance B: 128 point, vertical, 4 channels ------------------------------

#undef FFT_WORKING_SIZE
#undef FFT_INSTANCE
#undef FFT_AXIS
#undef FFT_CHANNELS
#define FFT_WORKING_SIZE 128
#define FFT_INSTANCE FFT_HARNESS_B
#define FFT_AXIS 1
#define FFT_CHANNELS 4
#include "iMMERSE/MartysMods/mmx_fft.fxh"

texture2D __harnessFFT_B_In  < pooled = true; > { Width = 128; Height = 128; Format = RGBA16F; };
texture2D __harnessFFT_B_Out < pooled = true; > { Width = 128; Height = 128; Format = RGBA16F; };
sampler2D sHarnessFFT_B_In   { Texture = __harnessFFT_B_In; };
storage2D stHarnessFFT_B_Out { Texture = __harnessFFT_B_Out; };

//--- instance C: 64 point, horizontal, 2 channels, inverse --------------------

#undef FFT_WORKING_SIZE
#undef FFT_INSTANCE
#undef FFT_AXIS
#undef FFT_CHANNELS
#define FFT_WORKING_SIZE 64
#define FFT_INSTANCE FFT_HARNESS_C
#define FFT_AXIS 0
#define FFT_CHANNELS 2
#include "iMMERSE/MartysMods/mmx_fft.fxh"

texture2D __harnessFFT_C_In  < pooled = true; > { Width = 64; Height = 64; Format = RGBA16F; };
texture2D __harnessFFT_C_Out < pooled = true; > { Width = 64; Height = 64; Format = RGBA16F; };
sampler2D sHarnessFFT_C_In   { Texture = __harnessFFT_C_In; };
storage2D stHarnessFFT_C_Out { Texture = __harnessFFT_C_Out; };

//--- compute entry points (same shape the iMMERSE/METEOR effects use) --------

struct CSIN
{
    uint3 groupthreadid    : SV_GroupThreadID;
    uint3 groupid          : SV_GroupID;
    uint3 dispatchthreadid : SV_DispatchThreadID;
    uint  threadid         : SV_GroupIndex;
};

void CS_Harness_FFT_A_Forward(in CSIN i)
{
    FFT_HARNESS_A::fft_pass_mixed_radix(i.dispatchthreadid.xy, i.threadid, sHarnessFFT_A_In, stHarnessFFT_A_Out, true);
}

void CS_Harness_FFT_A_Inverse(in CSIN i)
{
    // Round trip through the output buffer, like an inverse FFT pass would.
    FFT_HARNESS_A::fft_pass_mixed_radix(i.dispatchthreadid.xy, i.threadid, sHarnessFFT_A_Out, stHarnessFFT_A_In, false);
}

void CS_Harness_FFT_B_Forward(in CSIN i)
{
    FFT_HARNESS_B::fft_pass_mixed_radix(i.dispatchthreadid.xy, i.threadid, sHarnessFFT_B_In, stHarnessFFT_B_Out, true);
}

void CS_Harness_FFT_C_Inverse(in CSIN i)
{
    FFT_HARNESS_C::fft_pass_mixed_radix(i.dispatchthreadid.xy, i.threadid, sHarnessFFT_C_In, stHarnessFFT_C_Out, false);
}

technique __harness_iMMERSE_mmx_fft
{
    pass { ComputeShader = CS_Harness_FFT_A_Forward<32, 1>;  DispatchSizeX = 1;   DispatchSizeY = 256; }
    pass { ComputeShader = CS_Harness_FFT_A_Inverse<32, 1>;  DispatchSizeX = 1;   DispatchSizeY = 256; }
    pass { ComputeShader = CS_Harness_FFT_B_Forward<1, 16>;  DispatchSizeX = 128; DispatchSizeY = 1; }
    pass { ComputeShader = CS_Harness_FFT_C_Inverse<8, 1>;   DispatchSizeX = 1;   DispatchSizeY = 64; }
}
