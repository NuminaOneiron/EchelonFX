/*
 * harness_fxc.cpp -- ReShade FX command line compiler, harness build.
 *
 * Based on tools/fxc.cpp from crosire/reshade (BSD-3-Clause, (C) 2014 Patrick
 * Mours), vendored at vendor/tools/fxc.cpp.upstream. Extended for the shader
 * test harness with:
 *
 *   1. Faithful ReShade runtime emulation defines (source/runtime.cpp), with
 *      every value controllable from the command line so the harness can run
 *      renderer / color-space / version scenario matrices.
 *   2. Command line -D definitions behave exactly like user preprocessor
 *      definitions in the real runtime (applied after the built-ins, and
 *      cannot override them, since macro definition is first-wins in the
 *      ReShade preprocessor). All built-in runtime defines are therefore
 *      controllable through dedicated command line flags instead.
 *   3. A --validate mode that assembles every entry point in the module
 *      (required for SPIR-V / DXBC backends which only assemble per entry
 *      point) without needing an output file, giving a pure pass/fail exit.
 *   4. Exit codes: 0 = success, 1 = usage error, 2 = preprocessing or
 *      compilation error. Diagnostics use the "file(line,col): error: msg"
 *      format on stderr and/or the -Fe file and are machine-parseable.
 *   5. Non-fatal parser diagnostics are never dropped: reshadefx records some
 *      pass-validation issues (e.g. X3020 feedback loops) and conversion
 *      warnings (X3206) as messages that do NOT fail parser::parse(). The
 *      real ReShade runtime still surfaces those under "Successfully
 *      compiled ... with warnings" and they change runtime behavior, so
 *      this tool prints them on every path (stderr and -Fe) and exits 2
 *      whenever any recorded diagnostic is error-severity.
 */

#include "effect_parser.hpp"
#include "effect_codegen.hpp"
#include "effect_preprocessor.hpp"
#include "version.h"
#include <cstring>
#include <fstream>
#include <regex>
#include <iostream>
#include <string>
#include <vector>
#include <chrono>
#include <iomanip>

static void print_usage(const char *path)
{
        std::printf(R"(usage: %s [options] <filename>

Options:
  -h, --help                Print this help.
  --version                 Print ReShade version.

  -D <id>=<text>            Define a preprocessor macro (cannot override built-in runtime defines; use the runtime emulation options below for those).
  -I <path>                 Add directory to include search path.
  -P <path>                 Pre-process to file. If <path> is "-", then result is written to standard output instead.

  -E <name>                 Optional entry point name to assemble code for that specific entry point.
  -Od                       Disable optimization.
  -O{0,1,2,3}               Optimization level (only applies to DXBC code generation).
  -Zi                       Enable debug information.

  -Fo <path>                Output file for generated code.
  -Fc <path>                Output file for disassembled code.
  -Fe <path>                Output file for warnings and errors.

  --dxbc                    Generate DXBC code.
  --dxil                    Generate DXIL code (D3D12; real backend only on Windows with DXC installed).
  --hlsl                    Generate HLSL code (default).
  --glsl                    Generate GLSL code.
  --spirv                   Generate SPIR-V code.
  --shader-model <value>    HLSL shader model version. Can be 30, 40, 41, 50, 60, 61, 62, 65, 66 (default 50).

  --width <value>           Value of the 'BUFFER_WIDTH' preprocessor macro.
  --height <value>          Value of the 'BUFFER_HEIGHT' preprocessor macro.
  --spec-constants          Convert uniform variables to specialization constants.
  --invert-y                Insert code to invert the Y component of the output position in vertex shaders (only applies to GLSL/SPIR-V code generation).
  --vulkan-semantics        Generate GLSL/SPIR-V code under Vulkan semantics, instead of OpenGL semantics.

Runtime emulation options (defaults emulate a ReShade 6.5 runtime on D3D11):
  --reshade-version <v>     Value of __RESHADE__ (e.g. 60500). Default: 60500.
  --renderer <hex>          Value of __RENDERER__ (0x9000 D3D9, 0xa000 D3D10, 0xb000 D3D11, 0xc000 D3D12, 0x10000|ver OpenGL, 0x20000|ver Vulkan). Default: 0xb000.
  --vendor <hex>            Value of __VENDOR__ (0x10DE NVIDIA, 0x1002/0x1022 AMD, 0x8086 Intel, 0x1414 Microsoft). Default: 0.
  --device <hex>            Value of __DEVICE__. Default: 0.
  --application <hex>       Value of __APPLICATION__. Default: 0.
  --color-space <n>         Value of BUFFER_COLOR_SPACE (0 unknown, 1 sRGB, 2 scRGB, 3 HDR10 PQ, 4 HDR10 HLG). Default: 1.
  --color-format <n>        Value of BUFFER_COLOR_FORMAT (api::format value). Default: 2 (r32g32b32a32_float).
  --color-bit-depth <n>     Value of BUFFER_COLOR_BIT_DEPTH. Default: 8.
  --performance-mode        Set __RESHADE_PERFORMANCE_MODE__ to 1 (default 0).
  --permutation <n>         Set __RESHADE_PERMUTATION__ (default 0).

  --validate                Validate only: assemble all entry points, do not write any code output. Exits 0 on success.
  --profile-entry-points <path> Write per-entry-point timing JSON.
        )", path);
}

