/*
 * shim_dxbc_dxil.cpp -- Linux fallback for the DXBC and DXIL backends.
 *
 * The real DXBC backend (effect_codegen_dxbc.cpp) calls D3DCompile from
 * d3dcompiler_47.dll and the real DXIL backend (effect_codegen_dxil.cpp)
 * requires dxcompiler.dll, both of which only exist on Windows.
 *
 * On Linux (and on Windows machines without the DirectXShaderCompiler
 * installed), this shim routes DXBC/DXIL requests to the HLSL code generator
 * instead. That still performs the complete ReShade FX -> HLSL translation
 * with shader-model-specific constraints, so it is a full syntax and semantic
 * validation, but it does NOT produce real D3D bytecode. build.sh records
 * this in reshadefx.build.json so the harness can report the difference
 * honestly.
 */

#include "effect_codegen.hpp"

namespace reshadefx {
	codegen *create_codegen_dxbc(unsigned int shader_model, bool debug_info, bool uniforms_to_spec_constants, int, bool)
	{
		return create_codegen_hlsl(shader_model, debug_info, uniforms_to_spec_constants);
	}

	codegen *create_codegen_dxil(unsigned int shader_model, bool debug_info, bool uniforms_to_spec_constants, int)
	{
		return create_codegen_hlsl(shader_model, debug_info, uniforms_to_spec_constants);
	}
}
