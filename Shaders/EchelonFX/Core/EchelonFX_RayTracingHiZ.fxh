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

EchelonFX | Ray-Tracing Hi-Z Bus

Six-level AO-only minimum-depth pyramid. These frame-local targets are read
only by Ambient Occlusion's Hi-Z/GTAO estimate path and are eligible for
cross-effect pooling; no consumer needs their contents after the AO technique.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

// Hi-Z min-depth pyramid: six R16F levels at halving resolutions, each
// storing the minimum linearized depth over its 2^k block. Built by the
// Ambient Occlusion technique's six reduction passes (the separate-texture
// form follows the reference: ReShade's GenerateMipMaps uses box-average,
// not the min-reduction the conservative-leap traversal needs).
texture2D EchelonFX_HiZMip0 < pooled = true; > { Width = BUFFER_WIDTH;      Height = BUFFER_HEIGHT;      Format = R16F; };
texture2D EchelonFX_HiZMip1 < pooled = true; > { Width = BUFFER_WIDTH / 2;  Height = BUFFER_HEIGHT / 2;  Format = R16F; };
texture2D EchelonFX_HiZMip2 < pooled = true; > { Width = BUFFER_WIDTH / 4;  Height = BUFFER_HEIGHT / 4;  Format = R16F; };
texture2D EchelonFX_HiZMip3 < pooled = true; > { Width = BUFFER_WIDTH / 8;  Height = BUFFER_HEIGHT / 8;  Format = R16F; };
texture2D EchelonFX_HiZMip4 < pooled = true; > { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = R16F; };
texture2D EchelonFX_HiZMip5 < pooled = true; > { Width = BUFFER_WIDTH / 32; Height = BUFFER_HEIGHT / 32; Format = R16F; };
sampler2D EFX_RT_HiZMip0Point { Texture = EchelonFX_HiZMip0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip1Point { Texture = EchelonFX_HiZMip1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip2Point { Texture = EchelonFX_HiZMip2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip3Point { Texture = EchelonFX_HiZMip3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip4Point { Texture = EchelonFX_HiZMip4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip5Point { Texture = EchelonFX_HiZMip5; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
