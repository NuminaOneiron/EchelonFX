#!/usr/bin/env python3
"""Static contracts for EchelonFX Color shaders (not a compiler or renderer)."""
from __future__ import annotations
import argparse, json, re, sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[5]
QUALITY=["Performance","Balanced","Quality","Ultra","Global"]
S={
"Bloom":("Bloom","EFX_Bloom_CompositePS","EFX_Bloom_Quality","EFX_Bloom_Implementation","EFX_Bloom_Implementation_Stable",["Dual-Filter Bloom","Multi-Scale Bloom","Orton Glow","HDR Highlight Bloom"],{0:1,1:0,2:2,3:3},["Extract","BloomA1","BloomA2","BloomB1","BloomB2","BloomScale3","Composite"],"EFX_Bloom_MasterActive","bloomPresence","EFX_Kernel_DepthState"),
"Diffusion":("Diffusion","EFX_Diffusion_CompositePS","EFX_Diffusion_Quality","EFX_Diffusion_Implementation","EFX_Diffusion_Implementation_Stable",["Black Pro-Mist","Pro-Mist / Soft FX","Vintage Film Halation","Optical Printing Glow"],{0:1,1:0,2:2,3:3},["Source","Composite"],"EFX_Diffusion_MasterActive","diffusionPresence","EFX_Diffusion_EffectDepthState"),
"HDR":("HDR","EFX_HDR_Pixel","EFX_HDR_Quality","EFX_HDR_Implementation","EFX_HDR_Implementation_Stable",["Highlight Expansion","Adaptive Normalization","Guided Range Recovery"],{0:1,1:2,2:0},["ExposureStatistics","AdaptExposure","StoreExposureHistory","NormStats","NormAdapt","NormStore","GuidedBase","Composite"],None,"hdrPresence","EFX_Kernel_DepthState"),
"ColorTone":("ColorTone","EFX_ColorTone_Pixel","EFX_ColorTone_Quality","EFX_ColorTone_Implementation","EFX_ColorTone_Implementation_Stable",["Off","LUT-Only","Custom Pipeline"],{0:0,1:2,2:1},["Composite"],None,"colorTonePresence","EFX_Kernel_DepthState")}
POOL={
 "Bloom":{
  "EFX_Bloom_ExtractTex":True,"EFX_Bloom_HorizontalTex":True,
  "EFX_Bloom_BlurTex":True,"EFX_Bloom_Scale3Tex":True},
 "Diffusion":{"EFX_Diffusion_SourceTex":True},
 "HDR":{
  "EFX_HDR_ExposureStatsTex":True,"EFX_HDR_ExposureAdaptedTex":True,
  "EFX_HDR_ExposureHistoryTex":False,
  "EFX_HDR_NormMinTex":True,"EFX_HDR_NormMaxTex":True,
  "EFX_HDR_NormAdaptedMinTex":True,"EFX_HDR_NormAdaptedMaxTex":True,
  "EFX_HDR_NormHistoryMinTex":False,"EFX_HDR_NormHistoryMaxTex":False,
  "EFX_HDR_GuidedBase":True}}

def strip(s):
 return re.sub(r'("(?:\\.|[^"\\])*")|(/\*[\s\S]*?\*/|//[^\r\n]*)',lambda m:m.group(1) if m.group(1)!=None else re.sub(r"[^\r\n]"," ",m.group(2)),s)
def has_stale_comment(s):
 # Ignore quoted shader strings; inspect actual line and block comments only.
 source=re.sub(r'"(?:\\.|[^"\\])*"',"",s)
 comments=re.findall(r'//[^\r\n]*|/\*[\s\S]*?\*/',source)
 markers=("tooltip disclosed","previous fix","(updated)","planned opt-in wiring","contract-required","pinned core api")
 return any(any(marker in comment.lower() for marker in markers)
            or re.search(r"^\s*//\s*control\):",comment,re.I)
            or re.search(r"\brevision\s*#?\s*\d+",comment,re.I)
            or re.search(r"\btier\s+\d+\s+wiring",comment,re.I)
            for comment in comments)
def body(s,start):
 if start<0 or s[start]!="{": return None
 d=1; q=e=False
 for i in range(start+1,len(s)):
  c=s[i]
  if q:
   if e:e=False
   elif c=="\\":e=True
   elif c=='"':q=False
  elif c=='"':q=True
  elif c=="{":d+=1
  elif c=="}":
   d-=1
   if d==0:return s[start+1:i]
 return None
def block(s,p):
 m=re.search(p,s,re.S|re.M)
 return body(s,s.find("{",m.start(),m.end())) if m else None
def fn(s,n):
 return block(s,rf"\b(?:float|float[234]|bool|int|void)\s+{re.escape(n)}\s*\([^;]*?\)\s*(?::\s*[A-Za-z_]\w*)?\s*\{{")
def annotation(s,n):
 m=re.search(rf"\buniform\s+[A-Za-z_]\w*\s+{re.escape(n)}\b",s)
 if not m:return None
 start=s.find("<",m.end())
 if start<0:return None
 quoted=escaped=False
 for end in range(start+1,len(s)):
  c=s[end]
  if quoted:
   if escaped:escaped=False
   elif c=="\\":escaped=True
   elif c=='"':quoted=False
  elif c=='"':quoted=True
  elif c==">":return s[start+1:end]
 return None
def items(s,n):
 a=annotation(s,n)
 q=re.search(r'ui_items\s*=\s*"([^"]*)"',a) if a is not None else None
 return [x for x in q.group(1).replace(r"\0","\0").split("\0") if x] if q else None
def stable(s,n):
 b=fn(s,n)
 return {int(k):int(v) for k,v in re.findall(r"case\s+(\d+)\s*:\s*return\s+(-?\d+)\s*;",b)} if b is not None else None
def argsplit(s):
 out=[]; st=d=0; q=e=False
 for i,c in enumerate(s):
  if q:
   if e:e=False
   elif c=="\\":e=True
   elif c=='"':q=False
  elif c=='"':q=True
  elif c in "([{":d+=1
  elif c in ")]}":d-=1
  elif c=="," and d==0:out.append(s[st:i].strip());st=i+1
 out.append(s[st:].strip());return out
def calls(s,n):
 out=[]
 for m in re.finditer(rf"\b{re.escape(n)}\s*\(",s):
  st=m.end();d=1;q=e=False
  for i in range(st,len(s)):
   c=s[i]
   if q:
    if e:e=False
    elif c=="\\":e=True
    elif c=='"':q=False
   elif c=='"':q=True
   elif c=="(":d+=1
   elif c==")":
    d-=1
    if d==0:out.append(argsplit(s[st:i]));break
 return out
def guarded_pq_fallback(src,fallback,oklab):
 pattern=(r"#if\s+defined\s*\(\s*BUFFER_COLOR_SPACE\s*\)\s*&&"
          r"\s*\(\s*BUFFER_COLOR_SPACE\s*>=\s*3\s*\)(.*?)#else(.*?)#endif")
 for m in re.finditer(pattern,src,re.S):
  pq_branch,non_pq_branch=m.group(1),m.group(2)
  if fallback in pq_branch and oklab in non_pq_branch and oklab not in pq_branch:
   return True
 return False
def guarded_sdr_block(src,tokens):
 pattern=(r"#if\s+!defined\s*\(\s*BUFFER_COLOR_SPACE\s*\)\s*\|\|"
          r"\s*\(\s*BUFFER_COLOR_SPACE\s*<\s*3\s*\)(.*?)#endif")
 return any(all(token in m.group(1) for token in tokens)
            for m in re.finditer(pattern,src,re.S))
def pool(s,n):
 m=re.search(rf"\btexture\w*\s+{re.escape(n)}\s*(?:<([^>]*)>)?\s*\{{[^}}]*\}}\s*;",s,re.S)
 if not m:return None
 p=re.search(r"\bpooled\s*=\s*(true|false)\b",m.group(1) or "",re.I)
 return p.group(1).lower()=="true" if p else False