struct entry_point_profile_record
{
        std::string name;
        std::string stage;
        double assembly_wall_ms = 0.0;
        reshadefx::assembly_profile backend;
        bool succeeded = false;
};

static std::string json_escape(const std::string &value)
{
        std::string escaped;
        escaped.reserve(value.size() + 8);
        for (unsigned char ch : value)
        {
                switch (ch)
                {
                case '"': escaped += "\\\""; break;
                case '\\': escaped += "\\\\"; break;
                case '\n': escaped += "\\n"; break;
                case '\r': escaped += "\\r"; break;
                case '\t': escaped += "\\t"; break;
                default:
                        if (ch < 0x20)
                        {
                                const char hex[] = "0123456789abcdef";
                                escaped += "\\u00";
                                escaped += hex[(ch >> 4) & 0x0f];
                                escaped += hex[ch & 0x0f];
                        }
                        else escaped += static_cast<char>(ch);
                        break;
                }
        }
        return escaped;
}

static const char *shader_stage_name(reshadefx::shader_type stage)
{
        switch (stage)
        {
        case reshadefx::shader_type::vertex: return "vertex";
        case reshadefx::shader_type::pixel: return "pixel";
        case reshadefx::shader_type::compute: return "compute";
        default: return "unknown";
        }
}

static bool write_entry_point_profile(const char *path, const std::vector<entry_point_profile_record> &records)
{
        if (path == nullptr)
                return true;
        std::ofstream out(path, std::ios::binary);
        if (!out)
                return false;
        out << "{\n  \"schemaVersion\": 1,\n  \"entries\": [";
        for (std::size_t i = 0; i < records.size(); ++i)
        {
                const auto &record = records[i];
                out << (i == 0 ? "\n" : ",\n")
                    << "    {"
                    << "\"name\": \"" << json_escape(record.name) << "\", "
                    << "\"stage\": \"" << record.stage << "\", "
                    << "\"assemblyWallMs\": " << std::fixed << std::setprecision(3) << record.assembly_wall_ms << ", "
                    << "\"d3dCompileMs\": " << record.backend.backend_compile_ms << ", "
                    << "\"d3dDisassembleMs\": " << record.backend.backend_disassemble_ms << ", "
                    << "\"hlslBytes\": " << record.backend.generated_source_bytes << ", "
                    << "\"bytecodeBytes\": " << record.backend.bytecode_bytes << ", "
                    << "\"backendTimingAvailable\": " << (record.backend.backend_timing_available ? "true" : "false") << ", "
                    << "\"succeeded\": " << (record.succeeded ? "true" : "false")
                    << "}";
        }
        if (!records.empty()) out << "\n";
        out << "  ]\n}\n";
        return static_cast<bool>(out);
}

