// Quantum Vault - Post-Quantum Cryptography for Cloudflare Workers
// Zig WASM FFI glue for ML-KEM-768, ML-DSA-65, and Hybrid ML-KEM+X25519
//
// Usage:
//   import wasm from "./quantum_vault.wasm";
//   import { QuantumVault } from "./quantum-vault.js";
//   const qv = new QuantumVault(wasm);

// Size constants (must match quantum_vault_ffi.zig)
const MLKEM768_EK_SIZE = 1184;
const MLKEM768_DK_SIZE = 2400;
const MLKEM768_CT_SIZE = 1088;
const MLKEM768_SS_SIZE = 32;

const MLDSA65_PK_SIZE = 1952;
const MLDSA65_SK_SIZE = 4032;
const MLDSA65_SIG_SIZE = 3309;
const MLDSA65_SEED_SIZE = 32;

const HYBRID_EK_SIZE = 1216;
const HYBRID_DK_SIZE = 2432;
const HYBRID_CT_SIZE = 1120;
const HYBRID_SS_SIZE = 32;

// The module's memory grows for a message and never shrinks.
export const MAX_MESSAGE_SIZE = 1024 * 1024;

export class MessageTooLarge extends RangeError {}

// Error code descriptions
const QV_ERRORS = {
  0: "success",
  [-1]: "invalid_parameter",
  [-2]: "rng_failure",
  [-3]: "memory_error",
  [-10]: "mlkem_invalid_ek",
  [-11]: "mlkem_invalid_dk",
  [-12]: "mlkem_invalid_ct",
  [-13]: "mlkem_encaps_failed",
  [-14]: "mlkem_decaps_failed",
  [-15]: "mlkem_keygen_failed",
  [-20]: "mldsa_invalid_pk",
  [-21]: "mldsa_invalid_sk",
  [-22]: "mldsa_invalid_sig",
  [-23]: "mldsa_signing_failed",
  [-24]: "mldsa_verification_failed",
  [-25]: "mldsa_keygen_failed",
  [-30]: "hybrid_keygen_failed",
  [-31]: "hybrid_encaps_failed",
  [-32]: "hybrid_decaps_failed",
  [-33]: "hybrid_invalid_pk",
  [-34]: "hybrid_invalid_sk",
};

function checkError(code, op) {
  if (code !== 0) {
    const name = QV_ERRORS[code] || `unknown_error_${code}`;
    throw new Error(`QuantumVault.${op}: ${name} (code ${code})`);
  }
}

function utf8(data) {
  const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
  if (bytes?.length > MAX_MESSAGE_SIZE) throw new MessageTooLarge(`QuantumVault: message exceeds ${MAX_MESSAGE_SIZE} bytes`);
  return bytes;
}

export class QuantumVault {
  #instance;
  #memory;
  #exports;

  /**
   * @param {WebAssembly.Module} wasmModule - Static import of the .wasm file
   */
  constructor(wasmModule) {
    // Cloudflare Workers: static WASM import gives us a Module, instantiate synchronously
    const instance = new WebAssembly.Instance(wasmModule, {
      env: {
        // Provide crypto-secure RNG to the Zig WASM module
        seedRandom: (ptr, len) => {
          const buf = new Uint8Array(this.#memory.buffer, ptr, len);
          crypto.getRandomValues(buf);
        },
      },
    });

    this.#instance = instance;
    this.#exports = instance.exports;
    this.#memory = instance.exports.memory;

    this.#base = this.#memory.buffer.byteLength;
  }

  // Buffers for the call in progress. They stand in pages added to the module's memory: below
  // those are its stack and its tables, which a longer input must never reach.
  #base = 0;
  #next = 0;

  #alloc(size) {
    const ptr = this.#next;
    const end = ptr + ((size + 7) & ~7);
    const missing = end - this.#memory.buffer.byteLength;
    if (missing > 0) this.#memory.grow(Math.ceil(missing / 65536)); // RangeError if there is no more
    this.#next = end;
    return ptr;
  }

  // One call, given its inputs with the length each must have (null: any). What it wrote is
  // wiped, or a later caller could find the keys of this one.
  #call(name, inputs, f) {
    const bytes = inputs.map(([what, data, length]) => {
      if (!(data instanceof Uint8Array)) throw new TypeError(`QuantumVault.${name}: ${what} must be a Uint8Array`);
      if (length !== null && data.length !== length) throw new RangeError(`QuantumVault.${name}: ${what} must have ${length} bytes`);
      return data;
    });
    this.#next = this.#base;
    try {
      return f(...bytes.map((data) => {
        const ptr = this.#alloc(Math.max(data.length, 1));
        this.#writeBytes(ptr, data);
        return ptr;
      }));
    } finally {
      new Uint8Array(this.#memory.buffer, this.#base, this.#next - this.#base).fill(0);
    }
  }

