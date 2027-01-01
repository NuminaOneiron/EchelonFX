// ============================================================================
// Header-harness fixture: FXShaders core library — FXShaders/API.fxh,
// FXShaders/Canvas.fxh, FXShaders/Digits.fxh, FXShaders/KeyCodes.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the four core library
// headers of the FXShaders/FXShaders/ include directory that no in-tree
// effect file includes (the sibling Common/Transform/Math/Tonemap/...
// headers are consumed by shipping effects; these four are not). This is
// harness instrumentation, not a shipping shader.
//
// Environment: the four headers are independent of each other and only need
// the ReShade.fxh runtime macros. Digits.fxh declares its own font atlas
// (DigitMapTex, source DigitMap.png, shipped in Textures/FXShaders/) and its
// own sampler, so the includer only calls its render helpers. KeyCodes.fxh is
// a pure virtual-key macro table; it is exercised the way real consumers use
// it — as key codes for a source="key" uniform and as constants folded into
// shader math. API.fxh is exercised through its FXSHADERS_API_IS() query,
// which the compile matrix (D3D9/10/11/12, OpenGL, Vulkan targets) evaluates
// in different branches per renderer.
// ============================================================================

#include "ReShade.fxh"
#include "FXShaders/FXShaders/API.fxh"
#include "FXShaders/FXShaders/Canvas.fxh"
#include "FXShaders/FXShaders/Digits.fxh"
#include "FXShaders/FXShaders/KeyCodes.fxh"

// KeyCodes.fxh usage pattern: virtual-key codes as key-binding initializers.
uniform bool __harness_ToggleKey <
        source = "key";
        keycode = VK_END;
        toggle = true;
        mode = "toggle";
> = false;

float4 PS_Harness_FXShaders_Core(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float4 color = tex2D(ReShade::BackBuffer, texcoord);

        // Canvas.fxh: rectangle construction, filled-rect drawing and collision.
        float4 rect = FXShaders::ConvertToRect(texcoord, float2(0.25, 0.25));
        FXShaders::FillRect(color, vpos.xy, rect, float4(0.5, 0.5, 0.5, 1.0));
        bool hit = FXShaders::AABBCollision(rect, float4(0.0, 0.0, 1.0, 1.0));

        // Digits.fxh: atlas fetch, single-glyph rendering and both integer modes
        // (zero-filled and leading-zero skipping) at two scales, using the
        // published glyph constants from the header's digit enum.
        FXShaders::RenderInteger(color, vpos.xy, 42, 4, true, 1, int2(8, 8), float4(1.0, 1.0, 1.0, 1.0));
        FXShaders::RenderInteger(color, vpos.xy, 7, 3, false, 2, int2(8, 20), float4(0.0, 1.0, 0.0, 1.0));
        FXShaders::RenderDigit(color, vpos.xy, FXShaders::Digit_UpperA, 1, int2(8, 40), float4(1.0, 1.0, 0.0, 1.0));
        float digitPixel = FXShaders::GetDigitPixel(FXShaders::Digit_Zero, int2(1, 1));

        // KeyCodes.fxh: representative virtual-key codes from the macro table.
        const float keys = float(VK_ESCAPE + VK_RETURN + VK_SHIFT + VK_CONTROL +
                VK_SPACE + VK_PRIOR + VK_END + VK_HOME +
                VK_LEFT + VK_UP + VK_RIGHT + VK_DOWN + VK_F5) * (1.0 / 8192.0);

        // API.fxh: renderer queries; the compile matrix exercises every branch
        // across its D3D9/10/11/12, OpenGL and Vulkan targets.
#if FXSHADERS_API_IS(FXSHADERS_API_D3D11)
        const float api = 0.25;
#elif FXSHADERS_API_IS(FXSHADERS_API_D3D12)
        const float api = 0.50;
#elif FXSHADERS_API_IS(FXSHADERS_API_OPENGL)
        const float api = 0.75;
#elif FXSHADERS_API_IS(FXSHADERS_API_VULKAN)
        const float api = 1.00;
#else
        const float api = 0.00;
#endif

        // Fold everything exercised into one deterministic output.
        color.rgb *= hit ? 1.0 : 0.999;
        color.rgb += keys * 0.001 + api * 0.001 + digitPixel * 0.001;
        return color;
}

technique __harness_FXShaders_Core
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_FXShaders_Core;
        }
}
