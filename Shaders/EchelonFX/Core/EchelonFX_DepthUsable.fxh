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

EchelonFX | Depth Usability

Lightweight local/framework depth-presence resolver used by Depth of Field,
À-Trous Denoiser and Temporal Stabilization. The framework variation verdict
itself remains centralized in EchelonFX_Kernel.fxh.

===============================================================================*/

#pragma once
#include "EchelonFX_Kernel.fxh"

// The bool-only verdict is distinct from EFX_DepthState because these sites
// intentionally fetch only control texel 1 rather than resolving the full
// depth range. When the framework runs, its variation scan is authoritative.
// Without the framework, the local bufready_depth source remains the 4.x
// fallback; modern ReShade may silently drop that source, so no local-only
// availability check may replace this combined rule.
bool EFX_Kernel_DepthUsable(bool localDepthReady, bool frameworkActive, float4 texel1)
{
    return (frameworkActive || localDepthReady) && EFX_Kernel_DepthValid(texel1, frameworkActive);
}
