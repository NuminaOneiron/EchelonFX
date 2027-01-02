/**
 * EchelonFX architecture report.
 *
 * Uses the Harness FX parser for source declarations and the latest native
 * compiler report for per-effect timings and preprocessed byte counts. This
 * is a read-only analysis of the EchelonFX tree; generated reports are placed
 * under qa/plugins/tools/reshade-shader-harness/reports/latest and are uploaded by the deep-validation job.
 */
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { parseFile } from "../tools/harness/src/fxlang.ts";
import type { FxModule } from "../tools/harness/src/types.ts";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const CODEBASE_ROOT = path.resolve(SCRIPT_DIR, "../../../../../");
const SHADERS_ROOT = path.join(CODEBASE_ROOT, "Shaders");
const EFFECT_ROOT = path.join(SHADERS_ROOT, "EchelonFX");
const HARNESS_ROOT = path.resolve(SCRIPT_DIR, "..");
const REPORT_ROOT = path.join(HARNESS_ROOT, "reports", "latest");
const COMPILER_REPORT = path.join(REPORT_ROOT, "EchelonFX.json");

function walkFiles(root: string): string[] {
  if (!fs.existsSync(root)) return [];
  const out: string[] = [];
  for (const entry of fs.readdirSync(root, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(root, entry.name);
    if (entry.isDirectory()) out.push(...walkFiles(full));
    else if (entry.isFile()) out.push(full);
  }
  return out.sort();
}

function rel(file: string): string {
  return path.relative(CODEBASE_ROOT, file).split(path.sep).join("/");
}

function fmt(value: number | null | undefined): string {
  return value == null ? "n/a" : value.toLocaleString("en-US");
}

function median(values: number[]): number | null {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

interface LoadedModule {
  abs: string;
  source: string;
  parsed: FxModule | null;
  parseError?: string;
}

const moduleCache = new Map<string, LoadedModule>();

function loadModule(abs: string): LoadedModule {
  const cached = moduleCache.get(abs);
  if (cached) return cached;
  const source = fs.readFileSync(abs, "utf8");
  let parsed: FxModule | null = null;
  let parseError: string | undefined;
  try {
    parsed = parseFile(source, abs);
  } catch (error) {
    parseError = error instanceof Error ? error.message : String(error);
  }
  const loaded: LoadedModule = { abs, source, parsed, parseError };
  moduleCache.set(abs, loaded);
  return loaded;
}

function includePaths(source: string): string[] {
  return [...source.matchAll(/^\s*#\s*include\s*(?:"([^"]+)"|<([^>]+)>)/gm)]
    .map((match) => match[1] ?? match[2])
    .filter(Boolean);
}

function resolveInclude(includer: string, include: string): string | null {
  const candidates = [
    path.resolve(path.dirname(includer), include),
    path.resolve(SHADERS_ROOT, include),
    path.resolve(CODEBASE_ROOT, include),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) return candidate;
  }
  return null;
}

interface ClosureResult {
  headers: string[];
  edges: Array<{ from: string; to: string }>;
  unresolved: Array<{ from: string; include: string }>;
  cycles: string[];
  maxDepth: number;
}

function collectClosure(effectFile: string): ClosureResult {
  const visited = new Set<string>([effectFile]);
  const visiting = new Set<string>([effectFile]);
  const headers = new Set<string>();
  const edges: Array<{ from: string; to: string }> = [];
  const unresolved: Array<{ from: string; include: string }> = [];
  const cycles = new Set<string>();
  let maxDepth = 0;

  function visit(current: string, depth: number): void {
    maxDepth = Math.max(maxDepth, depth);
    const loaded = loadModule(current);
    for (const include of includePaths(loaded.source)) {
      const target = resolveInclude(current, include);
      if (!target) {
        unresolved.push({ from: rel(current), include });
        continue;
      }
      edges.push({ from: rel(current), to: rel(target) });
      if (target.startsWith(EFFECT_ROOT + path.sep) && target.endsWith(".fxh")) headers.add(target);
      if (visiting.has(target)) {
        cycles.add(rel(target));
        continue;
      }
      if (visited.has(target)) continue;
      visited.add(target);
      visiting.add(target);
      visit(target, depth + 1);
      visiting.delete(target);
    }
  }

  visit(effectFile, 0);
  return {
    headers: [...headers].sort().map(rel),
    edges: edges.sort((a, b) => a.from.localeCompare(b.from) || a.to.localeCompare(b.to)),
    unresolved: unresolved.sort((a, b) => a.from.localeCompare(b.from) || a.include.localeCompare(b.include)),
    cycles: [...cycles].sort(),
    maxDepth,
  };
}

const fxFiles = walkFiles(EFFECT_ROOT).filter((file) => file.endsWith(".fx"));
const fxhFiles = walkFiles(EFFECT_ROOT).filter((file) => file.endsWith(".fxh"));
if (!fxFiles.length) throw new Error("No EchelonFX .fx files found.");

const compilerReport = fs.existsSync(COMPILER_REPORT)
  ? JSON.parse(fs.readFileSync(COMPILER_REPORT, "utf8"))
  : null;
const preprocessedRoot = compilerReport?.artifacts?.preprocessed
  ? path.join(HARNESS_ROOT, compilerReport.artifacts.preprocessed)
  : null;

const preprocessedBytes = new Map<string, number>();
if (preprocessedRoot && fs.existsSync(preprocessedRoot)) {
  for (const file of walkFiles(preprocessedRoot).filter((item) => item.endsWith(".fx.pp"))) {
    const effectPath = path.relative(preprocessedRoot, file).split(path.sep).join("/").replace(/\.pp$/, "");
    preprocessedBytes.set(effectPath, fs.statSync(file).size);
  }
}

const compileSamples = new Map<string, number[]>();
for (const run of compilerReport?.compile?.runs ?? []) {
  if (typeof run.effect !== "string" || typeof run.durationMs !== "number") continue;
  const values = compileSamples.get(run.effect) ?? [];
  values.push(run.durationMs);
  compileSamples.set(run.effect, values);
}
const perfByName = new Map<string, any>();
for (const item of compilerReport?.perf?.techniques ?? []) {
  if (typeof item.name === "string") perfByName.set(item.name, item);
}

const parseErrors: Array<{ file: string; error: string }> = [];
const effects: any[] = [];
const uniformInventory: any[] = [];
const globalFunctionSignatures = new Map<string, Set<string>>();
let totalTechniques = 0;
let totalPassesParsed = 0;
let totalUniforms = 0;
let totalVisibleUniforms = 0;
let totalTextures = 0;
let totalSamplers = 0;
let totalFunctions = 0;
let totalDirectEffectIncludes = 0;
let totalEfxIncludeEdges = 0;
let totalPreprocessedBytes = 0;

for (const file of fxFiles) {
  const loaded = loadModule(file);
  const module = loaded.parsed;
  if (loaded.parseError) parseErrors.push({ file: rel(file), error: loaded.parseError });
  const techniques = module?.techniques ?? [];
  const parsedPasses = techniques.reduce((sum, technique) => sum + technique.passes.length, 0);
  const passMetrics = path.basename(file, ".fx");
  const perf = perfByName.get(passMetrics) ?? null;
  const effectPath = rel(file).replace(/^Shaders\//, "");
  const preprocessed = preprocessedBytes.get(effectPath) ?? null;
  const samples = compileSamples.get("EchelonFX/" + path.relative(EFFECT_ROOT, file).split(path.sep).join("/")) ?? [];
  const closure = collectClosure(file);
  const sourceBytes = fs.statSync(file).size;
  const localUniforms = module?.uniforms ?? [];
  const localTextures = module?.textures ?? [];
  const localSamplers = module?.samplers ?? [];
  const localFunctions = module?.functions ?? [];
  totalTechniques += techniques.length;
  totalPassesParsed += parsedPasses;
  totalUniforms += localUniforms.length;
  totalVisibleUniforms += localUniforms.filter((uniform) => String(uniform.annotations.hidden ?? "").toLowerCase() !== "true").length;
  totalTextures += localTextures.length;
  totalSamplers += localSamplers.length;
  totalFunctions += localFunctions.length;
  totalDirectEffectIncludes += module?.includes.length ?? includePaths(loaded.source).length;
  totalEfxIncludeEdges += closure.edges.filter((edge) => edge.from.startsWith("Shaders/EchelonFX/")).length;
  if (preprocessed != null) totalPreprocessedBytes += preprocessed;

  for (const uniform of localUniforms) {
    const annotations = uniform.annotations ?? {};
    uniformInventory.push({
      effect: path.basename(file, ".fx"),
      file: rel(file),
      line: uniform.line,
      name: uniform.name,
      type: uniform.type,
      defaultValue: uniform.defaultValue ?? null,
      uiCategory: annotations.ui_category ?? null,
      uiLabel: annotations.ui_label ?? null,
      minimum: annotations.min ?? annotations.ui_min ?? null,
      maximum: annotations.max ?? annotations.ui_max ?? null,
      step: annotations.step ?? annotations.ui_step ?? null,
      unit: annotations.unit ?? annotations.ui_unit ?? annotations.ui_units ?? null,
      hidden: String(annotations.hidden ?? "").toLowerCase() === "true",
      hasSource: uniform.hasSource,
      annotations,
    });
  }

  for (const fn of localFunctions) {
    const signature = fn.returnType + " " + fn.name + "(" + fn.params + ")";
    const files = globalFunctionSignatures.get(signature) ?? new Set<string>();
    files.add(rel(file));
    globalFunctionSignatures.set(signature, files);
  }

  const reportEffectName = path.basename(file, ".fx");
  const compileValues = samples;
  effects.push({
    file: effectPath,
    sourceBytes,
    techniqueNames: techniques.map((technique) => technique.name),
    techniques: techniques.length,
    passes: perf?.passes ?? parsedPasses,
    parsedPasses,
    uniforms: localUniforms.length,
    visibleUniforms: localUniforms.filter((uniform) => String(uniform.annotations.hidden ?? "").toLowerCase() !== "true").length,
    textures: localTextures.length,
    samplers: localSamplers.length,
    functions: localFunctions.length,
    directIncludes: module?.includes.length ?? includePaths(loaded.source).length,
    transitiveEfxHeaders: closure.headers.length,
    transitiveEfxHeaderBytes: closure.headers.reduce((sum, header) => sum + fs.statSync(path.join(CODEBASE_ROOT, header)).size, 0),
    transitiveEfxHeaderPaths: closure.headers,
    includeDepth: closure.maxDepth,
    includeEdges: closure.edges,
    unresolvedIncludes: closure.unresolved,
    includeCycles: closure.cycles,
    preprocessedBytes: preprocessed,
    compileSamples: compileValues.length,
    compileMedianMs: median(compileValues),
    compileTotalMs: compileValues.reduce((sum, value) => sum + value, 0),
    samplesPerPixel: perf?.samplesPerPixel ?? null,
    aluWeight: perf?.aluWeight ?? null,
    loops: perf?.loops ?? null,
    unrolledLoops: perf?.unrolledLoops ?? null,
    branchesInLoops: perf?.branchesInLoops ?? null,
    renderTargetBindings: perf?.renderTargetBindings ?? null,
    unresolvedIncludes: closure.unresolved,
    includeCycles: closure.cycles,
  });
}

for (const file of [...fxFiles, ...fxhFiles]) {
  const loaded = loadModule(file);
  if (loaded.parseError) parseErrors.push({ file: rel(file), error: loaded.parseError });
}
const efxHeaders = fxhFiles.map((file) => ({
  file: rel(file),
  bytes: fs.statSync(file).size,
  directIncludes: includePaths(fs.readFileSync(file, "utf8")),
  functions: loadModule(file).parsed?.functions.length ?? null,
}));
const sourceBytes = [...fxFiles, ...fxhFiles].reduce((sum, file) => sum + fs.statSync(file).size, 0);
const effectSourceBytes = fxFiles.reduce((sum, file) => sum + fs.statSync(file).size, 0);
const headerSourceBytes = fxhFiles.reduce((sum, file) => sum + fs.statSync(file).size, 0);
const rankedCompile = [...effects].sort((a, b) =>
  (b.compileMedianMs ?? -1) - (a.compileMedianMs ?? -1) ||
  (b.preprocessedBytes ?? -1) - (a.preprocessedBytes ?? -1));
const rankedPasses = [...effects].sort((a, b) => b.passes - a.passes || b.preprocessedBytes - a.preprocessedBytes);
const duplicateSignatures = [...globalFunctionSignatures.entries()]
  .filter(([, files]) => files.size > 1)
  .map(([signature, files]) => ({ signature, files: [...files].sort() }))
  .sort((a, b) => a.signature.localeCompare(b.signature));
const includeGraphEdges = new Map<string, { from: string; to: string }>();
for (const effect of effects) {
  for (const edge of effect.includeEdges) includeGraphEdges.set(edge.from + "->" + edge.to, edge);
}
const unresolvedIncludes = effects.flatMap((effect) => effect.unresolvedIncludes);
const includeCycles = [...new Set(effects.flatMap((effect) => effect.includeCycles))].sort();
const maxIncludeDepth = Math.max(0, ...effects.map((effect) => effect.includeDepth));
const rankedIncludeVolume = [...effects].sort((a, b) =>
  (b.preprocessedBytes ?? -1) - (a.preprocessedBytes ?? -1) ||
  b.transitiveEfxHeaderBytes - a.transitiveEfxHeaderBytes);
const rankedAluComplexity = [...effects].sort((a, b) =>
  (b.aluWeight ?? -1) - (a.aluWeight ?? -1) ||
  (b.branchesInLoops ?? -1) - (a.branchesInLoops ?? -1));
const regressionReportPath = path.join(REPORT_ROOT, "EchelonFX-regression.json");
const regressionReport = fs.existsSync(regressionReportPath)
  ? JSON.parse(fs.readFileSync(regressionReportPath, "utf8"))
  : null;
const selectorPermutations = regressionReport?.permutations ?? null;
uniformInventory.sort((a, b) => a.effect.localeCompare(b.effect) || a.line - b.line || a.name.localeCompare(b.name));
effects.sort((a, b) => a.file.localeCompare(b.file));

const aggregate = {
  effectFiles: fxFiles.length,
  headers: fxhFiles.length,
  techniques: totalTechniques,
  passesParsed: totalPassesParsed,
  passesFromCompilerProfile: compilerReport?.perf?.totals?.passes ?? null,
  uniformDeclarations: totalUniforms,
  visibleUniformDeclarations: totalVisibleUniforms,
  textures: totalTextures,
  samplers: totalSamplers,
  parsedFunctions: totalFunctions,
  uniqueFunctionSignatures: globalFunctionSignatures.size,
  duplicateFunctionSignatures: duplicateSignatures.length,
  directEffectIncludeDirectives: totalDirectEffectIncludes,
  transitiveEfxIncludeEdgesVisited: totalEfxIncludeEdges,
  effectSourceBytes,
  headerSourceBytes,
  allEfxSourceBytes: sourceBytes,
  preprocessedBytesAvailable: preprocessedBytes.size,
  totalPreprocessedBytes,
  compilerRuns: compilerReport?.compile?.runs?.length ?? 0,
  compilerPasses: (compilerReport?.compile?.runs ?? []).filter((run: any) => run.ok).length,
  compilerWarnings: compilerReport?.compile?.warnings?.length ?? 0,
  compilerTargets: [...new Set((compilerReport?.compile?.runs ?? []).map((run: any) => run.target))].sort(),
  stressScenarios: compilerReport?.stress?.length ?? 0,
  stressPassed: (compilerReport?.stress ?? []).filter((item: any) => item.ok).length,
  selectorPermutationCases: selectorPermutations?.total ?? null,
  selectorPermutationPassed: selectorPermutations?.passed ?? null,
  selectorCount: selectorPermutations?.selectors ?? null,
  qualityLevels: selectorPermutations?.qualityLevels ?? null,
};

const report = {
  schemaVersion: 1,
  generatedFromCompilerRun: compilerReport?.runId ?? null,
  compilerReportTimestamp: compilerReport?.finishedAt ?? null,
  aggregate,
  effects,
  topCompileCost: rankedCompile.slice(0, 10),
  topIncludeVolume: rankedIncludeVolume.slice(0, 10),
  topAluComplexity: rankedAluComplexity.slice(0, 10),
  topPassCount: rankedPasses.slice(0, 10),
  includeGraph: {
    maxDepth: maxIncludeDepth,
    edges: [...includeGraphEdges.values()].sort((a, b) => a.from.localeCompare(b.from) || a.to.localeCompare(b.to)),
    unresolvedIncludes,
    cycles: includeCycles,
    perEffect: effects.map((effect) => ({
      file: effect.file,
      directIncludes: effect.directIncludes,
      transitiveEfxHeaders: effect.transitiveEfxHeaderPaths,
      includeDepth: effect.includeDepth,
    })),
  },
  regressionEvidence: {
    runId: regressionReport?.runId ?? null,
    overall: regressionReport?.overall ?? null,
    selectorPermutations,
    gates: regressionReport?.gates ?? [],
  },
  headers: efxHeaders,
  uniformInventory,
  duplicateFunctionSignatures: duplicateSignatures,
  parseErrors,
  limitations: [
    "Compile duration medians are per-effect samples across the compiler targets in the referenced Harness run; they are not repeated cold-cache load-time benchmarks.",
    "Preprocessed bytes measure compiler preprocessor output, not machine-code size.",
    "The uniform inventory records parser-visible .fx declarations and raw annotations; shared-header declarations are reported in the header and include graph, not duplicated into each effect's uniform list.",
    "Static samples, ALU, loops, and texture resource metrics are structural estimates, not GPU frametime or physical VRAM measurements.",
    "Per-effect compiler medians use one-run-per-target wall times; they are not repeated cold-cache distributions and should not be read as isolated causal estimates.",
  ],
};

const lines: string[] = [
  "# EchelonFX architecture and load-time report",
  "",
  "Generated by qa/plugins/tools/reshade-shader-harness/scripts/echelonfx-architecture-report.ts.",
  "",
  "Compiler run: " + String(report.generatedFromCompilerRun ?? "not available") +
    " (" + String(report.compilerReportTimestamp ?? "no timestamp") + ").",
  "",
  "## Aggregate source and technique metrics",
  "",
  "| Metric | Value |",
  "|---|---:|",
  "| .fx effect files | " + fmt(aggregate.effectFiles) + " |",
  "| .fxh headers | " + fmt(aggregate.headers) + " |",
  "| Techniques | " + fmt(aggregate.techniques) + " |",
  "| Passes (parsed) | " + fmt(aggregate.passesParsed) + " |",
  "| Passes (compiler profile) | " + fmt(aggregate.passesFromCompilerProfile) + " |",
  "| Uniform declarations in .fx files | " + fmt(aggregate.uniformDeclarations) + " |",
  "| Visible uniform declarations | " + fmt(aggregate.visibleUniformDeclarations) + " |",
  "| Texture declarations | " + fmt(aggregate.textures) + " |",
  "| Sampler declarations | " + fmt(aggregate.samplers) + " |",
  "| Parsed function definitions | " + fmt(aggregate.parsedFunctions) + " |",
  "| Unique function signatures | " + fmt(aggregate.uniqueFunctionSignatures) + " |",
  "| Duplicate signatures across .fx files | " + fmt(aggregate.duplicateFunctionSignatures) + " |",
  "| Direct include directives in .fx | " + fmt(aggregate.directEffectIncludeDirectives) + " |",
  "| Total .fx source bytes | " + fmt(aggregate.effectSourceBytes) + " |",
  "| Total .fxh source bytes | " + fmt(aggregate.headerSourceBytes) + " |",
  "| Total EchelonFX source bytes | " + fmt(aggregate.allEfxSourceBytes) + " |",
  "| Preprocessed source bytes | " + fmt(aggregate.totalPreprocessedBytes) + " |",
  "| Compiler matrix runs | " + fmt(aggregate.compilerRuns) + " |",
  "| Compiler invocations passed | " + fmt(aggregate.compilerPasses) + " |",
  "| Compiler warnings | " + fmt(aggregate.compilerWarnings) + " |",
  "| Stress scenarios passed | " + fmt(aggregate.stressPassed) + " / " + fmt(aggregate.stressScenarios) + " |",
  "| Selector permutation compiles passed | " + fmt(aggregate.selectorPermutationPassed) + " / " + fmt(aggregate.selectorPermutationCases) + " |",
  "| Selectors | " + fmt(aggregate.selectorCount) + " |",
  "| Concrete quality levels | " + fmt(aggregate.qualityLevels) + " |",
  "",
  "## Compile-cost ranking",
  "",
  "| Rank | Effect | Median ms | Preprocessed bytes | Passes | Samples/pixel | ALU weight | Loops | Branches in loops |",
  "|---:|---|---:|---:|---:|---:|---:|---:|---:|",
];
for (const [index, item] of rankedCompile.slice(0, 10).entries()) {
  lines.push("| " + (index + 1) + " | " + item.file.split("/").pop() +
    " | " + fmt(item.compileMedianMs) + " | " + fmt(item.preprocessedBytes) +
    " | " + fmt(item.passes) + " | " + fmt(item.samplesPerPixel) +
    " | " + fmt(item.aluWeight) + " | " + fmt(item.loops) +
    " | " + fmt(item.branchesInLoops) + " |");
}
lines.push(
  "",
  "## Largest preprocessed translation units",
  "",
  "| Rank | Effect | Preprocessed bytes | Transitive EchelonFX headers | Passes |",
  "|---:|---|---:|---:|---:|",
);
for (const [index, item] of rankedIncludeVolume.slice(0, 10).entries()) {
  lines.push("| " + (index + 1) + " | " + item.file.split("/").pop() +
    " | " + fmt(item.preprocessedBytes) + " | " + fmt(item.transitiveEfxHeaders) +
    " | " + fmt(item.passes) + " |");
}
lines.push(
  "",
  "## ALU and loop complexity ranking",
  "",
  "| Rank | Effect | ALU weight | Loops | Unrolled loops | Branches in loops | Samples/pixel |",
  "|---:|---|---:|---:|---:|---:|---:|",
);
for (const [index, item] of rankedAluComplexity.slice(0, 10).entries()) {
  lines.push("| " + (index + 1) + " | " + item.file.split("/").pop() +
    " | " + fmt(item.aluWeight) + " | " + fmt(item.loops) +
    " | " + fmt(item.unrolledLoops) + " | " + fmt(item.branchesInLoops) +
    " | " + fmt(item.samplesPerPixel) + " |");
}
lines.push(
  "",
  "## Include graph",
  "",
  "Unique edges: " + fmt(includeGraphEdges.size) +
    "; unresolved local/external includes: " + fmt(unresolvedIncludes.length) +
    "; cycles: " + fmt(includeCycles.length) +
    "; maximum include depth: " + fmt(maxIncludeDepth) + ".",
  "",
  "The JSON sibling contains the full per-effect transitive EchelonFX header paths, direct include counts, unique include edges, unresolved includes, and cycles.",
  "",
  "## Pass-count ranking",
  "",
  "| Rank | Effect | Passes | Preprocessed bytes | Median compile ms |",
  "|---:|---|---:|---:|---:|",
);
for (const [index, item] of rankedPasses.slice(0, 10).entries()) {
  lines.push("| " + (index + 1) + " | " + item.file.split("/").pop() +
    " | " + fmt(item.passes) + " | " + fmt(item.preprocessedBytes) +
    " | " + fmt(item.compileMedianMs) + " |");
}
lines.push(
  "",
  "## Uniform inventory",
  "",
  "The JSON sibling contains every parser-visible .fx uniform declaration, including type, initializer, UI category, label, range, step, unit annotation, hidden flag, source location, and the complete annotation map. No parameter mapping is inferred or changed by this report.",
  "",
  "Total declarations: " + fmt(uniformInventory.length) + ".",
  "",
  "Regression selector result: " + fmt(selectorPermutations?.passed) +
    " / " + fmt(selectorPermutations?.total) + " (" + fmt(selectorPermutations?.selectors) +
    " selectors; " + fmt(selectorPermutations?.selectorCases) + " combo-item cases; " +
    fmt(selectorPermutations?.qualityDefineCases) + " quality/Implementation cases).",
  "",
  "## Per-effect structural data",
  "",
  "| Effect | Source bytes | Preprocessed bytes | Passes | Uniforms | Textures | Samplers | Headers | Max include depth | Median ms |",
  "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
);
for (const item of effects) {
  lines.push("| " + item.file.split("/").pop() +
    " | " + fmt(item.sourceBytes ?? fs.statSync(path.join(CODEBASE_ROOT, "Shaders", item.file.replace(/^EchelonFX\//, "EchelonFX/"))).size) +
    " | " + fmt(item.preprocessedBytes) + " | " + fmt(item.passes) +
    " | " + fmt(item.uniforms) + " | " + fmt(item.textures) +
    " | " + fmt(item.samplers) + " | " + fmt(item.transitiveEfxHeaders) +
    " | " + fmt(item.includeDepth) + " | " + fmt(item.compileMedianMs) + " |");
}
lines.push(
  "",
  "## Limitations",
  "",
  ...report.limitations.map((item) => "- " + item),
  "",
  "Parse errors: " + fmt(parseErrors.length) + ".",
);

fs.mkdirSync(REPORT_ROOT, { recursive: true });
fs.writeFileSync(path.join(REPORT_ROOT, "EchelonFX-architecture.json"), JSON.stringify(report, null, 2) + "\n");
fs.writeFileSync(path.join(REPORT_ROOT, "EchelonFX-architecture.md"), lines.join("\n") + "\n");
console.log("EchelonFX architecture report written:");
console.log("  " + path.join(REPORT_ROOT, "EchelonFX-architecture.json"));
console.log("  " + path.join(REPORT_ROOT, "EchelonFX-architecture.md"));
console.log("  effects=" + aggregate.effectFiles +
  " techniques=" + aggregate.techniques +
  " passes=" + aggregate.passesParsed +
  " uniforms=" + aggregate.uniformDeclarations +
  " headers=" + aggregate.headers +
  " preprocessedBytes=" + aggregate.totalPreprocessedBytes);
if (parseErrors.length) {
  for (const error of parseErrors) console.error("PARSE: " + error.file + ": " + error.error);
  process.exitCode = 1;
}
