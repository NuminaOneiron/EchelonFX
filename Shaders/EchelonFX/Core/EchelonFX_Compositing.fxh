/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Compositing

Shared presence-to-region and film-grain scope resolution for effects that compose an optional local contribution.

=============================================================================*/
#pragma once

// Suite-wide composite scoping: resolves the (opacity, region, grainPresence)
// trio every EchelonFX composite feeds to EFX_CompositeMasked / the shared
// film-grain delta from the effect's own presence factor. The rule, stated
// once here and applied identically everywhere:
//  - The user's blend opacity applies AS-IS. The raw layer already carries
//    the effect's own content fade, so folding the presence into the opacity
//    as well doubles it wherever the composite gates by the same presence
//    (the squared-presence defect) and re-touches pixels the content already
//    faded. DoF documents a deliberate exception (its opacity carries the
//    OverrideBlend presence scoping by design).
//  - The presence scopes the composite REGION under the artistic blend modes
//    only: with the stages idle the raw layer equals the source, which an
//    artistic mode would otherwise blend with itself (Add doubles the frame,
//    Difference blacks it). Under Normal the raw layer IS the source wherever
//    nothing contributes, so no scoping is needed.
//  - The grain presence pre-scales the grain delta under Normal only: the
//    region term already carries the presence under the artistic modes, so
//    pre-scaling the delta there as well would fade the grain quadratically
//    at partial coverage (the presence-squared grain defect).
// Consumers that gate additional local work on the grain path (the lazy
// synthesis skips) keep their own presence > 0 guards; passing 0 here makes
// both outputs provably neutral (region untouched under Normal, 0 region
// under artistic; a zero grain presence mutes the delta entirely).
void EFX_CompositeScoping(int blendMode, float opacity, float region, float presence,
                          out float outOpacity, out float outRegion, out float grainPresence)
{
    presence = saturate(presence);
    outOpacity = opacity;
    outRegion = (blendMode != 0) ? region * presence : region;
    grainPresence = (blendMode != 0) ? 1.0 : presence;
}

