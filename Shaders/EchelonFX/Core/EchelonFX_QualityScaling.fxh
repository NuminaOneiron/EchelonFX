/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Quality Scaling

Shared quality-tier spatial scale used by effects whose implementation scales sampling radius with Performance, Balanced, Quality or Ultra.

=============================================================================*/
#pragma once

float EFX_QualityScale(int quality)
{
    // Common scale for sample radii, not a resource allocation/resolution control.
    return (quality == 0) ? 0.75  // Performance
         : (quality == 2) ? 1.25  // Quality
         : (quality == 3) ? 1.50  // Ultra
         : 1.0;                   // Balanced
}