static bool parse_number(const char *text, unsigned int &value, bool hex_ok)
{
        if (text == nullptr)
                return false;
        char *end = nullptr;
        value = static_cast<unsigned int>(std::strtoul(text, &end, hex_ok ? 0 : 10));
        return end != nullptr && *end == '\0';
}

int main(int argc, char *argv[])
{
        const char *source_file = nullptr;
        const char *preprocess_file = nullptr;
        const char *error_file = nullptr;
        const char *output_file = nullptr;
        const char *assembly_file = nullptr;
        const char *entry_point_name = nullptr;
        const char *buffer_width = "800";
        const char *buffer_height = "600";
        bool generate_dxbc = false;
        bool generate_dxil = false;
        bool generate_hlsl = false;
        bool generate_glsl = false;
        bool generate_spirv = false;
        bool debug_info = false;
        bool invert_y_axis = false;
        bool spec_constants = false;
        bool vulkan_semantics = false;
        bool validate_only = false;
        const char *dump_textures_file = nullptr;
        const char *entry_point_profile_file = nullptr;
        unsigned int shader_model = 50;
        unsigned int optimization_level = 1;

        // Runtime emulation values (defaults = ReShade 6.5 on D3D11, sRGB back buffer)
        unsigned int reshade_version = VERSION_MAJOR * 10000 + VERSION_MINOR * 100 + VERSION_REVISION;
        unsigned int renderer_id = 0xb000;
        unsigned int vendor_id = 0;
        unsigned int device_id = 0;
        unsigned int application_id = 0;
        unsigned int color_space = 1;
        unsigned int color_format = 2;
        unsigned int color_bit_depth = 8;
        unsigned int performance_mode = 0;
        unsigned int permutation = 0;

        reshadefx::preprocessor pp;
        std::vector<std::pair<std::string, std::string>> command_line_defines;

        // Parse command-line arguments
        for (int i = 1; i < argc; ++i)
        {
                if (const char *arg = argv[i]; arg[0] == '-')
                {
                        if (0 == std::strcmp(arg, "-h") || 0 == std::strcmp(arg, "--help"))
                        {
                                print_usage(argv[0]);
                                return 0;
                        }
                        if (0 == std::strcmp(arg, "--version"))
                        {
                                std::cout << VERSION_STRING_PRODUCT << std::endl;
                                return 0;
                        }

                        if (0 == std::strcmp(arg, "-D"))
                        {
                                const char *name = argv[++i];
                                const char *value = std::strchr(name, '=');
                                command_line_defines.emplace_back(value ? std::string(name, value - name) : std::string(name), value ? value + 1 : "1");
                                continue;
                        }

                        if (0 == std::strcmp(arg, "-I"))
                        {
                                pp.add_include_path(argv[++i]);
                                continue;
                        }

                        if (0 == std::strcmp(arg, "-Zi"))
                                debug_info = true;
                        else if (0 == std::strcmp(arg, "-Od"))
                                optimization_level = static_cast<unsigned int>(-1);
                        else if (0 == std::strcmp(arg, "-O0"))
                                optimization_level = 0;
                        else if (0 == std::strcmp(arg, "-O1"))
                                optimization_level = 1;
                        else if (0 == std::strcmp(arg, "-O2"))
                                optimization_level = 2;
                        else if (0 == std::strcmp(arg, "-O3"))
                                optimization_level = 3;
                        else if (0 == std::strcmp(arg, "--dxbc"))
                                generate_dxbc = true;
                        else if (0 == std::strcmp(arg, "--dxil"))
                                generate_dxil = true;
                        else if (0 == std::strcmp(arg, "--hlsl"))
                                generate_hlsl = true;
                        else if (0 == std::strcmp(arg, "--glsl"))
                                generate_glsl = true;
                        else if (0 == std::strcmp(arg, "--spirv"))
                                generate_spirv = true;
                        else if (0 == std::strcmp(arg, "--invert-y"))
                                invert_y_axis = true;
                        else if (0 == std::strcmp(arg, "--spec-constants"))
                                spec_constants = true;
                        else if (0 == std::strcmp(arg, "--vulkan-semantics"))
                                vulkan_semantics = true;
                        else if (0 == std::strcmp(arg, "--validate"))
                                validate_only = true;
                        else if (0 == std::strcmp(arg, "--dump-textures"))
                                dump_textures_file = argv[++i];
                        else if (0 == std::strcmp(arg, "--profile-entry-points"))
                                entry_point_profile_file = argv[++i];
                        else if (0 == std::strcmp(arg, "--performance-mode"))
                                performance_mode = 1;

                        if (i + 1 >= argc)
                                continue;
                        else if (0 == std::strcmp(arg, "-P"))
                                preprocess_file = argv[++i];
                        else if (0 == std::strcmp(arg, "-E"))
                                entry_point_name = argv[++i];
                        else if (0 == std::strcmp(arg, "-Fe"))
                                error_file = argv[++i];
                        else if (0 == std::strcmp(arg, "-Fo"))
                                output_file = argv[++i];
                        else if (0 == std::strcmp(arg, "-Fc"))
                                assembly_file = argv[++i];
                        else if (0 == std::strcmp(arg, "--shader-model"))
                                shader_model = static_cast<unsigned int>(std::strtoul(argv[++i], nullptr, 10));
                        else if (0 == std::strcmp(arg, "--width"))
                                buffer_width = argv[++i];
                        else if (0 == std::strcmp(arg, "--height"))
                                buffer_height = argv[++i];
                        else if (0 == std::strcmp(arg, "--reshade-version"))
                                parse_number(argv[++i], reshade_version, false);
                        else if (0 == std::strcmp(arg, "--renderer"))
                                parse_number(argv[++i], renderer_id, true);
                        else if (0 == std::strcmp(arg, "--vendor"))
                                parse_number(argv[++i], vendor_id, true);
                        else if (0 == std::strcmp(arg, "--device"))
                                parse_number(argv[++i], device_id, true);
                        else if (0 == std::strcmp(arg, "--application"))
                                parse_number(argv[++i], application_id, true);
                        else if (0 == std::strcmp(arg, "--color-space"))
                                parse_number(argv[++i], color_space, false);
                        else if (0 == std::strcmp(arg, "--color-format"))
                                parse_number(argv[++i], color_format, false);
                        else if (0 == std::strcmp(arg, "--color-bit-depth"))
                                parse_number(argv[++i], color_bit_depth, false);
                        else if (0 == std::strcmp(arg, "--permutation"))
                                parse_number(argv[++i], permutation, false);
                }
                else
                {
                        if (source_file != nullptr)
                        {
                                std::cerr << "error: more than one input file specified" << std::endl;
                                return 1;
                        }

                        source_file = arg;
                }
        }

        // Try to infer backend from output file extension when not specified
        if (!generate_dxbc && !generate_dxil && !generate_hlsl && !generate_glsl && !generate_spirv)
        {
                if (output_file != nullptr)
                {
                        const char *ext = std::strrchr(output_file, '.');
                        if (ext == nullptr || 0 == std::strcmp(ext, ".cso") || 0 == std::strcmp(ext, ".bin"))
                                generate_dxbc = true;
                        else if (0 == std::strcmp(ext, ".spv"))
                                generate_spirv = true;
                        else if (0 == std::strcmp(ext, ".hlsl"))
                                generate_hlsl = true;
                        else if (0 == std::strcmp(ext, ".glsl"))
                                generate_glsl = true;
                }
                else
                {
                        generate_hlsl = true;
                }
        }

        if (source_file == nullptr || (generate_glsl && (generate_dxbc || generate_hlsl || generate_dxil)) || (generate_dxbc && entry_point_name == nullptr && output_file != nullptr) || (output_file == nullptr && !generate_hlsl && !generate_glsl && !validate_only))
        {
                print_usage(argv[0]);
                return 1;
        }

        // Inject the same macro definitions the ReShade runtime injects into every effect
        // (see source/runtime.cpp in crosire/reshade), in the same order. Command line
        // definitions are applied afterwards and therefore take precedence, which mirrors
        // the runtime, where user preprocessor definitions are appended last.
        pp.add_macro_definition("__RESHADE__", std::to_string(reshade_version));
        pp.add_macro_definition("__RESHADE_PERMUTATION__", std::to_string(permutation));
        pp.add_macro_definition("__RESHADE_PERFORMANCE_MODE__", std::to_string(performance_mode));
        pp.add_macro_definition("__VENDOR__", std::to_string(vendor_id));
        pp.add_macro_definition("__DEVICE__", std::to_string(device_id));
        pp.add_macro_definition("__RENDERER__", std::to_string(renderer_id));
        pp.add_macro_definition("__APPLICATION__", std::to_string(application_id));
        pp.add_macro_definition("BUFFER_WIDTH", buffer_width);
        pp.add_macro_definition("BUFFER_HEIGHT", buffer_height);
        pp.add_macro_definition("BUFFER_RCP_WIDTH", "(1.0 / BUFFER_WIDTH)");
        pp.add_macro_definition("BUFFER_RCP_HEIGHT", "(1.0 / BUFFER_HEIGHT)");
        pp.add_macro_definition("BUFFER_COLOR_SPACE", std::to_string(color_space));
        pp.add_macro_definition("BUFFER_COLOR_FORMAT", std::to_string(color_format));
        pp.add_macro_definition("BUFFER_COLOR_BIT_DEPTH", std::to_string(color_bit_depth));

        for (const auto &definition : command_line_defines)
                pp.add_macro_definition(definition.first, definition.second);

        // Add some conversion macros for compatibility with older versions of ReShade
        // (injected last by the real runtime as well)
        pp.append_string(
                "#define tex2Doffset(s, coords, offset) tex2D(s, coords, offset)\n"
                "#define tex2Dlodoffset(s, coords, offset) tex2Dlod(s, coords, offset)\n"
                "#define tex2Dgather(s, t, c) tex2Dgather##c(s, t)\n"
                "#define tex2Dgatheroffset(s, t, o, c) tex2Dgather##c(s, t, o)\n"
                "#define tex2Dgather0 tex2DgatherR\n"
                "#define tex2Dgather1 tex2DgatherG\n"
                "#define tex2Dgather2 tex2DgatherB\n"
                "#define tex2Dgather3 tex2DgatherA\n");

        if (!pp.append_file(source_file))
        {
                if (error_file == nullptr)
                        std::cerr << pp.errors() << std::endl;
                else
                        std::ofstream(error_file) << pp.errors();
                return 2;
        }

        if (preprocess_file != nullptr)
        {
                if (0 == std::strcmp(preprocess_file, "-"))
                        std::cout << pp.output() << std::endl;
                else
                        std::ofstream(preprocess_file) << pp.output();
                return 0;
        }

        std::unique_ptr<reshadefx::codegen> backend;
        if (generate_dxbc)
                backend.reset(reshadefx::create_codegen_dxbc(shader_model, debug_info, spec_constants,
                                static_cast<int>(optimization_level), assembly_file != nullptr && entry_point_name != nullptr));
        else if (generate_dxil)
                backend.reset(reshadefx::create_codegen_dxil(shader_model, debug_info, spec_constants, static_cast<int>(optimization_level)));
        else if (generate_hlsl)
                backend.reset(reshadefx::create_codegen_hlsl(shader_model, debug_info, spec_constants));
        else if (generate_glsl)
                backend.reset(reshadefx::create_codegen_glsl(vulkan_semantics, debug_info, spec_constants, false, invert_y_axis));
        else if (generate_spirv)
                backend.reset(reshadefx::create_codegen_spirv(vulkan_semantics, debug_info, spec_constants, false, invert_y_axis));
        else
                return 1;

        reshadefx::parser parser;
        const bool parse_ok = parser.parse(pp.output(), backend.get());

        // Texture registry dump: the parsed module is the authoritative source
        // for resolved texture descriptions (const-folded dimensions, scope-
        // mangled unique names, semantic, format enum, levels, annotations).
        // Consumed by `harness check-collisions` to simulate the runtime's
        // cross-effect texture merging. Dumped whenever parsing succeeded,
        // independent of recorded (non-fatal) diagnostics.
        if (dump_textures_file != nullptr && parse_ok)
        {
                std::ofstream dump(dump_textures_file, std::ios::binary);
                for (const auto &tex : backend->module().textures)
                {
                        const char *source = "";
                        int pooled = 0;
                        for (const auto &ann : tex.annotations)
                        {
                                if (ann.name == "source")
                                        source = ann.value.string_data.c_str();
                                else if (ann.name == "pooled" && ann.type.is_integral())
                                        pooled = ann.value.as_int[0] != 0 ? 1 : 0;
                        }
                        dump << "TEX\t" << tex.unique_name << '\t' << tex.name << '\t' << tex.semantic << '\t'
                             << tex.width << '\t' << tex.height << '\t' << static_cast<unsigned>(tex.depth) << '\t'
                             << static_cast<unsigned>(tex.levels) << '\t' << static_cast<unsigned>(tex.format) << '\t'
                             << pooled << '\t' << source << '\n';
                }
        }

        // The parser records non-fatal diagnostics (X3020 pass feedback
        // loops, X3206 implicit conversions, ...) in parser::errors() without
        // failing parse(). The real runtime still prints them and they
        // represent real defects, so always emit them and honor error
        // severity in the exit code.
        const std::string all_diagnostics = std::string(pp.errors()) + std::string(parser.errors());
        // Every diagnostic line is "file(line,col): error Xnnnn: msg" or
        // "file(line,col): warning Xnnnn: msg"; the file part itself never
        // contains "): error ".
        const bool has_recorded_error = all_diagnostics.find("): error ") != std::string::npos;

        if (!parse_ok || has_recorded_error)
        {
                if (error_file == nullptr)
                        std::cerr << all_diagnostics << std::endl;
                else
                        std::ofstream(error_file) << all_diagnostics;
                return 2;
        }

        if (!all_diagnostics.empty())
        {
                // Warnings only: surface them, but keep a zero exit code.
                if (error_file == nullptr)
                        std::cerr << all_diagnostics << std::endl;
                else
                        std::ofstream(error_file) << all_diagnostics;
        }

        // Resolve a user-supplied entry point name (e.g. 'AccumPS') to the
        // module's mangled unique name. The parser/codegen builds entry-point
        // unique names as <prefix><scope><name> where prefix is 'F' (SM4+
        // graphics) or 'E' (SM3/compute), the scope is often "__", and compute
        // entry points append "_<x>_<y>_<z>" thread counts — so a plain source
        // name would otherwise never match find_function() and -E would always
        // fail with an empty error.
        if (entry_point_name != nullptr)
        {
                const auto &entry_points = backend->module().entry_points;
                const std::string wanted = entry_point_name;
                auto strip = [&wanted](const std::string &unique) -> bool {
                        if (unique.size() < 2)
                                return unique == wanted;
                        std::string s = unique.substr(1); // strip the F/E prefix
                        // Strip a trailing compute thread-group suffix "_<x>_<y>_<z>"
                        // (only when the last three underscore-separated groups are all digits).
                        static const std::regex compute_suffix(R"(_(\d+)_(\d+)_(\d+)$)");
                        std::smatch m;
                        if (std::regex_search(s, m, compute_suffix))
                                s.resize(m.position(0));
                        while (!s.empty() && (s.front() == '_' || s.front() == ':'))
                                s.erase(s.begin());
                        return s == wanted;
                };
                const std::string *resolved = nullptr;
                bool ambiguous = false;
                for (const auto &ep : entry_points)
                {
                        if (ep.first == wanted || strip(ep.first))
                        {
                                if (resolved != nullptr && resolved->c_str() != std::string_view(ep.first))
                                        ambiguous = true;
                                resolved = &ep.first;
                        }
                }
                if (resolved != nullptr && !ambiguous)
                        entry_point_name = resolved->c_str();
                else
                {
                        std::cerr << (ambiguous ? "error: entry point name '" : "error: entry point '") << entry_point_name << (ambiguous ? "' is ambiguous:" : "' not found. Available entry points:") << std::endl;
                        for (const auto &ep : entry_points)
                                std::cerr << "  " << ep.first << std::endl;
                        return 1;
                }
        }

        std::basic_string<char> code, assembly;
        std::vector<entry_point_profile_record> entry_point_profiles;
        auto assemble_profiled = [&](const std::string &name, reshadefx::shader_type stage,
                                     std::string &binary, std::string &assembly_text, std::string &errors) -> bool {
                const auto begin = std::chrono::steady_clock::now();
                const bool succeeded = backend->assemble_code_for_entry_point(name, binary, assembly_text, errors);
                const double wall_ms = std::chrono::duration<double, std::milli>(
                        std::chrono::steady_clock::now() - begin).count();
                entry_point_profiles.push_back({ name, shader_stage_name(stage), wall_ms,
                                                 backend->last_assembly_profile(), succeeded });
                return succeeded;
        };
        auto save_entry_point_profile = [&]() {
                if (!write_entry_point_profile(entry_point_profile_file, entry_point_profiles))
                        std::cerr << "warning: could not write entry-point profile JSON to "
                                  << entry_point_profile_file << std::endl;
        };

        if (entry_point_name != nullptr)
        {
                std::basic_string<char> errors;
                reshadefx::shader_type stage = reshadefx::shader_type::pixel;
                for (const auto &entry_point : backend->module().entry_points)
                        if (entry_point.first == entry_point_name) { stage = entry_point.second; break; }

                if (!assemble_profiled(entry_point_name, stage, code, assembly, errors))
                {
                        save_entry_point_profile();
                        if (error_file == nullptr)
                                std::cerr << pp.errors() << parser.errors() << errors << std::endl;
                        else
                                std::ofstream(error_file) << pp.errors() << parser.errors() << errors;
                        return 2;
                }
        }
        else if (generate_spirv || generate_dxbc || generate_dxil)
        {
                // Assemble each entry point independently and record its stage.
                // This exposes an expensive pixel shader instead of hiding it in
                // the effect's aggregate compiler duration.
                bool all_ok = true;
                std::basic_string<char> all_errors;
                for (const auto &entry_point : backend->module().entry_points)
                {
                        std::basic_string<char> entry_code, entry_assembly, entry_errors;
                        if (!assemble_profiled(entry_point.first, entry_point.second,
                                               entry_code, entry_assembly, entry_errors))
                        {
                                all_errors += entry_errors;
                                all_ok = false;
                        }
                }

                if (!all_ok)
                {
                        save_entry_point_profile();
                        if (error_file == nullptr)
                                std::cerr << pp.errors() << parser.errors() << all_errors << std::endl;
                        else
                                std::ofstream(error_file) << pp.errors() << parser.errors() << all_errors;
                        return 2;
                }

                if (output_file != nullptr)
                {
                        save_entry_point_profile();
                        std::cerr << "error: more than one entry point in module, specify one with -E to write output code" << std::endl;
                        return 1;
                }
        }
        else
        {
                code = backend->finalize_code();
        }

        save_entry_point_profile();
        if (validate_only)
                return 0;

        if (output_file != nullptr)
        {
                std::ofstream(output_file, std::ios::binary).write(code.data(), code.size());
        }
        else
        {
                std::cout.write(code.data(), code.size()).flush();
        }

        if (assembly_file != nullptr)
        {
                std::ofstream(assembly_file, std::ios::binary).write(assembly.data(), assembly.size());
        }

        return 0;
}
