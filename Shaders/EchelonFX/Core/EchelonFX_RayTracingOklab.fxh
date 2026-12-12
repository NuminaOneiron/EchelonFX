/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

MIT License

Copyright (c) 2026 Numina Oneiron

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

===============================================================================

EchelonFX | Ray-Tracing Oklab

Optional Oklab encode/decode and perceptual interpolation shared by Global
Illumination and Reflections. This module is math-only and has no texture or
sampler dependencies.

===============================================================================*/



#pragma once
#ifndef EFX_RAYTRACING_OKLAB_FXH_INCLUDED
#define EFX_RAYTRACING_OKLAB_FXH_INCLUDED

// Oklab perceptual color space encode/decode (the uber-RT Oklab-blend lineage).
// Oklab is the perceptually uniform color space by Björn Ottosson, 2020.
// The encode converts sRGB to Oklab L/a/b via the closed-form LMS-pow-cube-root
// -> Oklab matrix; the decode inverts it (Oklab -> LMS-cube -> sRGB). Both are
// shared by EFX_OklabLerp (the temporal blend helper) and by SSGI's Oklab
// Distance Attenuation control (which divides the lightness channel by a
// distance-dependent factor without going through the full lerp). Negative
// LMS values are handled via sign()*pow(abs(), 1/3) so the cube root is
// well-defined for negative inputs (no NaN).
float3 EFX_RT_RGBtoOKL(float3 c)
{
    float3 lms = float3(
        0.4122214708 * c.r + 0.5363325364 * c.g + 0.0514459929 * c.b,
        0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b,
        0.0883024649 * c.r + 0.2817188746 * c.g + 0.6299787005 * c.b);
    float3 cube = float3(sign(lms.x) * pow(abs(lms.x), 0.3333333),
                         sign(lms.y) * pow(abs(lms.y), 0.3333333),
                         sign(lms.z) * pow(abs(lms.z), 0.3333333));
    return float3(
        0.2104542553 * cube.x + 0.7936177850 * cube.y - 0.0040720468 * cube.z,
        1.9779984951 * cube.x - 2.4285922050 * cube.y + 0.4505937099 * cube.z,
        0.0259040371 * cube.x + 0.7827717662 * cube.y - 0.8086757660 * cube.z);
}
float3 EFX_RT_OKLtoRGB(float3 lab)
{
    float3 cube = float3(
        lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z,
        lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z,
        lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z);
    float3 lms = cube * cube * cube;
    return float3(
        4.0767416621 * lms.x - 3.3077115913 * lms.y + 0.2309699292 * lms.z,
        -1.2684380046 * lms.x + 2.6097574011 * lms.y - 0.3413193965 * lms.z,
        -0.0041960863 * lms.x - 0.7034186147 * lms.y + 1.7076147010 * lms.z);
}

// Oklab perceptual color interpolation (the uber-RT Oklab-blend lineage):
// converts both colors to Oklab (the perceptually uniform color space by
// Björn Ottosson, 2020), interpolates the L/a/b channels linearly, then
// converts back to RGB. In Oklab the midpoint of a red->green blend is a
// perceptually correct yellow - no muddy hue shift (the artifact linear RGB
// and YCoCg temporal blends produce during convergence). ~30 ALU per call.
// Delegates the encode/decode to the shared EFX_RT_RGBtoOKL/EFX_RT_OKLtoRGB
// helpers (also consumed by SSGI's Oklab Distance Attenuation).
float3 EFX_OklabLerp(float3 a, float3 b, float t)
{
    float3 lab_a = EFX_RT_RGBtoOKL(a);
    float3 lab_b = EFX_RT_RGBtoOKL(b);
    float3 lab = lerp(lab_a, lab_b, t);
    return EFX_RT_OKLtoRGB(lab);
}




// ---------------------------------------------------------------------------

#endif // EFX_RAYTRACING_OKLAB_FXH_INCLUDED
