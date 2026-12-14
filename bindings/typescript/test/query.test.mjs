// SPDX-License-Identifier: MIT OR Apache-2.0
import assert from "node:assert/strict";
import test from "node:test";
import { Observer } from "../dist/index.js";

function observe(hex) {
  return new Observer().feed(Uint8Array.from(Buffer.from(hex, "hex")));
}

test("classifies exact CSI grammars and declines near misses", () => {
  assert.deepEqual(observe("1b5b63")[0], {
    type: "query",
    range: [0n, 3n],
    kind: "da1",
    params: {},
  });
  assert.deepEqual(observe("1b5b3e63")[0], {
    type: "query",
    range: [0n, 4n],
    kind: "da2",
    params: {},
  });
  assert.deepEqual(observe("1b5b366e")[0], {
    type: "query",
    range: [0n, 4n],
    kind: "dsr_cpr",
    params: {},
  });
  assert.deepEqual(observe("1b5b3f323030342470")[0], {
    type: "query",
    range: [0n, 9n],
    kind: "decrqm",
    params: { private: true, param: 2004 },
  });
  assert.equal(observe("1b5b303a3163")[0].type, "csi");
});

test("classifies exact OSC query payloads", () => {
  assert.deepEqual(observe("1b5d31303b3f07")[0], {
    type: "query",
    range: [0n, 7n],
    kind: "osc_color_query",
    params: { osc_code: 10, color_index: null },
  });
  assert.deepEqual(observe("1b5d343b3235363b3f07")[0], {
    type: "query",
    range: [0n, 10n],
    kind: "osc_color_query",
    params: { osc_code: 4, color_index: 256 },
  });
  assert.deepEqual(observe("1b5d35323b633b3f07")[0], {
    type: "query",
    range: [0n, 9n],
    kind: "osc_clipboard_query",
    params: { selection_hex: "63" },
  });
  assert.equal(observe("1b5d35323b633b3f3b7807")[0].type, "osc");
});

test("classifies DCS queries only with the exact header", () => {
  assert.deepEqual(observe("1b502b71544e1b5c")[0], {
    type: "query",
    range: [0n, 8n],
    kind: "xtgettcap",
    params: { payload_hex: "544e" },
  });
  assert.deepEqual(observe("1b502471711b5c")[0], {
    type: "query",
    range: [0n, 7n],
    kind: "decrqss",
    params: { payload_hex: "71" },
  });
  assert.equal(observe("1b503f2b71544e1b5c")[0].type, "dcs");
});
