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

EchelonFX | Volumetric Depth and Light Response

Depth-anchored phase and per-system light response shared by Volumetric Dust
and Volumetric Fog.


Include this header after EchelonFX_VolumetricCore.fxh.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"
#include "EchelonFX_VolumetricCore.fxh"

// contract-required: compatibility API pinned by echelonfx_validate.py; current volumetric effects use the Advanced overload.
float EFX_VCore_LightResponse(float toneMappedLuma, float threshold, float response,
                              float contrast = 1.0)
{
    float result = 1.0;
    if (!(threshold <= 0.0 || response <= 0.0))
    {
        float gate = EFX_VCore_BrightnessGate(toneMappedLuma, threshold);
        gate = EFX_VCore_ContrastResponse(gate, contrast);
        // Continuous engagement: the neutral 1.0 bypass at threshold or
        // response 0 is the limit of the active curve, not a jump away from
        // it - the gated response blends in over the first 0.05 of each.
        const float engage = saturate(threshold * 20.0) * saturate(response * 20.0);
        result = lerp(1.0, 0.20 + gate * max(response, 0.0), engage);
    }
    return result;
}
float EFX_VCore_LightResponseAdvanced(
    float toneMappedLuma, float threshold, float response, float contrast,
    int curveMode, float pivotOffset, float shadowToe, float highlightShoulder)
{
    float result = 1.0;
    if (!(threshold <= 0.0 || response <= 0.0))
    {
        const float gate = EFX_VCore_BrightnessGate(toneMappedLuma, threshold);
        const float shapedGate = EFX_VCore_AdvancedContrastResponse(
            gate, contrast, curveMode, pivotOffset, shadowToe, highlightShoulder);
        // Continuous engagement (see EFX_VCore_LightResponse): the neutral
        // 1.0 bypass at threshold or response 0 is the limit of the curve.
        const float engage = saturate(threshold * 20.0) * saturate(response * 20.0);
        result = lerp(1.0, 0.20 + shapedGate * max(response, 0.0), engage);
    }
    return result;
}

float EFX_VCore_DepthAnchoredPhase(float depth)
{
    return depth * 5.0;
}
