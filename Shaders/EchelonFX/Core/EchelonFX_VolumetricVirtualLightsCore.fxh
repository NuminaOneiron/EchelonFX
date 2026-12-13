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

EchelonFX | Volumetric Virtual Lights Core

Virtual Lights-only surface-response helper. It modulates light emission by
the receiving surface reflectance and is parsed only by Virtual Lights.


Include this header after EchelonFX_VolumetricCore.fxh.

===============================================================================*/



#pragma once


// Surface-tinted illumination (the shared light-surroundings interaction
// law): re-weights a light's emitted energy by the surface it lands on -
// the per-channel reflectance of the pixel's own scene color, normalized by
// its brightest channel. The modulation is the surface's REFLECTANCE
// SPECTRUM (not its absolute brightness - the additive composite already
// accounts for the surface's level): a red-lit wall keeps the red channel
// and absorbs the green/blue, a dark blue wall keeps the blue response, a
// white surface returns the emission unchanged. Energy-never-increasing:
// every factor lies in [0,1], so the modulated glow can only be re-weighted
// toward the surface's palette, never amplified. The default response 0
// returns the emission unchanged (bit-identical).
// emission:    the light's resolved emission (the field plus its in-scatter).
// sceneColor:  the pixel's own source (scene) color.
// response:    the light's Surface Response control in [0,1].
float3 EFX_VCore_SurfaceTint(float3 emission, float3 sceneColor, float response)
{
    const float st = saturate(response);
    [flatten] if (st <= 0.0)
        return emission;
    const float3 albedo = max(sceneColor, 0.0.xxx);
    const float peak = max(albedo.r, max(albedo.g, albedo.b));
    // A black surface carries no reflectance evidence: keep the emission
    // unchanged rather than nulling it (the additive composite still lifts
    // genuinely black pixels, so the light must not vanish there).
    [flatten] if (peak <= 1.0e-4)
        return emission;
    const float3 reflectance = albedo * rcp(peak);
    return lerp(emission, emission * reflectance, st);
}