def audit(root):
 total=0;bad=[]
 def ck(ok,msg):
  nonlocal total;total+=1
  if not ok:bad.append(msg)
 for family,spec in S.items():
  stem,comp,qname,iname,mapname,impl,mapexpected,expected_passes,master,presence,depth=spec
  path=root/f"Shaders/EchelonFX/Color/EchelonFX_{stem}.fx"
  if not path.is_file():ck(False,f"{family}: missing effect file");continue
  raw=path.read_text(encoding="utf-8")
  src=strip(raw);ck(True,f"{family}: source exists")
  ck(not has_stale_comment(raw),f"{family}: remove stale revision and fix-history comments")
  for inc in re.findall(r'^\s*#include\s+["<]([^">]+)[">]',src,re.M):ck((path.parent/inc).resolve().is_file(),f"{family}: unresolved include {inc}")
  tech=block(src,rf"\btechnique\s+EchelonFX_{stem}\b[^{{]*\{{")
  found=re.findall(r"\bpass\s+(\w+)\s*\{",tech) if tech is not None else None
  if family=="HDR":
   branches=re.search(r"#if\s+EFX_API_D3D9([\s\S]*?)#else([\s\S]*?)#endif",tech or "")
   d3d9_passes=["NormMin","NormMax","NormAdaptMin","NormAdaptMax","NormStoreMin","NormStoreMax"]
   modern_passes=expected_passes[3:-2]
   common=["ExposureStatistics","AdaptExposure","StoreExposureHistory"]
   ck(branches is not None,f"{family}: D3D9 single-target and MRT paths must be selected by renderer")
   if branches is not None:
    d3d9_found=re.findall(r"\bpass\s+(\w+)\s*\{",branches.group(1))
    modern_found=re.findall(r"\bpass\s+(\w+)\s*\{",branches.group(2))
    ck(d3d9_found==d3d9_passes,f"{family}: D3D9 fallback pass order mismatch: {d3d9_found}")
    ck(modern_found==modern_passes,f"{family}: MRT pass order mismatch: {modern_found}")
    ck("RenderTarget1" not in branches.group(1),
       f"{family}: D3D9 fallback must never bind a second render target")
   ck(found==common+d3d9_passes+modern_passes+["GuidedBase","Composite"],
      f"{family}: both renderer-specific pass paths must remain represented in source: {found}")
  else:
   ck(found==expected_passes,f"{family}: pass order mismatch: {found}")
  ck(items(src,qname)==QUALITY,f"{family}: Quality tiers/order mismatch")
  ck(items(src,iname)==impl,f"{family}: Implementation order mismatch")
  ck(stable(src,mapname)==mapexpected,f"{family}: stable Implementation-ID map mismatch")
  cb=fn(src,comp);ck(cb is not None,f"{family}: composite shader missing")
  if cb is None:continue
  ck("EFX_Kernel_Quality(" in cb,f"{family}: local/Global quality must use shared resolver")
  ck(depth+"(" in cb,f"{family}: depth must use shared resolver {depth}")
  for helper in ("EFX_Kernel_DebandDitherState","EFX_Kernel_GrainState","EFX_Kernel_PickI","EFX_Kernel_PickF"):
   ck(helper+"(" in cb,f"{family}: missing shared override resolver {helper}")
  # Local film grain uses only effect-local values when enabled. When disabled,
  # Framework has already applied grain full-screen; global grain texels are unused.
  grain_state_calls=calls(cb,"EFX_Kernel_GrainState")
  ck(len(grain_state_calls)==1 and len(grain_state_calls[0])==12,
     f"{family}: local grain resolver must be called once with its full parameter contract")
  if len(grain_state_calls)==1 and len(grain_state_calls[0])==12:
   grain_args=grain_state_calls[0]
   neutral_grain_texel="float4(0.0,0.0,0.0,0.0)"
   ck(re.sub(r"\s+","",grain_args[-2])==neutral_grain_texel
      and re.sub(r"\s+","",grain_args[-1])==neutral_grain_texel
      and not re.search(r"EFX_Kernel_Texel\s*\(\s*(?:10|11)\s*\)",cb),
      f"{family}: redundant Framework grain-control fetches must stay absent")
  scoped=calls(cb,"EFX_Kernel_DebandDitherScoped");ck(bool(scoped),f"{family}: no region-scoped local DD call")
  for aa in scoped:
   scope=re.sub(r"\s+","",aa[-1]) if aa else ""
   if scope=="ddScope":
    # Single-site stage: the scope argument is the resolved ddScope local;
    # read its definition so the region/presence contract still holds.
    dm=re.search(r"const float ddScope = ([^;]+);",cb)
    scope=re.sub(r"\s+","",dm.group(1)) if dm else ""
   ck("region" in scope and presence.lower() in scope.lower(),f"{family}: DD scope must combine region and {presence}: {scope}")
   ck(scope not in ("1","1.0","1.0f"),f"{family}: local DD cannot be full-screen")
  composite_scopes=calls(cb,"EFX_CompositeScoping")
  # Every Color-family composite resolves presence through the one shared
  # helper; no effect keeps an inline copy of the region/grain rule.
  ck(len(composite_scopes)==1,f"{family}: composite scoping must be resolved exactly once")
  if len(composite_scopes)==1:
    scope_args=composite_scopes[0]
    ck(len(scope_args)==7 and presence.lower() in scope_args[3].lower(),
       f"{family}: composite presence must use {presence}")
    ck(len(scope_args)==7 and re.sub(r"\s+","",scope_args[6])=="grainPresence",
       f"{family}: composite scoping must return the shared grainPresence value")
  dd_prefix="EFX_"+stem+"_"
  dd_preview=f"const bool ddFrameworkPreview = !{dd_prefix}OverrideDD"
  dd_local_global=f"const bool ddLocalGlobalSampling = {dd_prefix}OverrideDD"
  dd_preview_match=re.search(r"const bool ddFrameworkPreview = ([^;]+);",cb,re.S)
  dd_local_match=re.search(r"const bool ddLocalGlobalSampling = ([^;]+);",cb,re.S)
  ck(dd_preview in cb and dd_local_global in cb
     and dd_preview_match is not None and "EFX_FWActive" not in dd_preview_match.group(1)
     and dd_local_match is not None and "EFX_FWActive" not in dd_local_match.group(1)
     and f"clamp({dd_prefix}DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL" in cb
     and "float4 EFX_FW4 = (ddFrameworkPreview || ddLocalGlobalSampling)" in cb
     and "float4 EFX_FW5 = ddFrameworkPreview" in cb,
     f"{family}: DD fetches must preserve local Global and diagnostic fallback semantics independently of the Framework active sentinel")
  grain_calls=calls(cb,"EFX_Kernel_FilmGrainDelta")
  ck(len(grain_calls)==1,f"{family}: local film grain must be resolved exactly once")
  if len(grain_calls)==1:
   grain_args=grain_calls[0]
   ck(len(grain_args)==7 and re.sub(r"\s+","",grain_args[4])=="grainPresence",
      f"{family}: local film grain must use contribution-scoped grainPresence")
  if master:
   # Two accepted forms: the early-return bypass block, or the single-exit
   # composite where the master gate skips the kernel body ([branch] if
   # (!bypass)) and the hoisted presence/region locals stay at zero so the
   # scoped local DD stage is a no-op on the untouched source.
   m=re.search(rf"if\s*\(\s*!{master}\s*\(\)",cb);bp=body(cb,cb.find("{",m.end())) if m else None
   single=re.search(rf"const bool bypass = !{master}\(\) && !\(debugMode >= \d+ && debugMode <= \d+\);",cb)
   single_ok=single is not None and "[branch] if (!bypass)" in cb and bool(presence) and f"float {presence} = 0.0;" in cb and "float4 finalColor = src;" in cb
   ck(bp is not None or single_ok,f"{family}: missing zero-contribution fast path")
   if bp is not None:
    ck("EFX_Kernel_DebandDitherScoped" not in bp,f"{family}: local DD must be absent in zero-contribution fast path")
   if single_ok:
    ck(bp is None and "EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx)" not in cb,
       f"{family}: single-exit composite must not keep a duplicate bypass compositor")
   prefix="EFX_Bloom" if family=="Bloom" else "EFX_Diffusion"
   if bp is not None:
    ck(f"!{prefix}_OverrideDD" in bp and "EFX_Kernel_DebandDither(" in bp,f"{family}: Framework DD preview must remain unscoped only with local override off")
   else:
    # Single-exit composite with the single-site DD stage: one scoped call
    # covers every override state, and the full-frame preview is reachable
    # only through the override-off ddPreview term of the scope expression.
    ck(f"const bool ddPreview = (debugMode >= 9 && debugMode <= 11);" in cb
       and f"const float ddScope = {prefix}_OverrideDD ? saturate(region * {presence}) : (ddPreview ? 1.0 : 0.0);" in cb
       and "EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, ddScope)" in cb,
       f"{family}: Framework DD preview must remain unscoped only with local override off")
 for family,expected_pool in POOL.items():
  effect_path=root/f"Shaders/EchelonFX/Color/EchelonFX_{family}.fx"
  effect_source=strip(effect_path.read_text(encoding="utf-8"))
  for n,want in expected_pool.items():
   ck(pool(effect_source,n) is want,
      f"{family}: pooled policy for {n} must be {str(want).lower()}")
 policy_path=root/"Shaders/EchelonFX/resource-policy.json"
 try:
  resource_policy=json.loads(policy_path.read_text(encoding="utf-8"))
  resource_effects={item.get("id"):item for item in resource_policy.get("effects",[]) if isinstance(item,dict)}
 except (OSError,json.JSONDecodeError):
  resource_effects={}
  ck(False,"Color resources: resource-policy.json must be readable JSON")
 for family,expected_pool in POOL.items():
  policy_effect=resource_effects.get("EchelonFX_"+family)
  ck(policy_effect is not None,
     f"{family}: resource-policy entry must exist")
  if policy_effect is None:
   continue
  resource_textures={item.get("name"):item for item in policy_effect.get("textures",[]) if isinstance(item,dict)}
  ck(set(resource_textures)==set(expected_pool),
     f"{family}: resource-policy texture inventory must match the shader-owned intermediate targets")
  for name,want in expected_pool.items():
   item=resource_textures.get(name)
   ck(item is not None and item.get("pooled") is want,
      f"{family}: resource-policy pooling for {name} must match the shader's {str(want).lower()} declaration")
 if "ColorTone" in S:
  ct=strip((root/"Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx").read_text(encoding="utf-8"))
  tonemap=fn(ct,"EFX_ColorTone_ToneMap") or ""
  ck("if (op == 2 || op == 4 || op == 6 || op == 7 || op == 8)" in tonemap
     and "y = EFX_ColorTone_PBRNeutral(x);" in tonemap
     and "xScene" not in tonemap,
     "ColorTone: PBR Neutral must share the middle-gray key and white-point staging of the other operators")
  ck("SDR tone-mapping uses gamma-2.2 unless Exact sRGB Transfer" in ct
     and "Oklab/Lab keep exact SDR transfer." in ct
     and "tone curves receive encoded data, while AgX assumes" in ct,
     "ColorTone: tone-map tooltip must distinguish its SDR option, Oklab/Lab transfer and PQ/HLG behavior")
  tm_order=["Off","Reinhard","Extended Reinhard","Filmic Shoulder",
            "ACES-Fit Approximation","Parametric Filmic","AgX (Base)","Piecewise Filmic",
            "Khronos PBR Neutral"]
  tm_ids={0:0,1:2,2:3,3:1,4:4,5:5,6:6,7:7,8:8}
  tm_dispatch=fn(ct,"EFX_ColorTone_ToneMap") or ""
  ck(items(ct,"EFX_ColorTone_TMOperator")==tm_order
     and stable(ct,"EFX_ColorTone_TMOperator_Stable")==tm_ids
     and "y = x / (1.0 + x);" in tm_dispatch
     and "y = x * (1.0 + x / (wp * wp)) / (1.0 + x);" in tm_dispatch
     and "EFX_ColorTone_Hable(x, 0.22, 0.30, 0.10, 0.20, 0.01, 0.30)" in tm_dispatch,
     "ColorTone: tone-operator UI order and stable IDs must route Reinhard, Extended Reinhard and Filmic Shoulder to their intended curves")
  hsv=fn(ct,"EFX_ColorTone_RgbToHsv") or ""
  ck("h6 = (c.g - c.b) / chroma;" in hsv
     and "if (h6 < 0.0) h6 += 6.0;" in hsv
     and "frac((c.g - c.b) / chroma)" not in hsv,
     "ColorTone: RGB-to-HSV must wrap negative red-sector hues into the magenta range")
  piecewise=fn(ct,"EFX_ColorTone_Piecewise") or ""
  ck("float shldrStr = max(EFX_ColorTone_PiecewiseShoulderStrength, 0.0);" in piecewise
     and "float shldrExponent = (shldrStr > 0.0) ? shldrStr : 1.0;" in piecewise
     and "pow(1.0 - saturate(t), shldrExponent)" in piecewise
     and "max(EFX_ColorTone_PiecewiseShoulderStrength, 0.01)" not in piecewise,
     "ColorTone: zero Piecewise Filmic shoulder strength must retain the linear shoulder; positive values preserve the power curve")
  apply=fn(ct,"EFX_ColorTone_ApplyLUT") or ""
  fetch=fn(ct,"EFX_ColorTone_LUTFetch") or ""
  fetch_calls=calls(apply,"EFX_ColorTone_LUTFetch")
  ck("EFX_ColorTone_LUTInterpolation == 1 || sharpened" in apply and "q = max(q, 1)" in apply,
     "ColorTone: Sharpened must use a trilinear tier, including at Performance")
  ck(any(args and args[-1]=="false" for args in fetch_calls) and any(args and args[-1]=="true" for args in fetch_calls),
     "ColorTone: Sharpened must mix distinct trilinear and nearest-voxel samples")
  ck("EFX_Catalog_LUTSampleDirect(color, profile, quality, nearestSample)" in fetch
     and "EFX_Catalog_LUTSample(color, profile, quality, nearestSample)" in fetch,
     "ColorTone: nearest sampling must reach both catalog storage backends")
  catalog_path=root/"Shaders/EchelonFX/Catalogs/EchelonFX_LUTCatalog.fxh"
  generator_path=root/"qa/plugins/tools/reshade-shader-harness/tools/native/efx_catalog/efx_catalog.c"
  if catalog_path.is_file() and generator_path.is_file():
   catalog=catalog_path.read_text(encoding="utf-8")
   generator=generator_path.read_text(encoding="utf-8")
   for signature in (
    "float3 EFX_Catalog_LUTSample(float3 inputColor, uint profile, int quality, bool nearestOverride)",
    "float3 EFX_Catalog_LUTSampleDirect(float3 inputColor, uint profile, int quality, bool nearestOverride)"):
    ck(signature in catalog,f"ColorTone: generated catalog is missing {signature}")
    ck(signature in generator,f"ColorTone: generator is missing {signature}")
   ck("nearestOverride" in catalog and "nearestOverride" in generator,
      "ColorTone: nearest sampling must propagate through generated dispatch")
 linear_hdr_path=root/"Shaders/EchelonFX/Core/EchelonFX_LinearHDR.fxh"
 ck(linear_hdr_path.is_file(),"shared LinearHDR helper missing")
 if linear_hdr_path.is_file():
  linear_hdr=linear_hdr_path.read_text(encoding="utf-8")
  linear_src=strip(linear_hdr)
  to_linear=fn(linear_src,"EFX_ToLinearHDR") or ""
  from_linear=fn(linear_src,"EFX_FromLinearHDR") or ""
  to_exact=fn(linear_src,"EFX_ToLinearHDRExactSRGB") or ""
  from_exact=fn(linear_src,"EFX_FromLinearHDRExactSRGB") or ""
  ck("uniform bool EFX_LinearHDR_ExactSRGB" not in linear_hdr,
     "LinearHDR: shared conversion include must not expose an unused global UI control")
  ck("pow(max(c, 0.0), 2.2)" in to_linear
     and "EFX_LinearHDR_ExactSRGB" not in to_linear,
     "LinearHDR: legacy SDR decode must preserve the gamma-2.2 behavior")
  ck("pow(max(c, 0.0), 1.0 / 2.2)" in from_linear
     and "EFX_LinearHDR_ExactSRGB" not in from_linear,
     "LinearHDR: legacy SDR encode must preserve the gamma-2.2 behavior")
  ck("#if EFX_BUFFER_IS_HDR" in to_exact and "return EFX_SRGBToLinear(c);" in to_exact
     and "#if EFX_BUFFER_IS_HDR" in from_exact and "return EFX_LinearToSRGB(c);" in from_exact,
     "LinearHDR: exact transfer helpers must preserve HDR identity and provide exact SDR conversion")
  ck("float3 EFX_SRGBToLinear(float3 encoded)" in linear_hdr
     and "sign(max(c - 0.04045, 0.0))" in linear_hdr
     and "float3 EFX_LinearToSRGB(float3 linearRGB)" in linear_hdr
     and "sign(max(c - 0.0031308, 0.0))" in linear_hdr,
     "LinearHDR: shared exact sRGB helpers must use inclusive linear branches at both breakpoints")
  option_specs=(
   ("Bloom","Shaders/EchelonFX/Color/EchelonFX_Bloom.fx","EFX_Bloom_ExactSRGB","EFX_Bloom_ToLinearHDR","EFX_Bloom_FromLinearHDR","Color Management",True),
   ("HDR","Shaders/EchelonFX/Color/EchelonFX_HDR.fx","EFX_HDR_ExactSRGB","EFX_HDR_ToLinearHDR","EFX_HDR_FromLinearHDR","HDR",False),
   ("ColorTone","Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx","EFX_ColorTone_ExactSRGB","EFX_ColorTone_ToLinearHDR","EFX_ColorTone_FromLinearHDR","Tone Mapping",False))
  for effect,path_name,option,to_name,from_name,expected_category,category_closed in option_specs:
   option_src=(root/path_name).read_text(encoding="utf-8")
   option_code=strip(option_src)
   to_wrapper=fn(option_code,to_name) or ""
   from_wrapper=fn(option_code,from_name) or ""
   declaration_start=option_src.find(f"uniform bool {option} <")
   declaration_end=option_src.find("> = false;", declaration_start)
   declaration_text=option_src[declaration_start:declaration_end] if declaration_start >= 0 and declaration_end > declaration_start else ""
   has_category_close="ui_category_closed = 1;" in declaration_text
   declaration=(declaration_start >= 0 and declaration_end > declaration_start
                and 'ui_label = "Exact sRGB Transfer"' in declaration_text
                and f'ui_category = "{expected_category}"' in declaration_text
                and has_category_close == category_closed)
   to_wrapper_start=option_src.find(f"float3 {to_name}(", declaration_end)
   from_wrapper_start=option_src.find(f"float3 {from_name}(", declaration_end)
   ck(declaration and to_wrapper_start > declaration_end and from_wrapper_start > declaration_end,
      f"{effect}: Exact sRGB must be collapsed by default and declared before wrappers reference it")
   ck(declaration,
      f"{effect}: exact sRGB option must be effect-local, disabled by default, and in its owning UI group")
   if effect == "HDR":
    adaptation_pos=option_src.find('ui_label = "Local Adaptation"')
    subgroup_pos=option_src.find("uniform int EFX_HDR_HighlightShadowHeader")
    ck(adaptation_pos >= 0 and adaptation_pos < declaration_start < subgroup_pos,
       "HDR: Exact sRGB Transfer must follow Local Adaptation and precede the first HDR subgroup")
   elif effect == "ColorTone":
    final_shared_pos=option_src.find('ui_label = "Highlight Desaturation"')
    subgroup_pos=option_src.find("uniform int EFX_ColorTone_TMParametricHeader")
    ck(final_shared_pos >= 0 and final_shared_pos < declaration_start < subgroup_pos,
       "ColorTone: Exact sRGB Transfer must follow the final shared Tone Mapping control and precede its first subgroup")
   ck(f"{option} ?" in to_wrapper and "EFX_ToLinearHDRExactSRGB(c)" in to_wrapper
      and "EFX_ToLinearHDR(c)" in to_wrapper,
      f"{effect}: local sRGB option must select exact SDR decode or the legacy path")
   ck(f"{option} ?" in from_wrapper and "EFX_FromLinearHDRExactSRGB(c)" in from_wrapper
      and "EFX_FromLinearHDR(c)" in from_wrapper,
      f"{effect}: local sRGB option must select exact SDR encode or the legacy path")
  diff_ui=(root/"Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx").read_text(encoding="utf-8")
  ck("Exact sRGB Transfer" not in diff_ui and "EFX_LinearHDR_ExactSRGB" not in diff_ui,
     "Diffusion: do not expose the unused exact sRGB working-domain option")
 ct_raw=(root/"Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx").read_text(encoding="utf-8")
 film_header=ct_raw.find('ui_text = "\\nLUTs : Film Look"')
 film_look=ct_raw.find("uniform int EFX_ColorTone_FilmLook <")
 film_strength=ct_raw.find("uniform float EFX_ColorTone_FilmLookStrength <")
 lut_source=ct_raw.find("uniform int EFX_ColorTone_LUTSource <")
 tone_mapping=ct_raw.find("uniform int EFX_ColorTone_TMOperator <")
 film_controls=ct_raw[film_look:ct_raw.find("uniform float EFX_ColorTone_Contrast <",film_look)]
 film_look_end=ct_raw.find("> = 0;",film_look)
 film_strength_end=ct_raw.find("> = 0.75;",film_strength)
 film_look_tip=ct_raw[film_look:film_look_end]
 film_strength_tip=ct_raw[film_strength:film_strength_end]
 film_header_tip=ct_raw[film_header:film_look]
 ck("after optional analytical grading" in film_header_tip
    and "before gamut compression (when active)" in film_header_tip
    and "general LUT stage" in film_header_tip,
    "ColorTone: Film Look tooltip must place the stage after grading and before optional gamut compression and the general LUT")
 ck("-> optional analytical grading -> Film Look -> optional\n// gamut mapping -> general LUT" in ct_raw,
    "ColorTone: processing-order comments must match the Film Look-before-gamut shader sequence")
 ck(lut_source >= 0 and film_header > lut_source and film_header < film_look < film_strength < tone_mapping
    and 'ui_category = "LUTs"' in film_controls
    and "dedicated LUT atlas" in ct_raw[max(0,film_header-400):film_look],
    "ColorTone: Film Look and Film Look Strength must follow LUT catalog controls inside the LUTs : Film Look subgroup")
 ck("LUT-Only" in film_look_tip and "Custom Pipeline" in film_look_tip
    and "independently of Enable Color Grading" in film_look_tip
    and "only in Custom Pipeline while Enable Color Grading is on" not in film_strength_tip
    and "LUT-Only" in film_strength_tip and "Custom Pipeline" in film_strength_tip
    and "independently of Enable Color Grading" in film_strength_tip,
    "ColorTone: Film Look tooltips must state both implementations are independent of Enable Color Grading")

 grade_body=block(ct_raw,r"float3\s+EFX_ColorTone_Grade\s*\([^)]*\)\s*\{") or ""
 pixel_body=fn(ct_raw,"EFX_ColorTone_Pixel") or ""
 film_apply=pixel_body.find("postFilmLook = EFX_ColorTone_FilmLookTransform(filmInput, EFX_ColorTone_FilmLook);")
 grade_call=pixel_body.find("postGrade = EFX_ColorTone_Grade(tmClamped);")
 gamut_call=pixel_body.find("postGamut = EFX_ColorTone_GamutCompress(postFilmLook);")
 lut_call=pixel_body.find("postLUT = EFX_ColorTone_ApplyLUT(postGamut, quality);")
 film_gate=pixel_body.find("if (EFX_ColorTone_FilmLook != 0 && EFX_ColorTone_FilmLookStrength > 0.0)")
 impl_gate=pixel_body.find("if (EFX_ColorTone_Implementation != 0)")
 ck("FilmLook" not in grade_body and "filmDelta" not in grade_body,
    "ColorTone: Film Look must be outside the analytical grading function")
 ck(impl_gate >= 0 and impl_gate < grade_call < film_gate
    and film_apply > film_gate and film_apply < gamut_call < lut_call
    and "EFX_ColorTone_UseColorGrading" not in pixel_body[film_gate:gamut_call],
    "ColorTone: Film Look must run independently between optional grading and the general LUT in both active implementations")
 idle_start=pixel_body.find("const bool filmLookIdle")
 idle_end=pixel_body.find("const bool ctNeutral",idle_start)
 idle_logic=pixel_body[idle_start:idle_end]
 ck(idle_start >= 0 and "filmLookIdle && generalLUTIdle" in idle_logic
    and idle_logic.count("filmLookIdle") >= 2,
    "ColorTone: Film Look activity must prevent the neutral-composite bypass in both active implementations")

 core_kernel=(root/"Shaders/EchelonFX/Core/EchelonFX_Kernel.fxh").read_text(encoding="utf-8")
 pick_f=fn(core_kernel,"EFX_Kernel_PickF") or ""
 pick_i=fn(core_kernel,"EFX_Kernel_PickI") or ""
 ck("return useLocal ? localValue : (frameworkActive ? globalValue : fallback);" in pick_f
    and "return useLocal ? localValue : (frameworkActive ? globalValue : fallback);" in pick_i,
    "shared overrides: disabled local overrides must resolve Framework values, then framework-off fallbacks")
 grain_source=(root/"Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh").read_text(encoding="utf-8")
 grain_delta=fn(grain_source,"EFX_Kernel_FilmGrainDelta") or ""
 ck(not has_stale_comment(grain_source),
    "shared film grain: remove obsolete tier-planning and future-contract comments")
 exposure_source=(root/"Shaders/EchelonFX/Core/EchelonFX_ExposureMetering.fxh").read_text(encoding="utf-8")
 ck(not has_stale_comment(exposure_source),
    "shared exposure metering: remove obsolete tier-planning and pinned-contract comments")
 ck("overrideGrain && debugMode < 6" in grain_delta
    and "presence <= 0.0" in grain_delta
    and "delta *= saturate(presence)" in grain_delta,
    "shared film grain: local synthesis must be skipped at zero presence and weighted by the contribution region")
 core_gather=(root/"Shaders/EchelonFX/Core/EchelonFX_GatherKernels.fxh").read_text(encoding="utf-8")
 ck("const int ringCount = clamp(quality, 0, 3) + 1;" in core_gather
    and "for (int ring = 0; ring < ringCount; ++ring)" in core_gather
    and "if (ring == 0 || ring <= quality)" not in core_gather,
    "shared gather: quality must bound the rolled ring loop")

 diff_source=(root/"Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx").read_text(encoding="utf-8")
 diff_threshold_ui=(annotation(diff_source,"EFX_Diffusion_Threshold") or "").lower()
 diff_shadow_ui=(annotation(diff_source,"EFX_Diffusion_ShadowVeil") or "").lower()
 ck("all four diffusion styles" in diff_threshold_ui
    and "highlight key" in diff_threshold_ui
    and "separate halation stage uses its own knee ramp" in diff_threshold_ui,
    "Diffusion: Threshold tooltip must describe its shared highlight key and separate Halation ramp")
 ck("pro-mist / soft fx" in diff_shadow_ui
    and "black pro-mist" in diff_shadow_ui
    and "vintage film halation" in diff_shadow_ui
    and "optical printing" in diff_shadow_ui
    and "tight-wash residual" in diff_shadow_ui
    and "does not use this" not in diff_shadow_ui,
    "Diffusion: Shadow Veil tooltip must identify every consuming implementation (Optical Printing Glow residual mapping included)")
 diff_knee_ui=(annotation(diff_source,"EFX_Diffusion_Knee") or "").lower()
 diff_veil_gamma=fn(strip(diff_source),"EFX_Diffusion_VeilGamma") or ""
 ck("all four diffusion styles" in diff_threshold_ui
    and "veil gamma from 0.6 to 3.0" in diff_threshold_ui
    and "separate halation stage uses its own knee ramp" in diff_threshold_ui
    and "lerp(0.6, 3.0, saturate(EFX_Diffusion_Threshold / 2.0))" in diff_veil_gamma,
    "Diffusion: Threshold tooltip and implementation must include the shared veil-gamma mapping")
 ck("core highlight-key transition" in diff_knee_ui
    and "separate halation bright-mass ramp" in diff_knee_ui
    and "max(EFX_Diffusion_Knee, 0.05)" in diff_source,
    "Diffusion: Knee tooltip must describe both ramps and their minimum width")
 diff_master=fn(strip(diff_source),"EFX_Diffusion_MasterActive") or ""
 ck("EFX_Diffusion_Amount > 0.0" in diff_master
    and "EFX_Diffusion_UseHalation && EFX_Diffusion_HalationStrength > 0.0" in diff_master
    and "EFX_Diffusion_Strength > 0.0" in diff_master
    and "EFX_Diffusion_Intensity > 0.0" in diff_master,
    "Diffusion: master activity must bypass all work when both wide glow and halation stages are inactive")
 ck("for (int gatherIndex = 0; gatherIndex < gatherCount; ++gatherIndex)" in diff_source
    and "if (gatherIndex < gatherCount)" not in diff_source
    and "for (int channel = 0; channel < halationGatherCount; ++channel)" in diff_source
    and "if (channel < halationGatherCount)" not in diff_source,
    "Diffusion: active gather counts must bound rolled sampling loops")
 hdr_path=root/"Shaders/EchelonFX/Color/EchelonFX_HDR.fx"
 hdr_raw=hdr_path.read_text(encoding="utf-8")
 hdr_source=strip(hdr_raw)
 ck("SDR uses gamma-2.2 unless Exact sRGB Transfer is enabled." in hdr_source
     and "scRGB remains linear; PQ/HLG stay encoded" in hdr_source,
     "HDR: implementation tooltip must describe the optional SDR transfer and encoded PQ/HLG path")
 ck('../Core/EchelonFX_Motion.fxh' not in hdr_raw and 'EFX_Motion_' not in hdr_raw,
    "HDR: remove the unused motion-vector dependency")
 norm_stats=fn(hdr_source,"EFX_HDR_NormStatsPS") or ""
 norm_adapt=fn(hdr_source,"EFX_HDR_NormAdaptPS") or ""
 norm_store=fn(hdr_source,"EFX_HDR_NormStorePS") or ""
 norm_stats_signature=re.search(
     r"\bvoid\s+EFX_HDR_NormStatsPS\s*\(([^)]*)\)",hdr_source,re.S)
 norm_store_signature=re.search(
     r"\bvoid\s+EFX_HDR_NormStorePS\s*\(([^)]*)\)",hdr_source,re.S)
 norm_stats_parameters=norm_stats_signature.group(1) if norm_stats_signature else ""
 norm_store_parameters=norm_store_signature.group(1) if norm_store_signature else ""
 ck("for (int y = 0; y < grid; ++y)" in hdr_source
    and "for (int x = 0; x < grid; ++x)" in hdr_source
    and "if (y < grid)" not in hdr_source
    and "if (x < grid)" not in hdr_source,
    "HDR metering: active grid bounds must drive the sampling loops")
 ck("const int taps = clamp(1 + max(quality, 0), 1, 4);" in norm_stats
    and "for (int ty = 0; ty < taps; ++ty)" in norm_stats
    and "for (int tx = 0; tx < taps; ++tx)" in norm_stats
    and "if (ty < taps)" not in norm_stats
    and "if (tx < taps)" not in norm_stats
    and norm_stats.count("EFX_SampleColor(cellUV)") == 1
    and "minBounds = min(minBounds, sampleValue);" in norm_stats
    and "maxBounds = max(maxBounds, sampleValue);" in norm_stats
    and "minOutput = float4(0.0, 0.0, 0.0, 1.0);" in norm_stats
    and "maxOutput = float4(1.0, 1.0, 1.0, 1.0);" in norm_stats
    and "minOutput : SV_Target0" in norm_stats_parameters
    and "maxOutput : SV_Target1" in norm_stats_parameters
    and "EFX_Kernel_Texel(1)" not in norm_stats,
    "HDR normalization: one bounded source traversal must produce both identity-safe min/max MRT outputs")
 ck("EFX_HDR_NormHistoryMinSampler" in norm_adapt
    and "EFX_HDR_NormHistoryMaxSampler" in norm_adapt
    and "EFX_HDR_PreviousExposureTag()" in norm_adapt
    and "EFX_HDR_PreviousExposureEpoch()" in norm_adapt
    and "for (int y = 0; y < 32; ++y)" in norm_adapt
    and "for (int x = 0; x < 32; ++x)" in norm_adapt
    and "currentMin = min(currentMin, minSample);" in norm_adapt
    and "currentMax = max(currentMax, maxSample);" in norm_adapt
    and "minOutput = float4(adaptedMin, EFX_HDR_CurrentExposureTag());" in norm_adapt
    and "maxOutput = float4(adaptedMax, EFX_HDR_CurrentExposureEpoch());" in norm_adapt,
    "HDR normalization: paired temporal reduction must preserve both bounds and their frame tag/epoch histories")
 ck("EFX_HDR_NormAdaptedMinSampler" in norm_store
    and "EFX_HDR_NormAdaptedMaxSampler" in norm_store
    and "historyMin : SV_Target0" in norm_store_parameters
    and "historyMax : SV_Target1" in norm_store_parameters,
    "HDR normalization: one MRT store must persist both adapted bound histories")
 ck("RenderTarget0 = EFX_HDR_NormMinTex;" in hdr_raw
    and "RenderTarget1 = EFX_HDR_NormMaxTex;" in hdr_raw
    and "RenderTarget0 = EFX_HDR_NormAdaptedMinTex;" in hdr_raw
    and "RenderTarget1 = EFX_HDR_NormAdaptedMaxTex;" in hdr_raw
    and "RenderTarget0 = EFX_HDR_NormHistoryMinTex;" in hdr_raw
    and "RenderTarget1 = EFX_HDR_NormHistoryMaxTex;" in hdr_raw,
    "HDR normalization: each paired MRT output must be bound to its matching min/max texture")
 d3d9_legacy=re.search(r"#if\s+EFX_API_D3D9([\s\S]*?)#else",hdr_raw)
 ck(d3d9_legacy is not None
    and "float4 EFX_HDR_NormMinPS(" in hdr_source
    and "float4 EFX_HDR_NormMaxPS(" in hdr_source
    and "float4 EFX_HDR_NormAdaptMinPS(" in hdr_source
    and "float4 EFX_HDR_NormAdaptMaxPS(" in hdr_source
    and "float4 EFX_HDR_NormStoreMinPS(" in hdr_source
    and "float4 EFX_HDR_NormStoreMaxPS(" in hdr_source
    and "RenderTarget1" not in (d3d9_legacy.group(1) if d3d9_legacy else ""),
    "HDR normalization: D3D9 must retain its complete single-target fallback")
 quality_scale=(root/"Shaders/EchelonFX/Core/EchelonFX_QualityScaling.fxh").read_text(encoding="utf-8")
 ck(all(token in quality_scale for token in (
  "(quality == 0) ? 0.75", "(quality == 2) ? 1.25",
  "(quality == 3) ? 1.50", "1.0;                   // Balanced")),
    "quality scaling: Performance/Balanced/Quality/Ultra must use the ordered 0.75/1.0/1.25/1.50 radius ladder")

 bloom_source=strip((root/"Shaders/EchelonFX/Color/EchelonFX_Bloom.fx").read_text(encoding="utf-8"))
 bloom_quality_annotation=(annotation(bloom_source,"EFX_Bloom_Quality") or "").lower()
 ck("dual-filter keeps" in bloom_quality_annotation
    and "four-tap pattern" in bloom_quality_annotation
    and "separable blur modes" in bloom_quality_annotation,
    "Bloom: Quality tooltip must distinguish fixed-tap Dual-Filter sampling from quality-scaled separable modes")
 bloom_curve_tip=(annotation(bloom_source,"EFX_Bloom_CurveSpread") or "").lower()
 bloom_curve_tip=re.sub(r"[\s\"]+", " ", re.sub(r"\\n", " ", bloom_curve_tip)).strip()
 ck("multi-scale and hdr highlight bloom" in bloom_curve_tip
    and "orton glow" in bloom_curve_tip
    and "dual-filter" in bloom_curve_tip
    and "fixed blends" not in bloom_curve_tip,
    "Bloom: Curve Spread tooltip must identify every consuming implementation (Orton and Dual-Filter mappings included)")
 bloom_spectral_decl=re.search(r"uniform float EFX_Bloom_SpectralSpread\s*<[^>]*ui_label = \"Spectral Spread\"[^>]*ui_min = 0\.0;[^>]*ui_max = 1\.0;[^>]*>\s*=\s*0\.0\s*;", bloom_source, re.S)
 bloom_spectral_tip=re.sub(r"[\s\"]+", " ", re.sub(r"\\n", " ", (annotation(bloom_source,"EFX_Bloom_SpectralSpread") or "").lower())).strip()
 ck(bloom_spectral_decl is not None
    and "lens dispersion" in bloom_spectral_tip and "no extra samples" in bloom_spectral_tip
    and "float3 EFX_Bloom_ScaleWeights(float spread, float mean)" in bloom_source
    and "[flatten] if (EFX_Bloom_SpectralSpread > 0.0)" in bloom_source
    and "(EFX_Bloom_Implementation == 1 && EFX_Bloom_SpectralSpread > 0.0)" in bloom_source,
    "Bloom: Spectral Spread must be an opt-in lens-dispersion control wired through per-channel scale weights with Dual-Filter opting into the wide scale")
 bloom_edge_tip=(annotation(bloom_source,"EFX_Bloom_EdgeProtection") or "").lower()
 ck("color-dissimilar taps" in bloom_edge_tip and "firefly" in bloom_edge_tip,
    "Bloom: Edge Protection tooltip must describe both edge rejection and firefly suppression")
 ck("uses gamma-2.2 for SDR unless Exact sRGB Transfer is on;" in bloom_source
     and "scRGB is linear and PQ/HLG remain encoded" in bloom_source,
     "Bloom: threshold tooltip must describe the optional exact SDR transfer and encoded PQ/HLG path")
 
 bloom_extract=fn(bloom_source,"EFX_Bloom_Extract") or ""
 ck("const float threshold = (EFX_Bloom_Implementation == 2) ? 0.0 : EFX_Bloom_Threshold;" in bloom_extract
    and "EFX_BrightPass(c, threshold, EFX_Bloom_Knee, EFX_Bloom_MaxBrightness)" in bloom_extract,
    "Bloom Orton: threshold-free full-scene extraction must bypass the highlight threshold and knee")
 bloom_composite=fn(bloom_source,"EFX_Bloom_CompositePS") or ""
 ck("float bloomPresence = 0.0;" in bloom_composite
    and "bloomPresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);" in bloom_composite
    and "max(bloom.r, max(bloom.g, bloom.b)) * 4.0" not in bloom_composite,
    "Bloom: local overrides must use the visible post-master frame delta, not the intermediate glow")
 bloom_taps=fn(bloom_source,"EFX_Bloom_LineTaps") or ""
 bloom_header=bloom_source.find("uniform int EFX_Bloom_GlowBodyHeader")
 bloom_radius=bloom_source.find("uniform float EFX_Bloom_Radius")
 bloom_symmetric=bloom_source.find("uniform bool EFX_Bloom_SymmetricKernel")
 bloom_blur=bloom_source.find("uniform float EFX_Bloom_BlurIntensity")
 ck(0 <= bloom_header < bloom_radius < bloom_symmetric < bloom_blur,
    "Bloom: symmetric sampling option must be grouped with Glow Body controls after Radius and before Blur Intensity")
 ck(all(re.search(pattern,bloom_taps) for pattern in (
  r"if\s*\(\s*quality\s*>=\s*1\s*\)",
  r"if\s*\(\s*quality\s*>=\s*2\s*\)",
  r"if\s*\(\s*quality\s*>=\s*3\s*\)",
  r"axis\s*\*\s*3\.0", r"axis\s*\*\s*4\.0",
  r"axis\s*\*\s*5\.0", r"axis\s*\*\s*6\.0",
  r"axis\s*\*\s*7\.0")),
    "Bloom: separable kernel must increase its sampling footprint at each higher quality tier")
 ck(all((f"EFX_Bloom_WeightTap(src, uv,  offset{i}, weight{i}," in bloom_taps
         and f"EFX_Bloom_WeightTap(src, uv, -offset{i}, weight{i}," in bloom_taps)
        for i in range(1, 8)),
    "Bloom: every Gaussian radius must sample mirrored positive/negative offsets with equal weights")
 symmetric_match=re.search(r"if\s*\(\s*EFX_Bloom_SymmetricKernel\s*\)\s*\{",bloom_taps)
 symmetric=body(bloom_taps,bloom_taps.find("{",symmetric_match.start())) if symmetric_match else None
 after_symmetric=bloom_taps[symmetric_match.end():] if symmetric_match else ""
 else_match=re.search(r"\belse\s*\{",after_symmetric)
 legacy=body(after_symmetric,after_symmetric.find("{",else_match.start())) if else_match else None
 ck(re.search(r"\buniform\s+bool\s+EFX_Bloom_SymmetricKernel\b[\s\S]*?>\s*=\s*false\s*;",bloom_source) is not None
    and symmetric is not None
    and legacy is not None
    and all(f"EFX_Bloom_WeightTap(src, uv,  offset{i}, weight{i}," in symmetric
            and f"EFX_Bloom_WeightTap(src, uv, -offset{i}, weight{i}," in symmetric
            for i in range(1, 8))
    and all(f"axis * {i}.0" in legacy for i in range(1, 8))
    and "-axis" not in legacy and "-offset" not in legacy,
    "Bloom: symmetric tap enhancement must be opt-in with a false default and retain the legacy one-sided path when disabled")
 diff_spacing=fn(strip(diff_source),"EFX_Diffusion_Spacing") or ""
 ck("EFX_QualityScale(quality)" in diff_spacing
    and "clamp(quality, 0, 3) + 1" in core_gather,
    "Diffusion: quality must increase gather radius and active ring count monotonically")
 diff_composite=fn(strip(diff_source),"EFX_Diffusion_CompositePS") or ""
 ck("float diffusionPresence = 0.0;" in diff_composite
    and "diffusionPresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);" in diff_composite
    and "max(diffuseLayer.r, max(diffuseLayer.g, diffuseLayer.b)) * 4.0" not in diff_composite,
    "Diffusion: local overrides must use the visible post-master screen-veil delta, not the gather layer")
 diff_source_tap=fn(strip(diff_source),"EFX_Diffusion_SourceTap") or ""
 ck("return max(c, 0.0);" in diff_source_tap
    and "EFX_Diffusion_HighlightKey" not in diff_source_tap
    and "EFX_Diffusion_Threshold" not in diff_source_tap,
    "Diffusion: source extraction must preserve the scene frame; thresholding belongs after spatial gathering")
 diff_source_pass=fn(strip(diff_source),"EFX_Diffusion_SourcePS") or ""
 ck("EFX_Diffusion_SourceTap(EFX_SampleColor(uv).rgb)" in diff_source_pass,
    "Diffusion: half-resolution source pass must not pre-threshold the scene before the composite gather")
 exposure_stats=fn(hdr_source,"EFX_HDR_ExposureStatistics") or ""
 guided_base=fn(hdr_source,"EFX_HDR_GuidedBasePixel") or ""
 guided_recovery=fn(hdr_source,"EFX_HDR_GuidedRecovery") or ""
 expand=fn(hdr_source,"EFX_HDR_ExpandHighlights") or ""
 hdr_pixel=fn(hdr_source,"EFX_HDR_Pixel") or ""
 ck("float spread = max(analysis.a, 0.0) * exposure;" in guided_recovery
    and "float exposureFloor = 0.25 * exposure;" in guided_recovery
    and "saturate(spread / max(lumaC + exposureFloor, EFX_EPSILON))" in guided_recovery
    and "float spread = max(analysis.a, 0.0);" not in guided_recovery,
    "HDR Guided Recovery: neighborhood spread and its regularizer must share the exposed working domain")
 ck("float4 src = EFX_SampleColor(uv);" in hdr_pixel
    and "src.rgb =" not in hdr_pixel
    and "const float3 defogOffset = EFX_HDR_DefogOffset();" in hdr_pixel
    and "preconditionedSource = defogActive" in hdr_pixel
    and "EFX_HDR_ToLinearHDR(max(preconditionedSource, 0.0))" in hdr_pixel,
    "HDR Defog: preserve the original sampled frame and feed a separate preconditioned source into reconstruction")
 ck("const bool hdrProcessingNeutral = exposureStops == 0.0" in hdr_pixel
    and "const bool hdrNeutral = hdrProcessingNeutral && !defogActive;" in hdr_pixel
    and "postImplDisplay = hdrProcessingNeutral" in hdr_pixel
    and "float region = hdrNeutral ? 0.0 : EFX_Kernel_DepthGate(uv, depthState, 1.0);" in hdr_pixel,
    "HDR Defog: Defog-only output must remain a normal depth-gated contribution instead of entering the neutral full-frame bypass")
 ck("EFX_CompositeScoping(blendMode, opacity, region, hdrPresence," in hdr_pixel
    and "saturate(region * hdrPresence)" in hdr_pixel
    and "hdrNeutral ? 0.0.xxx : EFX_Kernel_FilmGrainDelta" in hdr_pixel,
    "HDR Defog: local blending, Film Grain and Debanding & Dithering must remain contribution-scoped")

 defog_ui=(annotation(hdr_raw,"EFX_HDR_Defog") or "").lower()
 ck("when exposure or reconstruction is enabled" in defog_ui
    and "depth buffer" in defog_ui,
    "HDR Defog: tooltip must state its activation gate and contribution region")
 defog_offset=fn(hdr_source,"EFX_HDR_DefogOffset") or ""
 ck("EFX_HDR_Defog > 0.0" in defog_offset
    and "EFX_HDR_UseExposure || saturate(EFX_HDR_Strength) > 0.0" in defog_offset,
    "HDR Defog: the shared source offset must preserve the existing activation gate")
 ck("EFX_HDR_DefogOffset()" in exposure_stats
    and "EFX_HDR_DefogOffset()" in guided_base
    and "EFX_HDR_DefogOffset()" in expand
    and "EFX_HDR_DefogOffset()" in norm_stats,
     "HDR Defog: metering, guided analysis, highlight peaks and normalization bounds must share one source-domain offset")
 ck("EFX_HDR_ToLinearHDR(EFX_SampleColor(sampleUV).rgb - defogSub)" in exposure_stats
    and "EFX_HDR_ToLinearHDR(EFX_SampleColor(cellUV).rgb - defogSub)" in norm_stats,
    "HDR Defog: statistics must measure the same defogged pre-exposure samples as reconstruction")
 ck("min(8 + 2 * max(quality, 0), 16)" in exposure_stats
    and "for (int y = 0; y < grid; ++y)" in exposure_stats
    and "for (int x = 0; x < grid; ++x)" in exposure_stats,
    "HDR metering: Performance/Balanced/Quality/Ultra must sample an 8/10/12/14 grid")
 ck("clamp(2 + quality, 2, 5)" in guided_base
    and "EFX_QualityScale(quality)" in guided_base
    and "for (int r = 0; r < ringCount; ++r)" in guided_base,
    "HDR Guided Recovery: quality must increase the half-resolution 2/3/4/5-ring estimator")
 ck(all(x in expand for x in (
  "if (quality >= 1 && peakSpacing > 0.0)", "if (quality >= 2 && peakSpacing > 0.0)",
  "if (quality >= 3 && peakSpacing > 0.0)", "ReShade::PixelSize * peakSpacing",
  "ReShade::PixelSize * 2.0 * peakSpacing", "EFX_HDR_PEAK_TAP")),
    "HDR Highlight Expansion: neighborhood headroom sampling must increase 0/4/8/12 taps by quality tier with Local Adaptation as the tap spacing")
 adaptive_norm=fn(hdr_source,"EFX_HDR_AdaptiveNormalization") or ""
 ck("smoothstep(0.0, EFX_HDR_ShadowCeiling, EFX_Luma(x))" in adaptive_norm
    and "saturate(EFX_HDR_ShadowRecovery) * 0.5 * adaptiveShadowMask" in adaptive_norm,
    "HDR Adaptive Normalization: the black-level respect mix must be weighted by the Shadow Recovery Ceiling mask")
 guided_fn=fn(hdr_source,"EFX_HDR_GuidedRecovery") or ""
 ck(hdr_source.count("EFX_HDR_NormStatsNeeded()")==7
    and "return EFX_HDR_MidtoneCastRemoval(x * ratio, exposure);" in guided_fn
    and "return EFX_HDR_MidtoneCastRemoval(x * max(f, 1.0), exposure);" in expand
    and "corrected = EFX_HDR_MidtoneCastRemoval(corrected, exposure);" in adaptive_norm
    and "EFX_HDR_Implementation == 2 || saturate(EFX_HDR_MidtoneCorrection) > 0.0" in hdr_source,
    "HDR Midtone Correction: every implementation must consume the measured cast and the bounds passes must run while the control is above 0")
 if "ColorTone" in S:
  lut_header=(root/"Shaders/EchelonFX/Catalogs/EchelonFX_LUTCatalog.fxh").read_text(encoding="utf-8")
  for marker in (
   "if (quality == 0) result = EFX_Catalog_LUTFetch(",
   "if (quality == 1) result = EFX_Catalog_LUTFetch(",
   "if (quality == 2) result = EFX_Catalog_LUTFetch(",
   "if (quality == 3) result = EFX_Catalog_LUTFetch(",
   "float3 EFX_Catalog_LUTSample(float3 inputColor, uint profile, int quality, bool nearestOverride)",
   "float3 EFX_Catalog_LUTSampleDirect(float3 inputColor, uint profile, int quality, bool nearestOverride)"):
   ck(marker in lut_header,f"ColorTone: generated LUT tier dispatch is missing {marker}")
  ck("17.0" in lut_header and "33.0" in lut_header and "65.0" in lut_header,
     "ColorTone: catalog quality tiers must progress through the available 17/33/65-point LUTs")
  for helper in ("EFX_ColorTone_ToOklabLinear","EFX_ColorTone_FromOklabLinear"):
   ck(helper in ct,f"ColorTone: missing transfer-domain helper {helper}")
  ck("return EFX_SRGBToLinear(displayRGB);" in ct
     and "return EFX_LinearToSRGB(linearRGB);" in ct,
     "ColorTone: Oklab SDR path must use the shared exact sRGB decode/encode helpers")
  ck("(BUFFER_COLOR_SPACE == 2)" in ct and "(BUFFER_COLOR_SPACE >= 3)" in ct,
     "ColorTone: Oklab path must distinguish linear scRGB from PQ/HLG")
  grade=fn(ct,"EFX_ColorTone_Grade") or ""
  tone_stage=fn(ct,"EFX_ColorTone_ToneMapStage") or ""
  ck("float3 linearColor = EFX_ColorTone_ToOklabLinear" in grade
     and "EFX_ColorTone_FromOklabLinear" in grade,
     "ColorTone: grading saturation must transform linear RGB to/from Oklab")
  ck(guarded_sdr_block(grade,(
       "if (EFX_ColorTone_LabA != 0.0 || EFX_ColorTone_LabB != 0.0)",
       "float3 labInput = EFX_ColorTone_ToOklabLinear(max(c, 0.0));",
       "EFX_ColorTone_FromOklabLinear(labOutputLinear)",
       "0.4124564 * labInput.r")),
     "ColorTone: CIE Lab shift must decode SDR sRGB before XYZ and re-encode after; preserve the neutral zero-shift bypass and skip encoded PQ/HLG")
  ck("float3 linearColor = EFX_ColorTone_ToOklabLinear" in tone_stage
     and "EFX_ColorTone_FromOklabLinear" in tone_stage,
     "ColorTone: highlight desaturation must transform linear RGB to/from Oklab")
  ck(guarded_pq_fallback(grade,
       "c = lerp(EFX_Luma(c).xxx, c, sat);",
       "EFX_ColorTone_ToOklabLinear")
     and guarded_pq_fallback(tone_stage,
       "result = lerp(tmSafe, EFX_Luma(tmSafe).xxx, desatAmount);",
       "EFX_ColorTone_ToOklabLinear"),
     "ColorTone: PQ/HLG must use native-domain luminance fallbacks and keep Oklab transforms in the non-PQ/HLG branches")
 fwpath=root/"Shaders/EchelonFX/Core/EchelonFX_Framework.fx";ck(fwpath.is_file(),"Framework source missing")
 if fwpath.is_file():
  fw=strip(fwpath.read_text(encoding="utf-8"));ck("EFX_Framework_DebandDitherPS" in fw,"Framework global DD pass missing");ck("EFX_Framework_GrainPS" in fw,"Framework global grain pass missing")
 return total,bad
