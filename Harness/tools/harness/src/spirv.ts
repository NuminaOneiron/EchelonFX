/**
 * Minimal SPIR-V binary reflection for the GPU runtime.
 *
 * The runtime needs the same facts `spirv-dis` text parsing produced:
 * entry point/stage, descriptor set/binding kinds, UBO member layout and
 * names, and stage interface counts. Parsing the binary directly removes the
 * Vulkan SDK (`spirv-dis`) dependency, which does not exist on Windows hosts.
 */

export type DescKind = 'ubo' | 'sampled' | 'storage';
export interface DescEntry {
  set: number;
  binding: number;
  kind: DescKind;
  name: string | null;
  /** SPIR-V OpVariable id, used to remap aliased Vulkan Binding decorations. */
  id?: number;
}
export type UboScalarKind = 'float' | 'int' | 'uint' | 'bool';
export interface UboMember { offset: number; count: number; name: string | null; kind: UboScalarKind }
export interface Reflection {
  stage: 'vertex' | 'fragment' | 'compute';
  entry: string;
  descs: DescEntry[];
  uboMembers: UboMember[];
  vertexInputs: number;
  fragOutputs: number;
  fragOutputComps: number;
}

/* Opcodes used here. */
const OP_NAME = 5;
const OP_MEMBER_NAME = 6;
const OP_ENTRY_POINT = 15;
const OP_TYPE_BOOL = 20;
const OP_TYPE_INT = 21;
const OP_TYPE_FLOAT = 22;
const OP_TYPE_VECTOR = 23;
const OP_TYPE_MATRIX = 24;
const OP_TYPE_IMAGE = 25;
const OP_TYPE_SAMPLER = 26;
const OP_TYPE_SAMPLED_IMAGE = 27;
const OP_TYPE_ARRAY = 28;
const OP_TYPE_RUNTIME_ARRAY = 29;
const OP_TYPE_STRUCT = 30;
const OP_TYPE_POINTER = 32;
const OP_CONSTANT = 43;
const OP_VARIABLE = 59;
const OP_DECORATE = 71;
const OP_MEMBER_DECORATE = 72;

const DEC_BLOCK = 2;
const DEC_BINDING = 33;
const DEC_DESCRIPTOR_SET = 34;
const DEC_LOCATION = 30;
const DEC_OFFSET = 35;

const STORAGE_UNIFORM_CONSTANT = 0;
const STORAGE_INPUT = 1;
const STORAGE_UNIFORM = 2;
const STORAGE_OUTPUT = 3;

type TypeInfo =
  | { kind: 'bool' }
  | { kind: 'int'; width: number; signed: boolean }
  | { kind: 'float'; width: number }
  | { kind: 'vector'; component: number; count: number }
  | { kind: 'matrix'; columnType: number; columns: number }
  | { kind: 'image'; sampled: number }
  | { kind: 'sampler' }
  | { kind: 'sampledImage' }
  | { kind: 'array'; element: number; lengthId: number }
  | { kind: 'runtimeArray'; element: number }
  | { kind: 'struct'; members: number[] }
  | { kind: 'pointer'; storage: number; type: number }
  | { kind: 'other' };

function readString(words: Uint32Array, start: number): string {
  const bytes: number[] = [];
  for (let i = start; i < words.length; i++) {
    const w = words[i];
    for (let b = 0; b < 4; b++) {
      const byte = (w >>> (b * 8)) & 0xff;
      if (byte === 0) return Buffer.from(bytes).toString('utf8');
      bytes.push(byte);
    }
  }
  return Buffer.from(bytes).toString('utf8');
}

