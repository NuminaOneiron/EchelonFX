/**
 * Permutation stress for the compute analyzer + parseModule hardening
 * (plan item H9; codifies plan §7 step 4). 149 deterministic checks across
 * 15 permutation families (P1-P15). Run: bun scripts/fuzz-compute-rules.ts
 */
import { analyzeUnit } from '../tools/harness/src/analyze/index.ts';
import { parseModule, stripComments } from '../tools/harness/src/fxlang.ts';

let checks = 0;
function assert(cond: boolean, label: string, detail?: string): void {
  checks++;
  if (!cond) {
    console.error(`FAIL: ${label}${detail ? ` :: ${detail}` : ''}`);
    process.exitCode = 1;
  }
}

const INTRINSICS = ['barrier', 'groupMemoryBarrier', 'memoryBarrier', 'atomicAdd', 'atomicXor', 'atomicCompareExchange'];
const LOOPS = [
  (cond: string, body: string) => `for (int k = 0; ${cond}; k++) { ${body} }`,
  (cond: string, body: string) => `while (${cond}) { ${body} k++; }`,
  (cond: string, body: string) => `do { ${body} k++; } while (${cond});`,
  (cond: string, body: string) => `for (int k = 0; ${cond}; k++) ${body};`, // single-statement (no braces)
];
function csFn(name: string, loops: string): string {
  return `void ${name}(uint3 tid : SV_DispatchThreadID)\n{\n\tint k = 0;\n\t${loops}\n\ttex2Dstore(stOut, int2(tid.xy), float4(k, 0, 0, 1));\n}\n`;
}

