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

EchelonFX | Ray-Tracing Specular Occlusion

Bent-normal cone occlusion used by Reflections and Global Illumination.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"

float EFX_RT_SpecularOcclusion(float3 viewDirection, float3 bentNormal, float roughness)
{
    float cosAv = saturate(dot(viewDirection, bentNormal));
    float sinAv = sqrt(max(1.0 - cosAv * cosAv, 0.0));
    float alpha = saturate(roughness * roughness);
    float coneCos = 1.0 - alpha;
    float tanThetaU = (coneCos > 1.0e-4)
        ? sqrt(max(1.0 - coneCos * coneCos, 0.0)) / coneCos
        : 1.0e4; // the fully rough lobe's cone tangent saturates the occlusion
    return saturate(cosAv / (cosAv + tanThetaU * sinAv + EFX_EPSILON));
}
