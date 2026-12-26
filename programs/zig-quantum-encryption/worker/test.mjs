// Run after `zig build wasm`: node worker/test.mjs
import assert from "node:assert/strict";
import fs from "node:fs";
import { webcrypto } from "node:crypto";
globalThis.crypto ??= webcrypto;

const source = fs.readFileSync(new URL("./quantum-vault.js", import.meta.url));
const glue = "data:text/javascript;base64," + source.toString("base64");
const { QuantumVault, MAX_MESSAGE_SIZE, MessageTooLarge } = await import(glue);
const wasm = new WebAssembly.Module(fs.readFileSync(new URL("../zig-out/bin/quantum_vault.wasm", import.meta.url)));
const qv = new QuantumVault(wasm);
const none = new Uint8Array(0);
const cut = (x) => x.slice(0, -1);
const more = (x) => new Uint8Array([...x, 0]);

const kem = qv.mlKemKeygen(), sent = qv.mlKemEncaps(kem.ek);
const hybrid = qv.hybridKeygen(), hsent = qv.hybridEncaps(hybrid.ek);
const dsa = qv.mlDsaKeygen(new Uint8Array(32).fill(7));
const sig = qv.mlDsaSign(dsa.sk, "message"), std = qv.mlDsaSignWithContext(dsa.sk, "message", "context");

function works() {
  assert.deepEqual(qv.mlKemDecaps(kem.dk, sent.ciphertext), sent.sharedSecret);
  assert.deepEqual(qv.hybridDecaps(hybrid.dk, hsent.ciphertext), hsent.sharedSecret);
  assert.deepEqual(qv.mlDsaKeygen(new Uint8Array(32).fill(7)), dsa);
  assert(qv.mlDsaVerify(dsa.pk, "message", sig) && !qv.mlDsaVerify(dsa.pk, "massage", sig));
  assert(qv.mlDsaVerifyWithContext(dsa.pk, "message", std, "context") && !qv.mlDsaVerifyWithContext(dsa.pk, "message", std));
  assert(qv.constantTimeEqual(sig, sig) && !qv.constantTimeEqual(sig, std) && qv.constantTimeEqual(none, none));
  assert.match(qv.version(), /^quantum-vault-pqc-\d/);
}
works();

// Inputs of another length are refused, whoever's key was used last.
for (const odd of [() => none, cut, more]) {
  for (const f of [
    () => qv.mlKemDecaps(odd(kem.dk), sent.ciphertext),
    () => qv.mlKemDecaps(kem.dk, odd(sent.ciphertext)),
    () => qv.mlKemEncaps(odd(kem.ek)),
    () => qv.hybridDecaps(odd(hybrid.dk), hsent.ciphertext),
    () => qv.hybridDecaps(hybrid.dk, odd(hsent.ciphertext)),
    () => qv.hybridEncaps(odd(hybrid.ek)),
    () => qv.mlDsaSign(odd(dsa.sk), "message"),
    () => qv.mlDsaSignWithContext(odd(dsa.sk), "message"),
    () => qv.mlDsaKeygen(odd(new Uint8Array(32))),
  ]) assert.throws(f, RangeError);
  assert(!qv.mlDsaVerify(odd(dsa.pk), "message", sig) && !qv.mlDsaVerify(dsa.pk, "message", odd(sig)));
  assert(!qv.mlDsaVerifyWithContext(odd(dsa.pk), "message", std, "context"));
  assert(!qv.mlDsaVerifyWithContext(dsa.pk, "message", odd(std), "context"));
}
assert.throws(() => qv.mlKemDecaps("a".repeat(2400), sent.ciphertext), TypeError);

// Long messages stay clear of the module's own memory.
for (const n of [1e5, MAX_MESSAGE_SIZE]) {
  assert(!qv.mlDsaVerify(dsa.pk, new Uint8Array(n), sig));
  works();
}
assert.throws(() => qv.mlDsaSign(dsa.sk, "a".repeat(MAX_MESSAGE_SIZE + 1)), MessageTooLarge);

// Nothing of a call is left in the pages that the glue code uses.
let memory;
const { Instance } = WebAssembly;
WebAssembly.Instance = function (m, i) { const x = new Instance(m, i); memory = x.exports.memory; return x; };
const other = new QuantumVault(wasm);
WebAssembly.Instance = Instance;
const own = memory.buffer.byteLength;
other.mlDsaSign(dsa.sk, "message");
other.mlKemDecaps(kem.dk, sent.ciphertext);
// Its hash of the public key is wrong, which the module tells only when it has the key.
assert.throws(() => other.mlKemDecaps(kem.dk.map((b, i) => b ^ (i === 2336)), sent.ciphertext), /mlkem_invalid_dk/);
assert(memory.buffer.byteLength > own && new Uint8Array(memory.buffer, own).every((b) => b === 0));

// index.js, with its imports put in.
globalThis.testWasm = wasm;
const index = fs.readFileSync(new URL("./index.js", import.meta.url), "utf8")
  .replace(/import wasm from .*/, "const wasm = globalThis.testWasm;").replace('"./quantum-vault.js"', JSON.stringify(glue));
const worker = (await import("data:text/javascript;base64," + Buffer.from(index).toString("base64"))).default;
const post = async (path, body) => {
  const r = await worker.fetch(new Request("http://x" + path, { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) }));
  return [r.status, await r.json()];
};
const b64 = (x) => Buffer.from(x).toString("base64");
const [, keys] = await post("/mlkem/keygen", {});
const [, enc] = await post("/mlkem/encaps", { ek: keys.ek });
assert.deepEqual(await post("/mlkem/decaps", { dk: keys.dk, ciphertext: enc.ciphertext }), [200, { shared_secret: enc.shared_secret }]);
assert.equal((await post("/mlkem/decaps", { dk: "", ciphertext: enc.ciphertext }))[0], 400);
const [ok, { signature }] = await post("/mldsa/sign", { sk: b64(dsa.sk), message: "m" });
assert.equal(ok, 200);
assert.equal((await post("/mldsa/sign", { sk: "", message: "m" }))[0], 400);
assert.deepEqual(await post("/mldsa/verify", { pk: b64(dsa.pk), message: "x".repeat(1e5), signature }), [200, { valid: false }]);
assert.deepEqual(await post("/mldsa/verify", { pk: b64(dsa.pk), message: "m", signature }), [200, { valid: true }]);
for (const n of [MAX_MESSAGE_SIZE + 1, 2e7]) assert.equal((await post("/mldsa/sign", { sk: b64(dsa.sk), message: "x".repeat(n) }))[0], 413);
for (const x of ["", "{", "null", "[]", { sk: 1, message: "m" }, { sk: "*", message: "m" }, { sk: b64(dsa.sk) }]) assert.equal((await post("/mldsa/sign", x))[0], 400);
assert.match((await post("/mldsa/sign", { sk: b64(dsa.sk), message: 1 }))[1].error, /message must be a string/);
assert.equal((await post("/mldsa/sign", { sk: b64(dsa.sk), message: "m", more: "x".repeat(2e7) }))[0], 413);
console.log("worker: passed");
