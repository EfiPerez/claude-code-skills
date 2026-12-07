// review-extract.js <schema.json> <pass-id> - the in-memory step between a reviewer and disk.
// stdin: a `codex exec --json` event stream (JSONL), or `claude -p --output-format json` output.
// stdout: the checked result only - the last agent message, secrets masked by pattern, schema-validated,
// with {pass, thread_id, redacted} added. Nothing raw is ever written: on any failure it prints only the
// pass identity and the error, and exits 1. (EXECUTION_MODEL.md, Invocation and Logging.)
const fs = require('fs');
const [schemaPath, pass] = process.argv.slice(2);
const fail = (msg) => { process.stdout.write(JSON.stringify({ pass, error: msg }) + '\n'); process.exit(1); };
let raw = ''; process.stdin.setEncoding('utf8');
process.stdin.on('data', (d) => { raw += d; });
process.stdin.on('end', () => {
  let text = null, threadId = null;
  const whole = (() => { try { return JSON.parse(raw); } catch { return null; } })();
  if (whole && typeof whole.result === 'string') { text = whole.result; threadId = whole.session_id || null; }
  else {
    for (const line of raw.split(/\r?\n/)) {
      let e; try { e = JSON.parse(line); } catch { continue; }
      if (e.type === 'thread.started' && e.thread_id) threadId = e.thread_id;
      if (e.type === 'item.completed' && e.item && e.item.type === 'agent_message' && typeof e.item.text === 'string') text = e.item.text;
    }
  }
  raw = null;
  if (text === null) fail('no agent message in the reviewer output');
  let redacted = 0;
  const patterns = [
    /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g,
    /\bAKIA[0-9A-Z]{16}\b/g,
    /\b(sk|rk)_(live|test)_[0-9A-Za-z]{8,}\b/g,
    /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/g,
    /\bAIza[0-9A-Za-z_-]{30,}\b/g,
    /(?<![A-Za-z0-9+/=])[A-Za-z0-9+/]{48,}={0,2}(?![A-Za-z0-9+/=])/g,
  ];
  for (const p of patterns) text = text.replace(p, () => { redacted++; return '[REDACTED]'; });
  const body = text.trim().replace(/^```(?:json)?\s*/, '').replace(/```\s*$/, '');
  // The parser's message quotes the input, so it is never passed on: a failed payload stays unlogged.
  let doc; try { doc = JSON.parse(body); } catch { fail('result is not JSON'); }
  const schema = JSON.parse(fs.readFileSync(schemaPath, 'utf8')), errs = [];
  const typeOf = (v) => v === null ? 'null' : Array.isArray(v) ? 'array' : Number.isInteger(v) ? 'integer' : typeof v;
  (function check(s, v, p) {
    if (!s) return;
    if (s.type) { const ts = [].concat(s.type), t = typeOf(v); if (!ts.includes(t) && !(t === 'integer' && ts.includes('number'))) errs.push(`${p}: type ${t}`); }
    if (s.enum && !s.enum.includes(v)) errs.push(`${p}: value not in enum`);
    if (typeOf(v) === 'object') {
      for (const r of s.required || []) if (!(r in v)) errs.push(`${p}: missing ${r}`);
      if (s.additionalProperties === false) for (const k of Object.keys(v)) if (!(s.properties || {})[k]) errs.push(`${p}: extra ${k}`);
      for (const [k, ss] of Object.entries(s.properties || {})) if (k in v) check(ss, v[k], p + '.' + k);
    }
    if (typeOf(v) === 'array' && s.items) v.forEach((x, i) => check(s.items, x, `${p}[${i}]`));
  })(schema, doc, '$');
  if (errs.length) fail('schema: ' + errs.slice(0, 5).join('; '));
  process.stdout.write(JSON.stringify({ pass, thread_id: threadId, redacted, result: doc }, null, 2) + '\n');
});
