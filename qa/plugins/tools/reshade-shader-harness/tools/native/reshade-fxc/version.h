#pragma once

// Harness build of the ReShade FX command line compiler.
//
// The vendored compiler sources are byte-identical to the crosire/reshade
// v6.8.0 release tag (see vendor/README.md and vendor/upstream.json). The
// reported version and the injected __RESHADE__ macro (60800) match the real
// ReShade 6.8.0 runtime that shader trees are verified against.
#define VERSION_STRING_PRODUCT "ReShade FX Compiler (Harness Build) 6.8.0"
#define VERSION_MAJOR 6
#define VERSION_MINOR 8
#define VERSION_REVISION 0
