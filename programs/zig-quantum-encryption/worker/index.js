// Cloudflare Worker: Post-Quantum Cryptography API
// An example. It takes and gives secret keys over HTTP, from anybody: whoever runs it, or sees its
// traffic or logs, has them. Not to be put on the net as it is.
// Static WASM import (required by Workers — no WebAssembly.compile at runtime)
import wasm from "./quantum_vault.wasm";
import { MAX_MESSAGE_SIZE, MessageTooLarge, QuantumVault } from "./quantum-vault.js";

const qv = new QuantumVault(wasm);

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function b64(bytes) {
  return btoa(String.fromCharCode(...bytes));
}

function unb64(str) {
  return new Uint8Array([...atob(str)].map((c) => c.charCodeAt(0)));
}

// A message of the full size may be six times as long in JSON.
const MAX_BODY_SIZE = 6 * MAX_MESSAGE_SIZE + 65536;

async function body(request) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request.body ?? []) {
    size += chunk.length;
    if (size > MAX_BODY_SIZE) throw new MessageTooLarge("request body too large");
    chunks.push(chunk);
  }
  const data = JSON.parse(await new Blob(chunks).text());
  if (data === null || typeof data !== "object") throw new TypeError("the body must be a JSON object");
  return data;
}

function field(data, name) {
  if (typeof data[name] !== "string") throw new TypeError(`${name} must be a string`);
  return data[name];
}

function bytes(data, name) {
  const text = field(data, name);
  try {
    return unb64(text);
  } catch {
    throw new TypeError(`${name} must be base64`);
  }
}

export default {
  async fetch(request) {
    const url = new URL(request.url);
    const path = url.pathname;

    try {
      // ─── ML-KEM-768 Key Exchange ──────────────────────────────

      if (path === "/mlkem/keygen" && request.method === "POST") {
        const { ek, dk } = qv.mlKemKeygen();
        return json({ ek: b64(ek), dk: b64(dk) });
      }

      if (path === "/mlkem/encaps" && request.method === "POST") {
        const data = await body(request);
        const { sharedSecret, ciphertext } = qv.mlKemEncaps(bytes(data, "ek"));
        return json({ shared_secret: b64(sharedSecret), ciphertext: b64(ciphertext) });
      }

      if (path === "/mlkem/decaps" && request.method === "POST") {
        const data = await body(request);
        const ss = qv.mlKemDecaps(bytes(data, "dk"), bytes(data, "ciphertext"));
        return json({ shared_secret: b64(ss) });
      }

      // ─── ML-DSA-65 Signatures ─────────────────────────────────

      if (path === "/mldsa/keygen" && request.method === "POST") {
        const { pk, sk } = qv.mlDsaKeygen();
        return json({ pk: b64(pk), sk: b64(sk) });
      }

      if (path === "/mldsa/sign" && request.method === "POST") {
        const data = await body(request);
        const sig = qv.mlDsaSign(bytes(data, "sk"), field(data, "message"));
        return json({ signature: b64(sig) });
      }

      if (path === "/mldsa/verify" && request.method === "POST") {
        const data = await body(request);
        const valid = qv.mlDsaVerify(bytes(data, "pk"), field(data, "message"), bytes(data, "signature"));
        return json({ valid });
      }

      // ─── Hybrid ML-KEM+X25519 ─────────────────────────────────

      if (path === "/hybrid/keygen" && request.method === "POST") {
        const { ek, dk } = qv.hybridKeygen();
        return json({ ek: b64(ek), dk: b64(dk) });
      }

      if (path === "/hybrid/encaps" && request.method === "POST") {
        const data = await body(request);
        const { sharedSecret, ciphertext } = qv.hybridEncaps(bytes(data, "ek"));
        return json({ shared_secret: b64(sharedSecret), ciphertext: b64(ciphertext) });
      }

      if (path === "/hybrid/decaps" && request.method === "POST") {
        const data = await body(request);
        const ss = qv.hybridDecaps(bytes(data, "dk"), bytes(data, "ciphertext"));
        return json({ shared_secret: b64(ss) });
      }

      // ─── Info ──────────────────────────────────────────────────

      if (path === "/" || path === "/version") {
        return json({
          name: "quantum-vault-worker",
          version: qv.version(),
          algorithms: ["ML-KEM-768", "ML-DSA-65", "Hybrid-ML-KEM-X25519"],
          endpoints: [
            "POST /mlkem/keygen",
            "POST /mlkem/encaps",
            "POST /mlkem/decaps",
            "POST /mldsa/keygen",
            "POST /mldsa/sign",
            "POST /mldsa/verify",
            "POST /hybrid/keygen",
            "POST /hybrid/encaps",
            "POST /hybrid/decaps",
          ],
        });
      }

      return json({ error: "not_found" }, 404);
    } catch (e) {
      if (e instanceof MessageTooLarge) return json({ error: "message_too_large" }, 413);
      if (e instanceof RangeError || e instanceof TypeError || e instanceof SyntaxError) return json({ error: e.message }, 400);
      return json({ error: e.message }, 500);
    }
  },
};