// ---- P1: intrinsic x loop-form x reachability ----
for (const intr of INTRINSICS) {
  for (let li = 0; li < LOOPS.length; li++) {
    const call = intr === 'atomicAdd' || intr === 'atomicXor' || intr === 'atomicCompareExchange'
      ? `${intr}(gsCounter, 1u)` : `${intr}()`;
    const body = `{ ${call}; }`;
    const loop = li === 3 ? `for (int k = 0; k < 2; k++) ${call};` : LOOPS[li]('k < 2', body.replace(/[{}]/g, '') + ';');
    const rule = intr.startsWith('atomic') ? 'PERF-ATOMIC-IN-LOOP' : 'PERF-BARRIER-IN-LOOP';

    // reachable compute
    let unit = `#line 1 "p1.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsCounter;\n${csFn('worker', loop)}\ntechnique T { pass { ComputeShader = worker<1,1,1>; } }\n`;
    let f = analyzeUnit({ unitName: 'p1.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
      .filter((x) => x.rule === rule);
    assert(f.length === 1, `P1 ${intr} loop-form ${li} reachable -> exactly 1 ${rule}`, JSON.stringify(f.map((x) => `${x.file}:${x.line}`)));

    // dead compute (no technique references it)
    unit = `#line 1 "p1.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsCounter;\n${csFn('lonely', loop)}\ntechnique T { pass { ComputeShader = other<1,1,1>; } }\nvoid other(uint3 tid : SV_DispatchThreadID) { tex2Dstore(stOut, int2(tid.xy), 0); }\n`;
    f = analyzeUnit({ unitName: 'p1.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
      .filter((x) => x.rule === rule);
    assert(f.length === 0, `P1 ${intr} loop-form ${li} dead -> 0 findings`, JSON.stringify(f));

    // pixel-side loop with the same call
    unit = `#line 1 "p1.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { int k = 0; ${loop} return tex2D(tSrc, uv); }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n`;
    f = analyzeUnit({ unitName: 'p1.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
      .filter((x) => x.rule === rule);
    assert(f.length === 0, `P1 ${intr} loop-form ${li} pixel -> 0 findings`, JSON.stringify(f));
  }
}

// ---- P2: deep nesting dedupe (3 levels, one call) ----
{
  const unit = `#line 1 "p2.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int i = 0; i < 2; i++)\n\t\tfor (int j = 0; j < 2; j++)\n\t\t\tfor (int m = 0; m < 2; m++)\n\t\t\t{\n\t\t\t\tatomicAdd(gsX, 1u);\n\t\t\t\tbarrier();\n\t\t\t}\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ngroupshared uint gsX;\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'p2.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' });
  const a = f.filter((x) => x.rule === 'PERF-ATOMIC-IN-LOOP');
  const b = f.filter((x) => x.rule === 'PERF-BARRIER-IN-LOOP');
  assert(a.length === 1 && b.length === 1, 'P2 triple-nested single call dedupes to 1+1', JSON.stringify(f.map((x) => x.rule)));
}

// ---- P3: strings and comments never fire ----
{
  const unit = `#line 1 "p3.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\nuniform string tip < ui_tooltip = "call barrier(); atomicAdd(x,1u) in a for(;;) loop"; > = "";\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\t/* barrier(); atomicAdd(gsX, 1u); for(int i=0;i<9;i++){} */\n\t// memoryBarrier(); groupMemoryBarrier();\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ngroupshared uint gsX;\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'p3.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
    .filter((x) => x.rule.startsWith('PERF-BARRIER') || x.rule === 'PERF-ATOMIC-IN-LOOP');
  assert(f.length === 0, 'P3 strings+comments stay silent', JSON.stringify(f));
}

// ---- P4: groupshared dimension/type permutations ----
{
  const decls: [string, string | null][] = [
    ['groupshared float s0;', '4 bytes'],                       // scalar
    ['groupshared float2 s1[2];', '16 bytes'],                  // 8*2
    ['groupshared min16float s2[8];', '32 bytes'],              // 4*8 (min-precision = 32-bit)
    ['groupshared float4x4 s3[2][2];', '256 bytes'],            // 64*2*2
    ['groupshared uint s4[3 * 5 * 2];', '120 bytes'],           // product literal
    ['groupshared int s5[NON_LITERAL];', null],                 // symbolic
    ['groupshared weirdtype s6[4];', null],                     // unknown type
    ['groupshared float s7[(4 + 2) * 2];', null],               // non-pure-product expr
    ['groupshared float4 s8[2][BAD];', null],                   // mixed literal+symbolic
    ['groupshared min16float2 s9[2];', '16 bytes'],             // 8*2 (min16float = 32-bit component)
    ['groupshared min16float4 s10;', '16 bytes'],               // 4 components x 32-bit
  ];
  for (const [decl, expect] of decls) {
    const unit = `#line 1 "p4.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\n${decl}\nvoid w(uint3 tid : SV_DispatchThreadID) { tex2Dstore(stOut, int2(tid.xy), 0); }\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
    const f = analyzeUnit({ unitName: 'p4.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
      .filter((x) => x.rule === 'PERF-GROUPSHARED-FOOTPRINT');
    assert(f.length === 1, `P4 ${decl} -> 1 footprint`, JSON.stringify(f.map((x) => x.message)));
    if (expect === null) {
      assert(/1 declaration\(s\) with non-literal size\/type/.test(f[0].message), `P4 ${decl} -> unknown-size clause`, f[0].message);
    } else {
      assert(f[0].message.includes(`total ${expect}`), `P4 ${decl} -> ${expect}`, f[0].message);
      assert(!/non-literal/.test(f[0].message), `P4 ${decl} -> no unknown clause`, f[0].message);
    }
  }
}

// ---- P5: multiple groupshared -> one finding, first decl line ----
{
  const unit = `#line 1 "p5.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint a[4];\ngroupshared float b[8];\nvoid w(uint3 tid : SV_DispatchThreadID) { tex2Dstore(stOut, int2(tid.xy), 0); }\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'p5.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
    .filter((x) => x.rule === 'PERF-GROUPSHARED-FOOTPRINT');
  assert(f.length === 1 && f[0].message.includes('2 groupshared object(s)') && f[0].message.includes('total 48 bytes'), 'P5 aggregates 2 decls (16+32=48)', f[0]?.message);
  assert(f[0].line === 3, 'P5 anchor = first declaration line', String(f[0].line));
}

// ---- P6: helper chains, recursion, mutual recursion (no hang, no dup) ----
{
  const unit = `#line 1 "p6.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid rec(int n) { if (n > 0) { rec(n - 1); for (int k = 0; k < 2; k++) { atomicAdd(gsX, 1u); } } }\nvoid ping(int n); void pong(int n);\nvoid ping(int n) { if (n > 0) { pong(n - 1); } }\nvoid pong(int n) { if (n > 0) { for (int k = 0; k < 2; k++) { barrier(); } ping(n - 1); } }\nvoid w(uint3 tid : SV_DispatchThreadID) { rec(3); pong(2); tex2Dstore(stOut, int2(tid.xy), 0); }\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'p6.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' });
  const a = f.filter((x) => x.rule === 'PERF-ATOMIC-IN-LOOP');
  const b = f.filter((x) => x.rule === 'PERF-BARRIER-IN-LOOP');
  assert(a.length === 1, 'P6 recursion: atomic finding exactly 1', JSON.stringify(a.map((x) => x.snippet)));
  assert(b.length === 1, 'P6 mutual recursion: barrier finding exactly 1', JSON.stringify(b.map((x) => x.snippet)));
}

// ---- P7: #line remapping into an include (file/line correctness) ----
{
  const unit = `#line 1 "main.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\n#line 100 "lib.fx"\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++) { barrier(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\n#line 5 "main.fx"\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'main.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' })
    .filter((x) => x.rule === 'PERF-BARRIER-IN-LOOP');
  assert(f.length === 1 && f[0].file === 'lib.fx' && f[0].line === 102, 'P7 #line maps into include (lib.fx:102)', JSON.stringify(f.map((x) => `${x.file}:${x.line}`)));
}

// ---- P8: CRLF + tabs (cross-platform) ----
{
  const lf = `#line 1 "c.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++) { barrier(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const crlf = lf.replace(/\n/g, '\r\n');
  const fLF = analyzeUnit({ unitName: 'c.fx', preprocessed: lf, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === 'PERF-BARRIER-IN-LOOP');
  const fCRLF = analyzeUnit({ unitName: 'c.fx', preprocessed: crlf, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === 'PERF-BARRIER-IN-LOOP');
  assert(fLF.length === 1 && fCRLF.length === 1, 'P8 CRLF behaves like LF', '');
  assert(fCRLF[0].line === fLF[0].line, 'P8 CRLF line mapping identical', `${fCRLF[0].line} vs ${fLF[0].line}`);
  assert(fCRLF[0].snippet === fLF[0].snippet.trim(), 'P8 CRLF snippet trimmed clean of \\r', JSON.stringify(fCRLF[0].snippet));
}

// ---- P9: determinism (same input twice -> identical findings incl. hashes) ----
{
  const unit = `#line 1 "d.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\ngroupshared float tile[4*4];\nvoid h() { for (int k = 0; k < 2; k++) { atomicAdd(gsX, 1u); } }\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++) { barrier(); h(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const norm = (fs: ReturnType<typeof analyzeUnit>) => JSON.stringify(fs.filter((f) => f.rule.startsWith('PERF-')), null, 0);
  const a = norm(analyzeUnit({ unitName: 'd.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }));
  const b = norm(analyzeUnit({ unitName: 'd.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }));
  assert(a === b, 'P9 deterministic across runs', '');
  assert(a.includes('PERF-ATOMIC-IN-LOOP') && a.includes('PERF-BARRIER-IN-LOOP') && a.includes('PERF-GROUPSHARED-FOOTPRINT'), 'P9 all three rule families present', a);
  assert((a.match(/PERF-ATOMIC-IN-LOOP/g) ?? []).length === 1, 'P9 atomic: helper loop body only (w calls h inside its loop; the atomic is attributed once, in h)', a);
}

// ---- P10: parseModule hardening permutations (H2) ----
{
  const comments = [
    '// init(); atomicAdd(x, 1u); <- note',
    '/* void phantom() { } */',
    '// for (int i = 0; i < 9; i++) { barrier(); }',
    '/* groupshared float fake[99]; */',
    '// technique T { pass { ComputeShader = ghost<1,1,1>; } }',
    '// "string opener inside comment: "',
    '/* comment with * and / inside */',
  ];
  for (const c of comments) {
    const raw = `#line 1 "cm.fx"\n${c}\nvoid realFn() { }\n`;
    const m = parseModule(raw, 'cm.fx');
    assert(m.functions.length === 1 && m.functions[0].name === 'realFn', `P10 comment [${c.slice(0, 28)}...] cannot spawn phantom`, JSON.stringify(m.functions.map((f) => f.name)));
    // length preservation: offsets valid against ORIGINAL text
    const fn = m.functions[0];
    assert(raw.slice(fn.bodyStart, fn.bodyEnd).includes('{') && raw.slice(fn.bodyStart, fn.bodyEnd).includes('}'), `P10 offsets valid on raw text [${c.slice(0, 20)}...]`, raw.slice(fn.bodyStart, fn.bodyEnd));
  }
  // string containing comment tokens must NOT be treated as comment
  const raw = 'void f() { string s = "// not a comment"; }\nvoid g() { }\n';
  const m = parseModule(raw, 's.fx');
  assert(m.functions.length === 2, 'P10 comment tokens inside strings stay strings', JSON.stringify(m.functions.map((f) => f.name)));
  // idempotence: stripComments(stripComments(x)) === stripComments(x); parseModule(parseFile(x)) === parseModule(x)
  const raw2 = '// a\nvoid f() { /* b */ string s = "// c"; }\n';
  const once = stripComments(raw2);
  assert(stripComments(once) === once, 'P10 stripComments idempotent');
  const pm = parseModule(stripComments(raw2), 'i.fx');
  assert(pm.functions.length === 1 && pm.functions[0].name === 'f', 'P10 double-strip (parseFile path) safe');
}

// ---- P11: mutated real units never throw (crash-resistance fuzz) ----
{
  const seed = `#line 1 "f.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\ngroupshared float tile[4*4];\nvoid h(uint v) { for (int k = 0; k < 2; k++) { atomicAdd(gsX, v); } }\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 4; k++) { if (k == 2) { barrier(); } h(1u); }\n\twhile (tid.x > 1000) { tid.x--; memoryBarrier(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\nfloat4 PS(float4 vpos : SV_Position) : SV_Target { return tex2D(tSrc, vpos.xy); }\ntechnique T { pass { ComputeShader = w<8,8,1>; } }\ntechnique P { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n`;
  let mutations = 0;
  for (let cut = 0; cut < seed.length; cut += 37) {
    const m = seed.slice(0, cut);
    analyzeUnit({ unitName: 'f.fx', preprocessed: m, scenario: {} as never, scenarioName: 't' });
    mutations++;
  }
  // Deterministic LCG (fixed seed): the conventions require fixed seeds, no
  // wall-clock dependencies - the former unseeded Math.random() kept the
  // verdict stable (crash resistance) but exercised different mutations on
  // every run.
  let rngState = 0x2f6e2b1 >>> 0;
  const nextRand = (bound: number): number => {
    rngState = (Math.imul(rngState, 1664525) + 1013904223) >>> 0;
    return rngState % bound;
  };
  for (let i = 0; i < 300; i++) {
    const arr = [...seed];
    const pos = nextRand(arr.length);
    arr[pos] = String.fromCharCode(33 + nextRand(90));
    analyzeUnit({ unitName: 'f.fx', preprocessed: arr.join(''), scenario: {} as never, scenarioName: 't' });
    mutations++;
  }
  assert(mutations === Math.ceil(seed.length / 37) + 300, 'P11 all mutations executed without throwing', String(mutations));
}

// ---- P12: degenerate/mutated inputs terminate; no phantom do-spans ----
{
  const seed = `#line 1 "p12.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 4; k++) { if (k == 2) { barrier(); } atomicAdd(gsX, 1u); }\n\twhile (tid.x > 1000) { tid.x--; memoryBarrier(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<8,8,1>; } }\n`;
  // (a) truncation at EVERY offset must terminate (loopSpans/regex progress guard)
  for (let cut = 0; cut < seed.length; cut++) {
    analyzeUnit({ unitName: 'p12.fx', preprocessed: seed.slice(0, cut), scenario: {} as never, scenarioName: 't' });
  }
  assert(true, 'P12 truncation at every offset terminates');
  // (b) deleting any single '}' must terminate (brace-shifted topologies)
  for (let i = 0; i < seed.length; i++) {
    if (seed[i] !== '}') continue;
    analyzeUnit({ unitName: 'p12.fx', preprocessed: seed.slice(0, i) + seed.slice(i + 1), scenario: {} as never, scenarioName: 't' });
  }
  assert(true, 'P12 every single-brace deletion terminates');
  // (c) comment with braces inside a live loop body: real finding intact, no phantom
  const cmt = `#line 1 "p12c.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++) { /* { */ barrier(); }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const fc = analyzeUnit({ unitName: 'p12c.fx', preprocessed: cmt, scenario: {} as never, scenarioName: 't' });
  assert(fc.filter((f) => f.rule === 'PERF-BARRIER-IN-LOOP').length === 1, 'P12 brace-bearing comment: barrier still found', JSON.stringify(fc.filter((f) => f.rule.startsWith('PERF-')).map((f) => f.snippet)));
  assert(fc.filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP').length === 0, 'P12 brace-bearing comment: no phantom atomic');
  // (d) "do" inside a string must open no phantom do-span
  const sd = `#line 1 "p12d.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tstring s = "do { fake";\n\tatomicAdd(gsX, 1u);\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const fd = analyzeUnit({ unitName: 'p12d.fx', preprocessed: sd, scenario: {} as never, scenarioName: 't' }).filter((f) => f.rule === 'PERF-ATOMIC-IN-LOOP');
  assert(fd.length === 0, 'P12 "do" inside a string opens no phantom do-span', JSON.stringify(fd.map((f) => f.snippet)));
}

// ---- P13: braceless do-while (legal FX) x reachability ----
{
  const mk = (call: string): string => `void w(uint3 tid : SV_DispatchThreadID)\n{\n\tint k = 0;\n\tdo ${call}; while (k < 2);\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\n`;
  const cases: [string, string, string][] = [
    ['barrier', 'PERF-BARRIER-IN-LOOP', 'barrier()'],
    ['atomicAdd', 'PERF-ATOMIC-IN-LOOP', 'atomicAdd(gsX, 1u)'],
  ];
  for (const [nm, rule, call] of cases) {
    // live compute
    let unit = `#line 1 "p13.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\n${mk(call)}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
    let f = analyzeUnit({ unitName: 'p13.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === rule);
    assert(f.length === 1, `P13 braceless-do ${nm} live -> exactly 1 ${rule}`, JSON.stringify(f.map((x) => `${x.file}:${x.line}`)));
    // dead compute
    unit = `#line 1 "p13.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\n${mk(call)}\ntechnique T { pass { ComputeShader = other<1,1,1>; } }\nvoid other(uint3 tid : SV_DispatchThreadID) { tex2Dstore(stOut, int2(tid.xy), 0); }\n`;
    f = analyzeUnit({ unitName: 'p13.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === rule);
    assert(f.length === 0, `P13 braceless-do ${nm} dead -> 0 findings`, JSON.stringify(f));
    // pixel-side
    unit = `#line 1 "p13.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nfloat4 PS(float4 vpos : SV_Position, float2 uv : TEXCOORD) : SV_Target { int k = 0; do ${call}; while (k < 2); return tex2D(tSrc, uv); }\ntechnique T { pass { VertexShader = PostProcessVS; PixelShader = PS; } }\n`;
    f = analyzeUnit({ unitName: 'p13.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === rule);
    assert(f.length === 0, `P13 braceless-do ${nm} pixel -> 0 findings`, JSON.stringify(f));
  }
}

// ---- P14: braces inside strings/comments never skew loop spans ----
{
  const mk = (inner: string): string => `#line 1 "p14.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++) { ${inner} }\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const cases: [string, string][] = [
    ['string s = "}"; barrier();', 'PERF-BARRIER-IN-LOOP'],
    ['/* { */ atomicAdd(gsX, 1u);', 'PERF-ATOMIC-IN-LOOP'],
    ['string s = "while ("; barrier();', 'PERF-BARRIER-IN-LOOP'],
  ];
  for (const [inner, rule] of cases) {
    const f = analyzeUnit({ unitName: 'p14.fx', preprocessed: mk(inner), scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === rule);
    assert(f.length === 1, `P14 [${inner.slice(0, 22)}...] -> exactly 1 ${rule}`, JSON.stringify(f.map((x) => x.snippet)));
  }
}

// ---- P15: atomic message distinguishes LDS targets from global ones ----
{
  const unit = `#line 1 "p15.fx"\ntexture2D tSrc { Width = 8; Height = 8; };\nstorage2D stOut { Texture = tSrc; };\ngroupshared uint gsX;\nuint gGlobal;\nvoid w(uint3 tid : SV_DispatchThreadID)\n{\n\tfor (int k = 0; k < 2; k++)\n\t{\n\t\tatomicAdd(gsX, 1u);\n\t\tatomicAdd(gGlobal, 1u);\n\t}\n\ttex2Dstore(stOut, int2(tid.xy), 0);\n}\ntechnique T { pass { ComputeShader = w<1,1,1>; } }\n`;
  const f = analyzeUnit({ unitName: 'p15.fx', preprocessed: unit, scenario: {} as never, scenarioName: 't' }).filter((x) => x.rule === 'PERF-ATOMIC-IN-LOOP');
  assert(f.length === 2, 'P15 both atomic sites found', JSON.stringify(f.map((x) => x.snippet)));
  const lds = f.find((x) => /on groupshared 'gsX'/.test(x.message) && x.message.includes('on-chip'));
  const glob = f.find((x) => x.message.includes('global atomics'));
  assert(lds !== undefined, 'P15 groupshared target gets the LDS message', JSON.stringify(f.map((x) => x.message.slice(0, 60))));
  assert(glob !== undefined && glob.message.includes('gGlobal'), 'P15 global target gets the global-atomics message', glob?.message ?? '');
}

console.log(`stress-compute: ${checks} checks, exit=${process.exitCode ?? 0}`);
