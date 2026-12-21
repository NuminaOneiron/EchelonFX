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

EchelonFX | Ray-Tracing Reflections

Reflections-only scene-mip freshness probe. The helper consumes the scene-mip
tag resource and frame-tag contract from the base ray-tracing core.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

#ifndef EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED
#define EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED
bool EFX_RT_SceneMipsFresh(float frameCount)
{
    bool fresh = false;
    if (!(frameCount <= 0.0))
    {
        // The scene copy publishes only a positive frame tag; accepting the
        // poisoned form could validate a pyramid left by an earlier frame.
        float tag = tex2Dlod(EFX_RT_SceneMipsTagPoint, float4(0.5, 0.5, 0.0, 0.0)).a;
        fresh = abs(tag - EFX_FrameTag((int)frameCount)) < 0.25;
    }
    return fresh;
}

#endif // EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED
