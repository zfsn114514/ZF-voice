// ZFVoice v1 contract consistency tests.
// Runs with Node 22 built-in runner: node --test docs/contracts
// Zero external dependencies: includes a minimal YAML 1.2 subset parser and a
// JSON Schema 2020-12 subset validator sufficient for the frozen contract files.

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..', '..');
const CONTRACTS = HERE;

// ---------------------------------------------------------------------------
// Minimal YAML 1.2 subset parser (block maps/sequences, double-quoted strings)
// ---------------------------------------------------------------------------
function parseYaml(text) {
  const lines = [];
  for (const raw of text.split(/\r?\n/)) {
    if (/^\s*$/.test(raw) || /^\s*#/.test(raw)) continue;
    lines.push({ indent: raw.match(/^ */)[0].length, content: raw.trimEnd().slice(raw.match(/^ */)[0].length) });
  }
  let i = 0;
  const isSeqStart = (s) => s === '-' || s.startsWith('- ');
  function scalar(s) {
    if (s.startsWith('"')) return JSON.parse(s);
    if (s === 'true') return true;
    if (s === 'false') return false;
    if (s === 'null') return null;
    if (/^-?\d+$/.test(s)) return Number(s);
    if (/^-?\d+\.\d+$/.test(s)) return Number(s);
    if (s === '{}') return {};
    if (s === '[]') return [];
    throw new Error(`Unsupported YAML scalar: ${s}`);
  }
  function block(indent) {
    if (i >= lines.length || lines[i].indent < indent) return null;
    return isSeqStart(lines[i].content) ? seq(indent) : map(indent);
  }
  function map(indent) {
    const out = {};
    while (i < lines.length && lines[i].indent === indent && !isSeqStart(lines[i].content)) {
      const line = lines[i++];
      const m = line.content.match(/^("(?:[^"\\]|\\.)*")(?: *: *(.*))?$/);
      if (!m) throw new Error(`Invalid YAML mapping line: ${line.content}`);
      const key = JSON.parse(m[1]);
      const rest = (m[2] ?? '').trim();
      out[key] = rest === ''
        ? (i < lines.length && lines[i].indent > indent ? block(lines[i].indent) : null)
        : scalar(rest);
    }
    return out;
  }
  function seq(indent) {
    const out = [];
    while (i < lines.length && lines[i].indent === indent && isSeqStart(lines[i].content)) {
      const line = lines[i++];
      const rest = line.content === '-' ? '' : line.content.slice(2).trim();
      out.push(rest === ''
        ? (i < lines.length && lines[i].indent > indent ? block(lines[i].indent) : null)
        : scalar(rest));
    }
    return out;
  }
  const result = block(lines[0]?.indent ?? 0);
  if (i !== lines.length) throw new Error(`Unparsed YAML lines remaining from index ${i}`);
  return result;
}

const cache = new Map();
function loadDoc(rel) {
  const clean = path.posix.normalize(rel.replace(/\\/g, '/'));
  assert.ok(!clean.startsWith('..'), `Ref escapes contracts directory: ${rel}`);
  if (cache.has(clean)) return cache.get(clean);
  const abs = path.resolve(CONTRACTS, clean);
  assert.ok(abs.startsWith(CONTRACTS + path.sep), `Ref escapes contracts directory: ${rel}`);
  const text = fs.readFileSync(abs, 'utf8');
  const doc = clean.endsWith('.json') ? JSON.parse(text) :
    (clean.endsWith('.yaml') || clean.endsWith('.yml')) ? parseYaml(text) :
      (() => { throw new Error(`Unsupported document type: ${clean}`); })();
  cache.set(clean, doc);
  return doc;
}

function pointerGet(doc, pointer) {
  if (!pointer) return doc;
  assert.ok(pointer.startsWith('/'), `Invalid JSON pointer: ${pointer}`);
  let node = doc;
  for (const tok of pointer.slice(1).split('/')) {
    const key = tok.replace(/~1/g, '/').replace(/~0/g, '~');
    assert.ok(node && typeof node === 'object' && Object.hasOwn(node, key),
      `Unresolvable JSON pointer ${pointer} at key ${key}`);
    node = node[key];
  }
  return node;
}

function resolveRef(ref, baseRel) {
  assert.equal(typeof ref, 'string', '$ref must be a string');
  assert.ok(!/^https?:\/\//.test(ref), `External HTTP $ref is not allowed: ${ref}`);
  const [filePart, pointer = ''] = ref.split('#');
  const target = filePart
    ? path.posix.normalize(path.posix.join(path.posix.dirname(baseRel), filePart))
    : baseRel;
  return { node: pointerGet(loadDoc(target), pointer), file: target };
}

function walkRefs(node, baseRel, out = []) {
  if (Array.isArray(node)) {
    for (const item of node) walkRefs(item, baseRel, out);
  } else if (node && typeof node === 'object') {
    if (typeof node.$ref === 'string') out.push({ ref: node.$ref, baseRel });
    for (const [k, v] of Object.entries(node)) walkRefs(v, baseRel, out);
  }
  return out;
}

function allDocRelPaths() {
  const out = [];
  function visit(absDir) {
    for (const entry of fs.readdirSync(absDir, { withFileTypes: true })) {
      const abs = path.resolve(absDir, entry.name);
      if (entry.isDirectory()) visit(abs);
      else if (/\.(json|ya?ml)$/.test(entry.name)) {
        out.push(path.relative(CONTRACTS, abs).split(path.sep).join('/'));
      }
    }
  }
  visit(CONTRACTS);
  return out.sort();
}

// ---------------------------------------------------------------------------
// JSON Schema 2020-12 subset validator
// ---------------------------------------------------------------------------
const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const RFC3339_UTC_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$/;

function fail(loc, msg) {
  assert.fail(`Schema failure at ${loc}: ${msg}`);
}

function validate(instance, schema, baseRel, loc = '$', seen = new Set()) {
  if (schema === true) return;
  if (schema === false) fail(loc, 'false schema');
  assert.ok(schema && typeof schema === 'object', `Invalid schema at ${loc}`);

  if (typeof schema.$ref === 'string') {
    const key = `${baseRel}#${schema.$ref}`;
    if (seen.has(key)) return; // cycle guard
    const { node, file } = resolveRef(schema.$ref, baseRel);
    validate(instance, node, file, loc, new Set([...seen, key]));
    return;
  }

  const types = schema.type === undefined ? null : (Array.isArray(schema.type) ? schema.type : [schema.type]);
  if (types) {
    const ok = types.some((t) => {
      switch (t) {
        case 'object': return instance !== null && typeof instance === 'object' && !Array.isArray(instance);
        case 'array': return Array.isArray(instance);
        case 'string': return typeof instance === 'string';
        case 'integer': return typeof instance === 'number' && Number.isInteger(instance);
        case 'number': return typeof instance === 'number' && Number.isFinite(instance);
        case 'boolean': return typeof instance === 'boolean';
        case 'null': return instance === null;
        default: throw new Error(`Unknown schema type ${t} at ${loc}`);
      }
    });
    if (!ok) fail(loc, `expected type ${types.join('|')}, got ${JSON.stringify(instance)}`);
  }

  if (schema.const !== undefined && JSON.stringify(instance) !== JSON.stringify(schema.const)) {
    fail(loc, `expected const ${JSON.stringify(schema.const)}, got ${JSON.stringify(instance)}`);
  }
  if (schema.enum !== undefined && !schema.enum.some((v) => JSON.stringify(v) === JSON.stringify(instance))) {
    fail(loc, `value ${JSON.stringify(instance)} not in enum`);
  }
  if (typeof instance === 'string') {
    if (schema.pattern !== undefined && !new RegExp(schema.pattern).test(instance)) {
      fail(loc, `value ${JSON.stringify(instance)} does not match pattern ${schema.pattern}`);
    }
    if (schema.minLength !== undefined && instance.length < schema.minLength) fail(loc, 'string too short');
    if (schema.maxLength !== undefined && instance.length > schema.maxLength) fail(loc, 'string too long');
    if (schema.format === 'uuid7' && !UUID7_RE.test(instance)) fail(loc, 'not a lowercase UUIDv7');
    if (schema.format === 'rfc3339-utc' && !RFC3339_UTC_RE.test(instance)) fail(loc, 'not RFC3339 UTC');
    if (schema.format === 'uri') {
      try { new URL(instance); } catch { fail(loc, 'not a valid URI'); }
    }
  }
  if (typeof instance === 'number') {
    if (schema.minimum !== undefined && instance < schema.minimum) fail(loc, 'below minimum');
    if (schema.maximum !== undefined && instance > schema.maximum) fail(loc, 'above maximum');
  }
  if (Array.isArray(instance)) {
    if (schema.minItems !== undefined && instance.length < schema.minItems) fail(loc, 'too few items');
    if (schema.maxItems !== undefined && instance.length > schema.maxItems) fail(loc, 'too many items');
    if (schema.items) instance.forEach((v, idx) => validate(v, schema.items, baseRel, `${loc}[${idx}]`, seen));
  }
  if (instance !== null && typeof instance === 'object' && !Array.isArray(instance)) {
    const props = schema.properties ?? {};
    if (schema.required) {
      for (const key of schema.required) {
        if (!Object.hasOwn(instance, key)) fail(loc, `missing required property ${key}`);
      }
    }
    for (const [key, value] of Object.entries(instance)) {
      if (Object.hasOwn(props, key)) validate(value, props[key], baseRel, `${loc}.${key}`, seen);
      else if (schema.additionalProperties === false) fail(loc, `additional property ${key} not allowed`);
      else if (schema.additionalProperties && typeof schema.additionalProperties === 'object') {
        validate(value, schema.additionalProperties, baseRel, `${loc}.${key}`, seen);
      }
    }
  }
  if (schema.oneOf) {
    const n = schema.oneOf.filter((s) => {
      try { validate(instance, s, baseRel, loc, seen); return true; } catch { return false; }
    }).length;
    if (n !== 1) fail(loc, `oneOf matched ${n} branches (expected exactly 1)`);
  }
  if (schema.anyOf && !schema.anyOf.some((s) => {
    try { validate(instance, s, baseRel, loc, seen); return true; } catch { return false; }
  })) fail(loc, 'no anyOf branch matched');
  if (schema.allOf) for (const s of schema.allOf) validate(instance, s, baseRel, loc, seen);
  if (schema.not) {
    let matched = false;
    try { validate(instance, schema.not, baseRel, loc, seen); matched = true; } catch { /* expected */ }
    if (matched) fail(loc, 'not schema matched');
  }
}

const ALLOWED_SCHEMA_KEYWORDS = new Set([
  '$schema', '$id', 'title', 'description', 'type', '$ref', '$defs', 'properties',
  'required', 'additionalProperties', 'items', 'enum', 'const', 'pattern', 'format',
  'minimum', 'maximum', 'minLength', 'maxLength', 'minItems', 'maxItems',
  'oneOf', 'anyOf', 'allOf', 'not'
]);

function assertValidSchema(node, loc, isRoot = false) {
  assert.ok(node && typeof node === 'object' && !Array.isArray(node), `${loc}: schema must be an object`);
  for (const k of Object.keys(node)) {
    assert.ok(ALLOWED_SCHEMA_KEYWORDS.has(k), `${loc}: unsupported schema keyword ${k}`);
  }
  if (isRoot) {
    assert.equal(node.$schema, 'https://json-schema.org/draft/2020-12/schema', `${loc}: wrong $schema`);
    assert.match(node.$id, /^https:\/\/contract\.zfvoice\.local\/schemas\/.+\.json$/, `${loc}: wrong $id`);
  }
  if (node.type !== undefined) {
    const allowed = new Set(['object', 'array', 'string', 'integer', 'number', 'boolean', 'null']);
    for (const t of (Array.isArray(node.type) ? node.type : [node.type])) {
      assert.ok(allowed.has(t), `${loc}: invalid type ${t}`);
    }
  }
  if (node.required) {
    assert.ok(Array.isArray(node.required) && node.required.length > 0, `${loc}: required must be a non-empty array`);
    for (const k of node.required) assert.equal(typeof k, 'string', `${loc}: required entry must be string`);
    if (node.properties) for (const k of node.required) assert.ok(Object.hasOwn(node.properties, k), `${loc}: required ${k} missing from properties`);
  }
  if (node.properties) {
    assert.ok(!Array.isArray(node.properties), `${loc}: properties must be an object`);
    for (const [k, v] of Object.entries(node.properties)) assertValidSchema(v, `${loc}.properties.${k}`);
  }
  if (node.$defs) {
    for (const [k, v] of Object.entries(node.$defs)) assertValidSchema(v, `${loc}.$defs.${k}`);
  }
  for (const kw of ['items', 'not', 'additionalProperties']) {
    if (node[kw] && typeof node[kw] === 'object') assertValidSchema(node[kw], `${loc}.${kw}`);
  }
  for (const kw of ['oneOf', 'anyOf', 'allOf']) {
    if (node[kw]) node[kw].forEach((s, idx) => assertValidSchema(s, `${loc}.${kw}[${idx}]`));
  }
  if (node.pattern) assert.doesNotThrow(() => new RegExp(node.pattern), `${loc}: invalid regex pattern`);
  if (node.type === 'object' && node.properties) {
    assert.ok(node.additionalProperties !== undefined, `${loc}: object schemas must declare additionalProperties`);
  }
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------
const CONVENTIONS = loadDoc('conventions.json');
const ERROR_CODES = loadDoc('error-codes.json');
const OPENAPI = loadDoc('openapi.yaml');
const CANONICAL_CODES = ERROR_CODES.codes.map((c) => c.code);
const STATUS_BY_CODE = Object.fromEntries(ERROR_CODES.codes.map((c) => [c.code, c.httpStatus]));

function resolveParam(param, baseRel) {
  return typeof param.$ref === 'string' ? resolveRef(param.$ref, baseRel).node : param;
}

function getSuccessResponseSchema(op, baseRel) {
  const status = Object.keys(op.responses).find((s) => /^2\d\d$/.test(s));
  assert.ok(status, 'operation must declare a 2xx response');
  const resp = op.responses[status];
  const mt = resp.content?.['application/json'];
  return mt ? { schema: mt.schema, baseRel, status } : null;
}

function collectOperations() {
  const ops = [];
  for (const [p, item] of Object.entries(OPENAPI.paths)) {
    assert.ok(item && typeof item.$ref === 'string', `OpenAPI path ${p} must be a $ref`);
    const { node: pathItem, file } = resolveRef(item.$ref, 'openapi.yaml');
    for (const [method, op] of Object.entries(pathItem)) {
      if (!['get', 'post', 'put', 'patch', 'delete'].includes(method)) continue;
      ops.push({ path: p, method, op, baseRel: file, pathRef: item.$ref });
    }
  }
  return ops;
}

// ---------------------------------------------------------------------------
// 1. All JSON Schemas are valid
// ---------------------------------------------------------------------------
test('所有 JSON Schema 合法', () => {
  const files = allDocRelPaths().filter((p) => p.startsWith('schemas/') && p.endsWith('.json'));
  assert.ok(files.length >= 20, `expected >=20 schema files, got ${files.length}`);
  for (const rel of files) {
    assertValidSchema(loadDoc(rel), rel, true);
  }
  // UUIDv7 and UTC timestamp format discipline
  const common = loadDoc('schemas/common.json');
  const uuid7 = common.$defs.uuid7.pattern;
  const utc = common.$defs.rfc3339Utc.pattern;
  assert.match('019a0000-0000-7000-8000-000000000001', new RegExp(uuid7));
  assert.doesNotMatch('550e8400-e29b-41d4-a716-446655440000', new RegExp(uuid7)); // UUIDv4 rejected
  assert.match('2026-12-25T08:00:00.000000000Z', new RegExp(utc));
  assert.doesNotMatch('2026-12-25T16:00:00+08:00', new RegExp(utc));
});

// ---------------------------------------------------------------------------
// 2. All internal $ref are resolvable
// ---------------------------------------------------------------------------
test('所有内部 $ref 可解析', () => {
  const docs = allDocRelPaths();
  let count = 0;
  for (const rel of docs) {
    for (const { ref, baseRel } of walkRefs(loadDoc(rel), rel)) {
      assert.doesNotThrow(() => resolveRef(ref, baseRel), `broken $ref ${ref} in ${rel}`);
      count++;
    }
  }
  assert.ok(count > 200, `expected >200 internal $ref, got ${count}`);
});

// ---------------------------------------------------------------------------
// 3. All contract examples validate against their corresponding schema
// ---------------------------------------------------------------------------
test('所有契约示例通过对应 schema 校验', () => {
  const manifest = loadDoc('examples/manifest.json');
  assert.ok(manifest.length >= 30, `expected >=30 manifest examples, got ${manifest.length}`);
  for (const entry of manifest) {
    const instance = loadDoc(entry.example);
    const { node: schema, file } = resolveRef(entry.schema, 'manifest.json');
    assert.doesNotThrow(() => validate(instance, schema, file),
      `example ${entry.example} failed schema ${entry.schema}`);
  }
  // Every x-example-ref embedded in OpenAPI documents must match its sibling schema
  let embedded = 0;
  for (const rel of allDocRelPaths().filter((p) => p.endsWith('.yaml'))) {
    const doc = loadDoc(rel);
    function visit(node, baseRel) {
      if (Array.isArray(node)) return node.forEach((v) => visit(v, baseRel));
      if (!node || typeof node !== 'object') return;
      if (typeof node['x-example-ref'] === 'string' && node.schema?.$ref) {
        const example = loadDoc(path.posix.normalize(path.posix.join(path.posix.dirname(baseRel), node['x-example-ref'])));
        const { node: schema, file } = resolveRef(node.schema.$ref, baseRel);
        assert.doesNotThrow(() => validate(example, schema, file),
          `embedded example ${node['x-example-ref']} in ${baseRel} failed ${node.schema.$ref}`);
        embedded++;
      }
      for (const v of Object.values(node)) visit(v, baseRel);
    }
    visit(doc, rel);
  }
  assert.ok(embedded >= 60, `expected >=60 embedded example references, got ${embedded}`);
});

// ---------------------------------------------------------------------------
// 4. Error code set is consistent across registry, schema, docs and Go IPC
// ---------------------------------------------------------------------------
test('错误码集合一致', () => {
  const codes = ERROR_CODES.codes;
  assert.equal(new Set(CANONICAL_CODES).size, CANONICAL_CODES.length, 'duplicate canonical error codes');
  const schemaCodes = loadDoc('schemas/error.json').properties.error.properties.code.enum;
  assert.deepEqual(new Set(schemaCodes), new Set(CANONICAL_CODES), 'error.json enum differs from error-codes.json');

  const contractMd = fs.readFileSync(path.resolve(ROOT, 'docs/API_CONTRACT.md'), 'utf8');
  for (const { code, httpStatus } of codes) {
    assert.ok(new RegExp(`\\| \\\`${code}\\\` \\| ${httpStatus} \\|`).test(contractMd),
      `API_CONTRACT.md missing status mapping row for ${code} -> ${httpStatus}`);
  }
  // Go IPC error constants are the authoritative ipc:true subset
  const ipcSrc = fs.readFileSync(path.resolve(ROOT, 'server/internal/ipc/errors.go'), 'utf8');
  const ipcCodes = [...ipcSrc.matchAll(/\bErr[A-Za-z]+\s*=\s*"([a-z_]+)"/g)].map((m) => m[1]);
  const registryIpc = codes.filter((c) => c.ipc).map((c) => c.code);
  assert.deepEqual(new Set(ipcCodes), new Set(registryIpc), 'IPC error codes differ from server/internal/ipc/errors.go');
  assert.deepEqual(new Set(ipcCodes), new Set(loadDoc('schemas/ipcError.json').properties.code.enum));

  for (const { path: p, method, op, baseRel } of collectOperations()) {
    assert.ok(Array.isArray(op['x-error-codes']) && op['x-error-codes'].length > 0, `${method} ${p}: missing x-error-codes`);
    for (const code of op['x-error-codes']) {
      assert.ok(CANONICAL_CODES.includes(code), `${method} ${p}: unknown error code ${code}`);
    }
    assert.ok(op.responses.default, `${method} ${p}: missing default error response`);
    if (op['x-plane'] !== 'host-local') {
      assert.deepEqual(new Set(op['x-error-codes']).has('rate_limited'), true,
        `${method} ${p}: control-plane operation must declare rate_limited`);
      const { node: errResp } = resolveRef(op.responses.default.$ref, baseRel);
      assert.equal(errResp.content['application/json'].schema.$ref, './schemas/error.json');
    }
  }
});

// ---------------------------------------------------------------------------
// 5. Paths and methods are unique and properly assembled
// ---------------------------------------------------------------------------
test('路径与方法无重复', () => {
  const seenPaths = new Set();
  const seenOps = new Set();
  const seenRefs = new Set();
  for (const [p, item] of Object.entries(OPENAPI.paths)) {
    assert.ok(!seenPaths.has(p), `duplicate path ${p}`);
    seenPaths.add(p);
    const refKey = `${item.$ref}`;
    assert.ok(!seenRefs.has(refKey), `duplicate path item $ref ${refKey}`);
    seenRefs.add(refKey);
    const { node: pathItem, file } = resolveRef(item.$ref, 'openapi.yaml');
    const esc = p.replace(/~/g, '~0').replace(/\//g, '~1');
    assert.ok(item.$ref.endsWith(`#/${esc}`), `path ${p} does not match its $ref pointer ${item.$ref}`);
    for (const method of Object.keys(pathItem)) {
      assert.ok(['get', 'post', 'put', 'patch', 'delete'].includes(method), `unexpected method ${method} at ${p}`);
      const op = pathItem[method];
      assert.ok(!seenOps.has(op.operationId), `duplicate operationId ${op.operationId}`);
      seenOps.add(op.operationId);
      assert.equal(op.summary.length > 0, true);
    }
  }
  // No path key should be defined in two domain files
  const seenDomainKeys = new Set();
  for (const rel of allDocRelPaths().filter((p) => p.startsWith('paths/') && p.endsWith('.yaml'))) {
    for (const key of Object.keys(loadDoc(rel))) {
      assert.ok(!seenDomainKeys.has(key), `duplicate path key ${key} in domain files`);
      seenDomainKeys.add(key);
    }
  }
  assert.deepEqual(new Set(seenDomainKeys), seenPaths, 'domain path keys differ from assembled root paths');
  assert.ok(seenOps.size >= 60, `expected >=60 operations, got ${seenOps.size}`);
});

// ---------------------------------------------------------------------------
// 6. Pagination / versioning / idempotency / header rules are consistent
// ---------------------------------------------------------------------------
test('分页/版本/幂等头规则一致', () => {
  const h = CONVENTIONS.headers;
  const pg = CONVENTIONS.pagination;
  assert.equal(OPENAPI['x-protocol-version'], CONVENTIONS.protocolVersion);
  const common = loadDoc('common.yaml');
  assert.equal(common.components.parameters.Limit.schema.maximum, pg.maxLimit);
  assert.equal(common.components.parameters.Limit.schema.default, pg.defaultLimit);
  assert.equal(common.components.parameters.Cursor.name, pg.cursorParam);
  assert.equal(common.components.parameters.Limit.name, pg.limitParam);
  assert.equal(common.components.parameters.IdempotencyKey.name, h.idempotencyKey);
  for (const key of ['RequestId', 'ProtocolVersion', 'RateLimitLimit', 'RateLimitRemaining', 'RateLimitReset', 'RetryAfter']) {
    assert.equal(common.components.headers[key].description.length > 0, true);
  }
  const errResp = common.components.responses.Error;
  for (const name of [h.requestId, h.protocolVersion, h.rateLimitLimit, h.rateLimitRemaining, h.rateLimitReset]) {
    assert.ok(errResp.headers[name], `Error response missing header ${name}`);
  }
  assert.ok(common.components.responses.TooManyRequests.headers[h.retryAfter], '429 response missing Retry-After');

  const ops = collectOperations();
  for (const { path: p, method, op, baseRel } of ops) {
    assert.equal(op['x-protocol-version'], CONVENTIONS.protocolVersion, `${method} ${p}: protocol version mismatch`);
    assert.equal(op['x-contract-status'], 'frozen', `${method} ${p}: non-frozen operation in v1 contract`);
    if (op['x-plane'] === 'host-local') {
      assert.ok(p === '/healthz' || p === '/readyz', `${method} ${p}: unexpected host-local path`);
      assert.equal(op['x-implementation-status'], 'implemented');
      assert.equal(op['x-error-envelope'], 'host-http-legacy');
    } else {
      assert.ok(p.startsWith(CONVENTIONS.versionPrefix + '/'), `${method} ${p}: missing version prefix`);
      assert.equal(op['x-error-envelope'], 'canonical');
      assert.equal(op['x-implementation-status'], 'unimplemented',
        `${method} ${p}: control-plane endpoints must not be described as implemented`);
    }

    const params = (op.parameters ?? []).map((x) => resolveParam(x, baseRel));
    const has = (name, location) => params.some((x) => x.name === name && x.in === location);
    const idem = op['x-idempotency'];
    assert.ok(['required', 'not-required', 'not-applicable'].includes(idem), `${method} ${p}: bad x-idempotency`);
    if (method === 'post') assert.notEqual(idem, 'not-applicable', `${method} ${p}: POST needs explicit idempotency policy`);
    assert.equal(has(h.idempotencyKey, 'header'), idem === 'required', `${method} ${p}: Idempotency-Key header mismatch`);
    if (idem === 'required') assert.equal(params.find((x) => x.name === h.idempotencyKey).required, true);

    if (op['x-paginated']) {
      assert.ok(has(pg.cursorParam, 'query') && has(pg.limitParam, 'query'), `${method} ${p}: pagination params missing`);
      const limit = params.find((x) => x.name === pg.limitParam);
      assert.equal(limit.schema.maximum, pg.maxLimit, `${method} ${p}: limit max mismatch`);
      assert.equal(limit.schema.default, pg.defaultLimit, `${method} ${p}: limit default mismatch`);
      const success = getSuccessResponseSchema(op, baseRel);
      assert.ok(success, `${method} ${p}: paginated op needs JSON response`);
      const { node: pageSchema, file } = resolveRef(success.schema.$ref, success.baseRel);
      assert.ok(Object.hasOwn(pageSchema.properties, pg.nextCursorField));
      assert.ok(Object.hasOwn(pageSchema.properties, pg.hasMoreField));
    } else {
      assert.ok(!has(pg.cursorParam, 'query'), `${method} ${p}: unexpected cursor param`);
    }
  }
});

// ---------------------------------------------------------------------------
// 7. host.status / livekit.status / healthz / readyz match Go implementations
// ---------------------------------------------------------------------------
function parseGoStructs(src) {
  const structs = {};
  const re = /type\s+([A-Za-z0-9_]+)\s+struct\s*\{([^}]*)\}/g;
  for (const m of src.matchAll(re)) {
    const fields = {};
    for (const line of m[2].split('\n')) {
      const jt = line.match(/json:"([^"]+)"/);
      if (jt) {
        const [tag, ...opts] = jt[1].split(',');
        fields[tag] = !opts.includes('omitempty');
      }
    }
    structs[m[1]] = fields;
  }
  return structs;
}

test('host.status 示例字段与 Go 实现五维状态一致', () => {
  const goSrc = fs.readFileSync(path.resolve(ROOT, 'server/internal/hoststatus/types.go'), 'utf8');
  const structs = parseGoStructs(goSrc);
  const expectedNames = [
    'StatusSnapshot', 'ManagementStatus', 'LiveKitStatus', 'LiveKitProcessStatus',
    'LiveKitHealthStatus', 'RegistrationStatus', 'PublicReachabilityStatus'
  ];
  for (const name of expectedNames) assert.ok(structs[name], `missing Go struct ${name}`);

  const hsSchema = loadDoc('schemas/hostStatus.json');
  const mapping = { StatusSnapshot: hsSchema };
  for (const name of expectedNames.slice(1)) mapping[name] = hsSchema.$defs[name];
  for (const [name, fields] of Object.entries(mapping)) {
    const go = structs[name];
    assert.deepEqual(new Set(Object.keys(fields.properties)), new Set(Object.keys(go)),
      `${name}: schema properties differ from Go json tags`);
    assert.deepEqual(new Set(fields.required), new Set(Object.entries(go).filter(([, req]) => req).map(([k]) => k)),
      `${name}: required fields differ from Go omitempty tags`);
    assert.equal(fields.additionalProperties, false, `${name}: additionalProperties must be false`);
  }

  const snap = loadDoc('examples/hostStatus.example.json');
  function checkGoParity(instance, schema, goName, loc) {
    const go = structs[goName];
    assert.ok(instance && typeof instance === 'object' && !Array.isArray(instance), `${loc}: expected object`);
    for (const key of Object.keys(instance)) {
      assert.ok(Object.hasOwn(go, key), `${loc}: example field ${key} not in Go ${goName}`);
      const prop = schema.properties[key];
      if (prop?.$ref?.startsWith('#/$defs/')) {
        const defName = prop.$ref.slice('#/$defs/'.length);
        checkGoParity(instance[key], hsSchema.$defs[defName], defName, `${loc}.${key}`);
      }
    }
    for (const [key, required] of Object.entries(go)) {
      if (required) assert.ok(Object.hasOwn(instance, key), `${loc}: missing required Go field ${key}`);
    }
  }
  checkGoParity(snap, hsSchema, 'StatusSnapshot', 'hostStatus.example');
  assert.equal(snap.schema_version, CONVENTIONS.hostLocal.statusSchemaVersion);
  assert.match(snap.timestamp, new RegExp(loadDoc('schemas/common.json').$defs.rfc3339Utc.pattern));
  // ADR-0002 consistency invariants
  if (!snap.livekit.process.running) assert.equal(snap.livekit.health.ready, false);
  if (snap.registration.registered) assert.equal(snap.registration.state, 'registered');
  if (snap.public_reachability.reachable) assert.equal(snap.public_reachability.state, 'reachable');
  assert.equal(snap.registration.state, 'unconfigured');
  assert.equal(snap.public_reachability.state, 'unverified');
  const serialized = JSON.stringify(snap).toLowerCase();
  for (const secret of ['api_key', 'api_secret', 'password', 'dpapi', 'private_key']) {
    assert.ok(!serialized.includes(secret), `hostStatus example leaked secret-like key ${secret}`);
  }

  const lk = loadDoc('examples/livekitStatus.example.json');
  assert.equal(JSON.stringify(lk), JSON.stringify(snap.livekit));
  checkGoParity(lk, hsSchema.$defs.LiveKitStatus, 'LiveKitStatus', 'livekitStatus.example');

  const httpSrc = fs.readFileSync(path.resolve(ROOT, 'server/internal/httpapi/server.go'), 'utf8');
  const healthTags = [...(httpSrc.match(/type healthResponse struct \{([^}]*)\}/s)?.[1] ?? '')
    .matchAll(/json:"([^"]+)"/g)].map((m) => m[1]);
  const healthSchema = loadDoc('schemas/health.json');
  const healthExample = loadDoc('examples/health.example.json');
  assert.deepEqual(Object.keys(healthSchema.properties), healthTags, '/healthz schema differs from Go healthResponse');
  assert.deepEqual(Object.keys(healthExample), healthTags, '/healthz example differs from Go healthResponse');
  const readySchema = loadDoc('schemas/ready.json');
  assert.deepEqual(Object.keys(readySchema.properties), ['ok', 'ready']);
  assert.deepEqual(Object.keys(loadDoc('examples/ready.example.json')), ['ok', 'ready']);
});

// ---------------------------------------------------------------------------
// 8. 5 GB limit, camelCase mapping and media boundary constraints
// ---------------------------------------------------------------------------
test('5 GB 上限与字段映射约定一致', () => {
  const MAX = 5000000000;
  assert.equal(CONVENTIONS.limits.maxAttachmentBytes, MAX);
  assert.equal(loadDoc('schemas/attachment.json').properties.sizeBytes.maximum, MAX);
  assert.equal(loadDoc('schemas/attachment.json').$defs.UploadAuthorization.properties.maxBytes.const, MAX);
  assert.equal(loadDoc('schemas/uploadSession.json').properties.maxBytes.const, MAX);
  assert.equal(loadDoc('schemas/uploadSession.json').properties.sizeBytes, undefined);
  assert.equal(loadDoc('schemas/uploadSession.json').properties.uploadedBytes.maximum, MAX);
  const contractMd = fs.readFileSync(path.resolve(ROOT, 'docs/API_CONTRACT.md'), 'utf8');
  assert.ok(contractMd.includes('5,000,000,000'), 'API_CONTRACT.md must state the 5,000,000,000 byte limit');
  assert.ok(contractMd.includes('UUIDv7'), 'API_CONTRACT.md must justify UUIDv7');
  assert.ok(contractMd.includes('camelCase') && contractMd.includes('snake_case'), 'API_CONTRACT.md must state field mapping');

  // camelCase discipline for all control-plane JSON schemas (frozen IPC/health exceptions excluded)
  const exceptions = new Set(['hostStatus.json', 'livekitStatus.json', 'health.json', 'ready.json', 'hostHttpNotFound.json', 'ipcError.json']);
  for (const rel of allDocRelPaths().filter((p) => p.startsWith('schemas/') && p.endsWith('.json'))) {
    if (exceptions.has(path.posix.basename(rel))) continue;
    const doc = loadDoc(rel);
    const checkNames = (node, loc) => {
      if (node.properties) for (const k of Object.keys(node.properties)) {
        assert.match(k, /^[a-z][a-zA-Z0-9]*$/, `${rel} ${loc}: non-camelCase property ${k}`);
      }
      if (node.$defs) for (const [k, v] of Object.entries(node.$defs)) checkNames(v, `${loc}.$defs.${k}`);
    };
    checkNames(doc, '$');
  }
  // STUN-only ICE servers: no TURN
  const icePattern = loadDoc('schemas/common.json').$defs.iceServer.properties.urls.items.pattern;
  assert.match('stun:stun.example.com:3478', new RegExp(icePattern));
  assert.doesNotMatch('turn:turn.example.com:3478', new RegExp(icePattern));
});
