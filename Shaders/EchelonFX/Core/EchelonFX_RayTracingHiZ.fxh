/*=============================================================================

EchelonFX | Ray-Tracing Hi-Z Bus

Six-level minimum-depth pyramid resources used only by Ambient Occlusion.

=============================================================================*/

#pragma once
#include "EchelonFX_RayTracing.fxh"

// Hi-Z min-depth pyramid: six R16F levels at halving resolutions, each
// storing the minimum linearized depth over its 2^k block. Built by the
// Ambient Occlusion technique's six reduction passes (the separate-texture
// form follows the reference: ReShade's GenerateMipMaps uses box-average,
// not the min-reduction the conservative-leap traversal needs).
texture2D EchelonFX_HiZMip0 < pooled = false; > { Width = BUFFER_WIDTH;      Height = BUFFER_HEIGHT;      Format = R16F; };
texture2D EchelonFX_HiZMip1 < pooled = false; > { Width = BUFFER_WIDTH / 2;  Height = BUFFER_HEIGHT / 2;  Format = R16F; };
texture2D EchelonFX_HiZMip2 < pooled = false; > { Width = BUFFER_WIDTH / 4;  Height = BUFFER_HEIGHT / 4;  Format = R16F; };
texture2D EchelonFX_HiZMip3 < pooled = false; > { Width = BUFFER_WIDTH / 8;  Height = BUFFER_HEIGHT / 8;  Format = R16F; };
texture2D EchelonFX_HiZMip4 < pooled = false; > { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = R16F; };
texture2D EchelonFX_HiZMip5 < pooled = false; > { Width = BUFFER_WIDTH / 32; Height = BUFFER_HEIGHT / 32; Format = R16F; };
sampler2D EFX_RT_HiZMip0Point { Texture = EchelonFX_HiZMip0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip1Point { Texture = EchelonFX_HiZMip1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip2Point { Texture = EchelonFX_HiZMip2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip3Point { Texture = EchelonFX_HiZMip3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip4Point { Texture = EchelonFX_HiZMip4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip5Point { Texture = EchelonFX_HiZMip5; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
