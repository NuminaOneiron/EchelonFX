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

EchelonFX | Exposure Metering

Pure exposure-metering transforms shared by the HDR exposure pipeline.

===============================================================================*/
#pragma once

// --- Exposure metering core ------------------------------------------------------
//
// The photometric pieces every metering stage shares: the log-space scene
// key (the 18%-anchor space exposure adaptation integrates in), the
// asymmetric exponential adaptation (the eye-integration form - bright
// scenes adapt on the bright rate, dark scenes on the dark rate, so a cut
// neither blinds nor strobes), the key-to-stops and stops-to-exposure
// solves, and the highlight/shadow percentile band weights the split
// metering stages consume. Pure math on caller-collected luma statistics:
// the metering grid itself (its texture, resolution and sample ladder) is
// per-effect work, so no texture policy rides on this core.

// Perceptual (log2) scene key for one luma value, anchored at 18% middle
// gray (0 = the anchor; +1 = one stop brighter).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_LogKey(float luma)
{
    return log2(max(luma, EFX_EPSILON)) - log2(0.18);
}


// The key-to-stops and stops-to-exposure solves: how many stops the current
// key sits from the anchor target, and the linear exposure multiplier that
// moves it there (exposure = 2^stops).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_KeyToStops(float targetKey, float currentKey)
{
    return targetKey - currentKey;
}

// The linear exposure multiplier that moves the current key to the anchor
// target (exposure = 2^stops; the paired solve of EFX_Meter_KeyToStops).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_StopsToExposure(float stops)
{
    return exp2(stops);
}

// The split-metering band weights: smooth one-sided soft bands above
// (highlight) and below (shadow) an anchor. The ramp rises from the anchor
// to anchor + reach; everything beyond the reach carries full weight and
// everything on the anchor's other side carries none (a soft threshold, not
// a percentile band). The anchor and reach are in the caller's luma units -
// the HDR metering passes linear-luma constants.
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_HighlightBand(float luma, float anchor, float reach)
{
    return smoothstep(anchor, anchor + max(reach, 0.0), luma);
}

// The shadow-side counterpart of the highlight band (samples below the
// anchor's shadow reach carry weight).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_ShadowBand(float luma, float anchor, float reach)
{
    return 1.0 - smoothstep(anchor - max(reach, 0.0), anchor, luma);
}

// ===========================================================================