export function reflectSpirv(bytes: Buffer | Uint8Array): Reflection {
  const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
  if (buf.length < 20 || buf.length % 4 !== 0) throw new Error('not a SPIR-V module (bad length)');
  const words = new Uint32Array(buf.buffer, buf.byteOffset, buf.length / 4);
  if (words[0] !== 0x07230203) throw new Error('not a SPIR-V module (bad magic)');

  const types = new Map<number, TypeInfo>();
  const constants = new Map<number, number>();
  const names = new Map<number, string>();
  const memberNames = new Map<number, Map<number, string>>();
  const decorations = new Map<number, Map<number, number>>();
  const memberDecorations = new Map<number, Map<number, Map<number, number>>>();
  const variables: { id: number; pointerType: number; storage: number }[] = [];

  let stage: Reflection['stage'] = 'fragment';
  let entry = '';
  let sawEntry = false;

  let i = 5;
  while (i < words.length) {
    const wordCount = words[i] >>> 16;
    const opcode = words[i] & 0xffff;
    if (wordCount === 0) break;
    const operands = words.subarray(i + 1, i + wordCount);

    switch (opcode) {
      case OP_ENTRY_POINT: {
        const model = operands[0];
        const name = readString(operands, 2);
        if (!sawEntry) {
          sawEntry = true;
          entry = name;
          stage = model === 0 ? 'vertex' : model === 5 ? 'compute' : 'fragment';
        }
        break;
      }
      case OP_NAME: {
        names.set(operands[0], readString(operands, 1));
        break;
      }
      case OP_MEMBER_NAME: {
        const structId = operands[0];
        const index = operands[1];
        if (!memberNames.has(structId)) memberNames.set(structId, new Map());
        memberNames.get(structId)!.set(index, readString(operands, 2));
        break;
      }
      case OP_DECORATE: {
        const id = operands[0];
        const dec = operands[1];
        if (!decorations.has(id)) decorations.set(id, new Map());
        decorations.get(id)!.set(dec, operands.length > 2 ? operands[2] : 0);
        break;
      }
      case OP_MEMBER_DECORATE: {
        const structId = operands[0];
        const index = operands[1];
        const dec = operands[2];
        if (!memberDecorations.has(structId)) memberDecorations.set(structId, new Map());
        const byIndex = memberDecorations.get(structId)!;
        if (!byIndex.has(index)) byIndex.set(index, new Map());
        byIndex.get(index)!.set(dec, operands.length > 3 ? operands[3] : 0);
        break;
      }
      case OP_TYPE_BOOL:
        types.set(operands[0], { kind: 'bool' });
        break;
      case OP_TYPE_INT:
        types.set(operands[0], { kind: 'int', width: operands[1], signed: operands[2] === 1 });
        break;
      case OP_TYPE_FLOAT:
        types.set(operands[0], { kind: 'float', width: operands[1] });
        break;
      case OP_TYPE_VECTOR:
        types.set(operands[0], { kind: 'vector', component: operands[1], count: operands[2] });
        break;
      case OP_TYPE_MATRIX:
        types.set(operands[0], { kind: 'matrix', columnType: operands[1], columns: operands[2] });
        break;
      case OP_TYPE_IMAGE:
        types.set(operands[0], { kind: 'image', sampled: operands[5] });
        break;
      case OP_TYPE_SAMPLER:
        types.set(operands[0], { kind: 'sampler' });
        break;
      case OP_TYPE_SAMPLED_IMAGE:
        types.set(operands[0], { kind: 'sampledImage' });
        break;
      case OP_TYPE_ARRAY:
        types.set(operands[0], { kind: 'array', element: operands[1], lengthId: operands[2] });
        break;
      case OP_TYPE_RUNTIME_ARRAY:
        types.set(operands[0], { kind: 'runtimeArray', element: operands[1] });
        break;
      case OP_TYPE_STRUCT:
        types.set(operands[0], { kind: 'struct', members: Array.from(operands.subarray(1)) });
        break;
      case OP_TYPE_POINTER:
        types.set(operands[0], { kind: 'pointer', storage: operands[1], type: operands[2] });
        break;
      case OP_CONSTANT:
        constants.set(operands[1], operands[2] ?? 0);
        break;
      case OP_VARIABLE:
        variables.push({ id: operands[1], pointerType: operands[0], storage: operands[2] });
        break;
      default:
        break;
    }
    i += wordCount;
  }

  const decorate = (id: number, dec: number): number | undefined => decorations.get(id)?.get(dec);

  const pointee = (typeId: number): number | null => {
    const t = types.get(typeId);
    return t && t.kind === 'pointer' ? t.type : null;
  };

  const scalarKind = (typeId: number): UboScalarKind => {
    const t = types.get(typeId);
    if (!t) return 'float';
    if (t.kind === 'int') return t.signed ? 'int' : 'uint';
    if (t.kind === 'bool') return 'bool';
    return 'float';
  };

  const memberScalarKind = (typeId: number): UboScalarKind => {
    const t = types.get(typeId);
    if (!t) return 'float';
    if (t.kind === 'vector') return scalarKind(t.component);
    if (t.kind === 'array' || t.kind === 'runtimeArray') return memberScalarKind(t.element);
    return scalarKind(typeId);
  };

  const componentCount = (typeId: number): number => {
    const t = types.get(typeId);
    if (!t) return -1;
    switch (t.kind) {
      case 'bool': case 'int': case 'float': return 1;
      case 'vector': return t.count;
      case 'matrix': {
        const c = types.get(t.columnType);
        return t.columns * (c && c.kind === 'vector' ? c.count : 4);
      }
      case 'array': {
        const n = constants.get(t.lengthId);
        return n === undefined ? -1 : n;
      }
      default: return -1;
    }
  };

  const descs: DescEntry[] = [];
  for (const v of variables) {
    if (v.storage !== STORAGE_UNIFORM && v.storage !== STORAGE_UNIFORM_CONSTANT) continue;
    const set = decorate(v.id, DEC_DESCRIPTOR_SET);
    const binding = decorate(v.id, DEC_BINDING);
    if (set === undefined || binding === undefined) continue;
    const raw = names.get(v.id) ?? null;
    const name = raw && raw.startsWith('V__') ? raw.slice(3) : raw;
    const target = pointee(v.pointerType);
    const targetType = target === null ? undefined : types.get(target);
    if (v.storage === STORAGE_UNIFORM) {
      descs.push({ set, binding, kind: 'ubo', name, id: v.id });
    } else if (targetType?.kind === 'sampledImage') {
      descs.push({ set, binding, kind: 'sampled', name, id: v.id });
    } else if (targetType?.kind === 'image' && targetType.sampled === 2) {
      descs.push({ set, binding, kind: 'storage', name, id: v.id });
    } else if (targetType?.kind === 'image') {
      // A plain OpTypeImage with sampled=1 is a storage image in some
      // compilers; the runtime only binds it when the module declares it.
      descs.push({ set, binding, kind: 'storage', name, id: v.id });
    }
  }

  const uboMembers: UboMember[] = [];
  const blockId = [...decorations.entries()].find(([, d]) => d.has(DEC_BLOCK))?.[0];
  if (blockId !== undefined) {
    const st = types.get(blockId);
    if (st && st.kind === 'struct') {
      const offsets = memberDecorations.get(blockId);
      const mnames = memberNames.get(blockId);
      for (let idx = 0; idx < st.members.length; idx++) {
        const tid = st.members[idx];
        const rawName = mnames?.get(idx) ?? null;
        const name = rawName && rawName.startsWith('V__') ? rawName.slice(3) : rawName;
        const count = componentCount(tid);
        uboMembers.push({
          offset: offsets?.get(idx)?.get(DEC_OFFSET) ?? -1,
          count,
          name,
          kind: memberScalarKind(tid),
        });
      }
    }
  }

  let vertexInputs = 0;
  let fragOutputs = 0;
  let fragOutputComps = 4;
  for (const v of variables) {
    const loc = decorate(v.id, DEC_LOCATION);
    if (loc === undefined) continue;
    if (v.storage === STORAGE_INPUT) vertexInputs++;
    if (v.storage === STORAGE_OUTPUT) {
      fragOutputs++;
      if (loc === 0) {
        const target = pointee(v.pointerType);
        if (target !== null) {
          const t = types.get(target);
          if (t?.kind === 'vector') fragOutputComps = t.count;
          else if (t?.kind === 'bool' || t?.kind === 'int' || t?.kind === 'float') fragOutputComps = 1;
        }
      }
    }
  }

  return { stage, entry, descs, uboMembers, vertexInputs, fragOutputs, fragOutputComps };
}