  #writeBytes(ptr, data) {
    new Uint8Array(this.#memory.buffer, ptr, data.length).set(data);
  }

  #readBytes(ptr, len) {
    return new Uint8Array(this.#memory.buffer, ptr, len).slice();
  }

  /** Get library version string */
  version() {
    const ptr = this.#exports.qv_version();
    const mem = new Uint8Array(this.#memory.buffer);
    let end = ptr;
    while (mem[end] !== 0) end++;
    return new TextDecoder().decode(mem.slice(ptr, end));
  }

  // ─── ML-KEM-768 ──────────────────────────────────────────────────────

  /** Generate ML-KEM-768 keypair → { ek: Uint8Array, dk: Uint8Array } */
  mlKemKeygen() {
    return this.#call("mlKemKeygen", [], () => {
      const kpPtr = this.#alloc(MLKEM768_EK_SIZE + MLKEM768_DK_SIZE);
      checkError(this.#exports.qv_mlkem768_keygen(kpPtr), "mlKemKeygen");
      return {
        ek: this.#readBytes(kpPtr, MLKEM768_EK_SIZE),
        dk: this.#readBytes(kpPtr + MLKEM768_EK_SIZE, MLKEM768_DK_SIZE),
      };
    });
  }

  /** Encapsulate with public key → { sharedSecret: Uint8Array, ciphertext: Uint8Array } */
  mlKemEncaps(ek) {
    return this.#call("mlKemEncaps", [["ek", ek, MLKEM768_EK_SIZE]], (ekPtr) => {
      const resultPtr = this.#alloc(MLKEM768_SS_SIZE + MLKEM768_CT_SIZE);
      checkError(this.#exports.qv_mlkem768_encaps(ekPtr, resultPtr), "mlKemEncaps");
      return {
        sharedSecret: this.#readBytes(resultPtr, MLKEM768_SS_SIZE),
        ciphertext: this.#readBytes(resultPtr + MLKEM768_SS_SIZE, MLKEM768_CT_SIZE),
      };
    });
  }

  /** Decapsulate with private key → Uint8Array (32-byte shared secret) */
  mlKemDecaps(dk, ciphertext) {
    const inputs = [["dk", dk, MLKEM768_DK_SIZE], ["ciphertext", ciphertext, MLKEM768_CT_SIZE]];
    return this.#call("mlKemDecaps", inputs, (dkPtr, ctPtr) => {
      const ssPtr = this.#alloc(MLKEM768_SS_SIZE);
      checkError(this.#exports.qv_mlkem768_decaps(dkPtr, ctPtr, ssPtr), "mlKemDecaps");
      return this.#readBytes(ssPtr, MLKEM768_SS_SIZE);
    });
  }

  // ─── ML-DSA-65 ───────────────────────────────────────────────────────

  /** Generate ML-DSA-65 keypair, from a 32-byte seed if given → { pk: Uint8Array, sk: Uint8Array } */
  mlDsaKeygen(seed = null) {
    const inputs = seed === null ? [] : [["seed", seed, MLDSA65_SEED_SIZE]];
    return this.#call("mlDsaKeygen", inputs, (seedPtr = 0) => {
      const kpPtr = this.#alloc(MLDSA65_PK_SIZE + MLDSA65_SK_SIZE);
      checkError(this.#exports.qv_mldsa65_keygen(kpPtr, seedPtr), "mlDsaKeygen");
      return {
        pk: this.#readBytes(kpPtr, MLDSA65_PK_SIZE),
        sk: this.#readBytes(kpPtr + MLDSA65_PK_SIZE, MLDSA65_SK_SIZE),
      };
    });
  }

  /** Sign message → Uint8Array (3309-byte signature) */
  mlDsaSign(sk, message, { randomized = true } = {}) {
    const msg = utf8(message);
    return this.#call("mlDsaSign", [["sk", sk, MLDSA65_SK_SIZE], ["message", msg, null]], (skPtr, msgPtr) => {
      const sigPtr = this.#alloc(MLDSA65_SIG_SIZE);
      checkError(this.#exports.qv_mldsa65_sign(skPtr, msgPtr, msg.length, sigPtr, randomized ? 1 : 0), "mlDsaSign");
      return this.#readBytes(sigPtr, MLDSA65_SIG_SIZE);
    });
  }

  /** Verify signature → boolean. A key or signature of another length is not valid. */
  mlDsaVerify(pk, message, signature) {
    if (pk.length !== MLDSA65_PK_SIZE || signature.length !== MLDSA65_SIG_SIZE) return false;
    const msg = utf8(message);
    const inputs = [["pk", pk, MLDSA65_PK_SIZE], ["message", msg, null], ["signature", signature, MLDSA65_SIG_SIZE]];
    return this.#call("mlDsaVerify", inputs, (pkPtr, msgPtr, sigPtr) =>
      this.#exports.qv_mldsa65_verify(pkPtr, msgPtr, msg.length, sigPtr) === 0);
  }

  /**
   * Sign with the STANDARD ML-DSA.Sign interface (FIPS 204): mu = H(tr ‖ 0x00 ‖ len(ctx) ‖ ctx ‖ M).
   * Interoperable with every conforming ML-DSA-65 implementation; `mlDsaSign` is the legacy
   * internal framing and is not. `context` is a string or Uint8Array of at most 255 bytes.
   */
  mlDsaSignWithContext(sk, message, context = new Uint8Array(0), { randomized = true } = {}) {
    const msg = utf8(message), ctx = utf8(context);
    if (ctx.length > 255) throw new RangeError("mlDsaSignWithContext: context exceeds 255 bytes");
    const inputs = [["sk", sk, MLDSA65_SK_SIZE], ["message", msg, null], ["context", ctx, null]];
    return this.#call("mlDsaSignWithContext", inputs, (skPtr, msgPtr, ctxPtr) => {
      const sigPtr = this.#alloc(MLDSA65_SIG_SIZE);
      const rc = this.#exports.qv_mldsa65_sign_v2(skPtr, msgPtr, msg.length, ctxPtr, ctx.length, sigPtr, randomized ? 1 : 0);
      checkError(rc, "mlDsaSignWithContext");
      return this.#readBytes(sigPtr, MLDSA65_SIG_SIZE);
    });
  }

  /** Verify a standard ML-DSA-65 signature (ours or anyone else's) → boolean */
  mlDsaVerifyWithContext(pk, message, signature, context = new Uint8Array(0)) {
    if (pk.length !== MLDSA65_PK_SIZE || signature.length !== MLDSA65_SIG_SIZE) return false;
    const msg = utf8(message), ctx = utf8(context);
    if (ctx.length > 255) return false;
    const inputs = [["pk", pk, MLDSA65_PK_SIZE], ["message", msg, null], ["context", ctx, null], ["signature", signature, MLDSA65_SIG_SIZE]];
    return this.#call("mlDsaVerifyWithContext", inputs, (pkPtr, msgPtr, ctxPtr, sigPtr) =>
      this.#exports.qv_mldsa65_verify_v2(pkPtr, msgPtr, msg.length, ctxPtr, ctx.length, sigPtr) === 0);
  }

  // ─── Hybrid ML-KEM+X25519 ────────────────────────────────────────────

  /** Generate hybrid keypair → { ek: Uint8Array, dk: Uint8Array } */
  hybridKeygen() {
    return this.#call("hybridKeygen", [], () => {
      const kpPtr = this.#alloc(HYBRID_EK_SIZE + HYBRID_DK_SIZE);
      checkError(this.#exports.qv_hybrid_keygen(kpPtr), "hybridKeygen");
      return {
        ek: this.#readBytes(kpPtr, HYBRID_EK_SIZE),
        dk: this.#readBytes(kpPtr + HYBRID_EK_SIZE, HYBRID_DK_SIZE),
      };
    });
  }

  /** Hybrid encapsulate → { sharedSecret: Uint8Array, ciphertext: Uint8Array } */
  hybridEncaps(ek) {
    return this.#call("hybridEncaps", [["ek", ek, HYBRID_EK_SIZE]], (ekPtr) => {
      const resultPtr = this.#alloc(HYBRID_SS_SIZE + HYBRID_CT_SIZE);
      checkError(this.#exports.qv_hybrid_encaps(ekPtr, resultPtr), "hybridEncaps");
      return {
        sharedSecret: this.#readBytes(resultPtr, HYBRID_SS_SIZE),
        ciphertext: this.#readBytes(resultPtr + HYBRID_SS_SIZE, HYBRID_CT_SIZE),
      };
    });
  }

  /** Hybrid decapsulate → Uint8Array (32-byte shared secret) */
  hybridDecaps(dk, ciphertext) {
    const inputs = [["dk", dk, HYBRID_DK_SIZE], ["ciphertext", ciphertext, HYBRID_CT_SIZE]];
    return this.#call("hybridDecaps", inputs, (dkPtr, ctPtr) => {
      const ssPtr = this.#alloc(HYBRID_SS_SIZE);
      checkError(this.#exports.qv_hybrid_decaps(dkPtr, ctPtr, ssPtr), "hybridDecaps");
      return this.#readBytes(ssPtr, HYBRID_SS_SIZE);
    });
  }

  // ─── Utilities ────────────────────────────────────────────────────────

  /** Constant-time byte comparison */
  constantTimeEqual(a, b) {
    if (a.length !== b.length) return false;
    return this.#call("constantTimeEqual", [["a", a, null], ["b", b, null]], (aPtr, bPtr) =>
      this.#exports.qv_constant_time_eq(aPtr, bPtr, a.length) === 1);
  }

  /** Securely zero a buffer in WASM memory */
  secureZero(ptr, len) {
    this.#exports.qv_secure_zero(ptr, len);
  }
}
