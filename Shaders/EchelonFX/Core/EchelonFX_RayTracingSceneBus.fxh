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

EchelonFX | Ray-Tracing Scene and Reflection Buses

Scene mip radiance and reflection history resources shared by Global
Illumination and Reflections.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

// Scene mip pyramid (half-res RGBA16F, six auto-generated levels). RGB =
// scene color at the writing point in the effect chain; A of mip 0 = the
// writing frame's tag (the auto-generation averages alpha into the coarser
// levels, which no consumer reads - freshness reads mip 0 explicitly).
texture2D EchelonFX_SceneMips < pooled = false; >
{
    Width = BUFFER_WIDTH / 2;
    Height = BUFFER_HEIGHT / 2;
    Format = RGBA16F;
    MipLevels = 6;
};
sampler2D EFX_RT_SceneMipsLinear
{
    Texture = EchelonFX_SceneMips;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = LINEAR;
};
sampler2D EFX_RT_SceneMipsTagPoint
{
    Texture = EchelonFX_SceneMips;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Reflection radiance history (RGBA16F: RGB = accumulated reflection
// radiance, A = exact frame tag of the writing frame). Shared so GI's
// cross-effect multi-bounce can read the temporally accumulated reflections
// at its hit pixels as additional bounce evidence.
texture2D EchelonFX_ReflectionHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F; // RGB: accumulated reflection radiance, A: exact frame tag of the writing frame
};
sampler2D EFX_RT_ReflectionHistoryPoint
{
    Texture = EchelonFX_ReflectionHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