def selftest():
 tests=0
 def ok(x,msg):
  nonlocal tests;tests+=1
  if not x:raise AssertionError(msg)
 ok(has_stale_comment("// (updated) - historical note"),"detect stale updated comments")
 ok(has_stale_comment("// the tooltip disclosed this previous fix"),"detect stale fix-history comments")
 ok(has_stale_comment("// Tier 2 wiring: planned optimization"),"detect tier-planning comments")
 ok(has_stale_comment("// contract-required: planned opt-in wiring"),"detect pinned future-contract comments")
 ok(has_stale_comment("// pinned Core API for a future Tier 2 stage"),"detect pinned API planning comments")
 ok(not has_stale_comment("// The history textures persist between frames."),"allow current behavior comments")
 src='technique T { pass A {} pass B {} }';t=block(src,r"\btechnique\s+T\b[^{}]*\{")
 ok(re.findall(r"\bpass\s+(\w+)\s*\{",t)==["A","B"],"pass parser")
 ok(items('uniform int Q < ui_category = "Group"; ui_items = "Performance\\0Balanced\\0Quality\\0Ultra\\0Global\\0"; ui_tooltip = "contains; semicolons"; > = 1;','Q')==QUALITY,"selector parser with multi-property annotation")
 ok(annotation('uniform float F < ui_tooltip = "float slider"; > = 0.0;','F') is not None,"float control annotation parser")
 ok(annotation('uniform float3 C < ui_tooltip = "vector control"; > = float3(0.0,0.0,0.0);','C') is not None,"vector control annotation parser")
 ok(annotation('uniform bool B < ui_tooltip = "boolean control"; > = false;','B') is not None,"boolean control annotation parser")
 ok(fn("float4 PS(float2 uv) : SV_Target { return 0; }","PS")==" return 0; ","pixel shader semantic parser")
 sample='float3 F(float3 c, int q) { if (mode == 3) q = max(q, 1); float3 a = G(c,q,false); float3 b = G(c,q,true); return lerp(a,b,0.5); }'
 got=calls(fn(sample,"F"),"G")
 ok(len(got)==2 and got[0][-1]=="false" and got[1][-1]=="true","separate trilinear and nearest dispatch")
 ok(stable("int M(){switch(x){case 0:return 2;case 1:return 0;}}","M")=={0:2,1:0},"stable map parser")
 ok(argsplit("a,f(b,c),float2(d,e),z")==["a","f(b,c)","float2(d,e)","z"],"nested argument parser")
 ok(pool("texture2D T < pooled=true; > { Width=1; };","T") is True,"pool parser")
 ok(pool("texture2D T < pooled=false; > { Width=1; };","T") is False,"history parser")
 ok(pool("texture2D T { Width=1; };","T") is False,"implicit pool is not assumed")
 ok("region" in calls("F(a,saturate(region*bloomPresence))","F")[0][-1],"scope expression parser")
 scope_sample=calls("EFX_CompositeScoping(mode,opacity,region,bloomPresence,outOpacity,outRegion,grainPresence);","EFX_CompositeScoping")
 ok(len(scope_sample)==1 and len(scope_sample[0])==7 and scope_sample[0][3]=="bloomPresence" and scope_sample[0][6]=="grainPresence","composite presence/grain resolver parser")
 grain_sample=calls("EFX_Kernel_FilmGrainDelta(overrideGrain,state,pixelPos,rawColor,grainPresence,time,debugMode);","EFX_Kernel_FilmGrainDelta")
 ok(len(grain_sample)==1 and len(grain_sample[0])==7 and grain_sample[0][4]=="grainPresence","film-grain contribution scope parser")
 def contribution_presence(source_value, result_value):
  delta=abs(result_value-source_value)
  return min(max(delta*4.0,0.0),1.0)
 ok(contribution_presence(0.4,0.4)==0.0
    and contribution_presence(1.0,1.0)==0.0
    and contribution_presence(0.4,0.6)>0.0,
    "local override presence is zero for unchanged/white-clipped pixels and follows the actual output delta")
 def guided_contrast(spread, center_luma, exposure):
  return (spread*exposure)/(center_luma*exposure+0.25*exposure)
 reference=guided_contrast(0.2,0.5,1.0)
 ok(all(abs(guided_contrast(0.2,0.5,e)-reference)<1.0e-12 for e in (0.125,0.5,2.0,8.0)),
    "HDR guided edge confidence is invariant to a uniform exposure scaling")
 ok(fn("float4 PS(float2 uv){return 0;}","PS")=="return 0;","function parser")
 def dual_filter_split(curve_spread):
  coarse=1.0-(curve_spread-0.45)*0.6
  return coarse,2.0-coarse
 ok(all(abs(a-b)<1.0e-12 for a,b in zip(dual_filter_split(0.45),(1.0,1.0))),
    "Dual-Filter Curve Spread mapping is the original half/half split at the default")
 ok(dual_filter_split(0.15)[0]>dual_filter_split(1.0)[0]
    and all(abs(c+f-2.0)<1.0e-12 for c,f in (dual_filter_split(x) for x in (0.15,0.45,1.0))),
    "Dual-Filter Curve Spread mapping favors the coarse level at low spread and preserves a constant field")
 def orton_wide_mix(curve_spread):
  return min(max(0.65+(0.45-curve_spread)*0.6,0.0),1.0)
 ok(abs(orton_wide_mix(0.45)-0.65)<1.0e-12 and orton_wide_mix(0.15)>orton_wide_mix(1.0),
    "Orton Curve Spread mapping keeps the 0.65 wide mix at the default and favors the wide scale at low spread")
 def printing_residual(shadow_veil):
  return 1.2*min(max(shadow_veil,0.0),1.0)
 ok(abs(printing_residual(0.5)-0.6)<1.0e-12 and printing_residual(0.0)==0.0,
    "Optical Printing Shadow Veil mapping keeps the 0.6 residual at the default and disables it at zero")
 def norm_stats_needed(implementation,midtone):
  return implementation==2 or min(max(midtone,0.0),1.0)>0.0
 ok(norm_stats_needed(2,0.0) and not norm_stats_needed(0,0.0) and not norm_stats_needed(1,0.0)
    and norm_stats_needed(0,0.05) and norm_stats_needed(1,1.0),
    "HDR normalization bounds run for Adaptive Normalization and for any implementation with Midtone Correction above 0")
 def srgb_decode(v):
  return v/12.92 if v<=0.04045 else ((v+0.055)/1.055)**2.4
 def srgb_encode(v):
  return 12.92*v if v<=0.0031308 else 1.055*(v**(1.0/2.4))-0.055
 ok(abs(srgb_decode(0.5)-0.21404114048223255)<1.0e-12,
    "exact sRGB decode reference value")
 ok(abs(srgb_encode(srgb_decode(0.5))-0.5)<1.0e-12,
    "exact sRGB round-trip")
 ok(abs(srgb_decode(0.04045)-0.04045/12.92)<1.0e-12
    and abs(srgb_encode(0.0031308)-12.92*0.0031308)<1.0e-12,
    "exact sRGB piecewise breakpoint values")
 def rgb_to_hue(rgb):
  maximum=max(rgb);minimum=min(rgb);chroma=maximum-minimum
  if chroma<=1.0e-5 or maximum<=1.0e-5:return 0.0
  if maximum==rgb[0]:
   h6=(rgb[1]-rgb[2])/chroma
   if h6<0.0:h6+=6.0
  elif maximum==rgb[1]:h6=(rgb[2]-rgb[0])/chroma+2.0
  else:h6=(rgb[0]-rgb[1])/chroma+4.0
  return (h6/6.0)%1.0
 ok(abs(rgb_to_hue((1.0,0.0,0.0))-0.0)<1.0e-12
    and abs(rgb_to_hue((1.0,1.0,0.0))-1.0/6.0)<1.0e-12
    and abs(rgb_to_hue((1.0,0.0,1.0))-5.0/6.0)<1.0e-12
    and abs(rgb_to_hue((0.5,0.0,1.0))-0.75)<1.0e-12,
    "RGB-to-HSV hue sectors: red, yellow, magenta and violet references")
 def shoulder_response(t,strength):
  exponent=strength if strength>0.0 else 1.0
  t=min(max(t,0.0),1.0)
  return 1.0-(1.0-t)**exponent
 ok(all(abs(shoulder_response(t,0.0)-t)<1.0e-12 for t in (0.0,0.25,0.5,0.75,1.0)),
    "Piecewise Filmic zero shoulder strength is linear")
 ok(shoulder_response(0.5,2.0)>shoulder_response(0.5,1.0),
    "Piecewise Filmic positive strength retains the harder shoulder response")
 pq_guard="#if defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE >= 3)\nfallback;\n#else\nOklab;\n#endif"
 ok(guarded_pq_fallback(pq_guard,"fallback;","Oklab"),"PQ/HLG luminance fallback guard")
 bad_pq_guard=pq_guard.replace("fallback;","Oklab;")
 ok(not guarded_pq_fallback(bad_pq_guard,"fallback;","Oklab"),"reject Oklab transform in PQ/HLG branch")
 sdr_guard="#if !defined(BUFFER_COLOR_SPACE) || (BUFFER_COLOR_SPACE < 3)\nLab;\n#endif"
 ok(guarded_sdr_block(sdr_guard,("Lab;",)),"SDR/scRGB processing guard")
 ok(not guarded_sdr_block(sdr_guard.replace("< 3","< 2"),("Lab;",)),"reject incomplete SDR/scRGB guard")
 ok(fn("float4 PS(float2 uv){return 0;","PS") is None,"truncation detection")
 ok(stable("int M(){return 0;}","M")=={},"missing ID entries")
 ok(body("{ a { b; } c; }",0)==" a { b; } c; ","nested braces")
 ok(items('uniform int Q < ui_items="A\\0B\\0"; >;','Q')==["A","B"],"trailing null")
 print(f"Color-family audit self-test: {tests} checks passed");return 0
def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument("--root",type=Path,default=ROOT);p.add_argument("--self-test",action="store_true");a=p.parse_args()
 if a.self_test:return selftest()
 n,e=audit(a.root.resolve())
 for x in e:print("FAIL: "+x,file=sys.stderr)
 if e:print(f"Color-family audit: {n-len(e)} passed, {len(e)} failed",file=sys.stderr);return 1
 print(f"Color-family audit: {n} checks passed");return 0
if __name__=="__main__":raise SystemExit(main())

