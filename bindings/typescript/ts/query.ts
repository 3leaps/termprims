// SPDX-License-Identifier: MIT OR Apache-2.0

import type { Csi, Dcs, Osc, Range } from "./model.js";

type EmptyParams = Record<never, never>;

type QueryParams = {
  da1: EmptyParams;
  da2: EmptyParams;
  da3: EmptyParams;
  dsr_status: EmptyParams;
  dsr_cpr: EmptyParams;
  decxcpr: EmptyParams;
  decrqm: { private: boolean; param: number };
  xtversion: EmptyParams;
  kitty_keyboard_query: EmptyParams;
  osc_color_query: { osc_code: number; color_index: number | null };
  osc_clipboard_query: { selection_hex: string };
  xtgettcap: { payload_hex: string };
  decrqss: { payload_hex: string };
  window_ops_query: { op: number };
};

/** A QRY-01 event whose `kind` narrows the shape of `params`. */
export type Query = {
  [Kind in keyof QueryParams]: {
    type: "query";
    range: Range;
    kind: Kind;
    params: QueryParams[Kind];
  };
}[keyof QueryParams];

function query<Kind extends keyof QueryParams>(
  range: Range,
  kind: Kind,
  params: QueryParams[Kind],
): Extract<Query, { kind: Kind }> {
  return { type: "query", range, kind, params } as Extract<
    Query,
    { kind: Kind }
  >;
}

function noSubparams(event: Csi | Dcs): boolean {
  return event.params.every((parameter) => parameter.subparams.length === 0);
}

function exactOne(event: Csi | Dcs, value: number): boolean {
  return (
    event.params.length === 1 &&
    event.params[0]?.value === value &&
    noSubparams(event)
  );
}

function daParams(event: Csi): boolean {
  return (
    event.params.length === 0 ||
    (event.params.length === 1 &&
      (event.params[0]?.value === null || event.params[0]?.value === 0) &&
      event.params[0]?.subparams.length === 0)
  );
}

function byteAt(hex: string, offset: number): number {
  return Number.parseInt(hex.slice(offset * 2, offset * 2 + 2), 16);
}

function classifyCsi(event: Csi, embedded: boolean): Query | undefined {
  if (embedded || event.had_embedded_c0_or_del) return undefined;

  const base = event.intermediates_hex === "";
  if (event.final_byte === 0x63 && base && daParams(event)) {
    if (event.private_marker === null) return query(event.range, "da1", {});
    if (event.private_marker === 0x3e) return query(event.range, "da2", {});
    if (event.private_marker === 0x3d) return query(event.range, "da3", {});
  }
  if (event.final_byte === 0x6e && base) {
    if (event.private_marker === null && exactOne(event, 5))
      return query(event.range, "dsr_status", {});
    if (event.private_marker === null && exactOne(event, 6))
      return query(event.range, "dsr_cpr", {});
    if (event.private_marker === 0x3f && exactOne(event, 6))
      return query(event.range, "decxcpr", {});
  }
  if (
    event.final_byte === 0x70 &&
    event.intermediates_hex === "24" &&
    (event.private_marker === null || event.private_marker === 0x3f) &&
    event.params.length === 1 &&
    noSubparams(event)
  ) {
    const parameter = event.params[0]?.value;
    if (parameter !== null && parameter !== undefined) {
      return query(event.range, "decrqm", {
        private: event.private_marker === 0x3f,
        param: parameter,
      });
    }
  }
  if (
    event.final_byte === 0x71 &&
    event.private_marker === 0x3e &&
    base &&
    daParams(event)
  ) {
    return query(event.range, "xtversion", {});
  }
  if (
    event.final_byte === 0x75 &&
    event.private_marker === 0x3f &&
    base &&
    event.params.length === 0
  ) {
    return query(event.range, "kitty_keyboard_query", {});
  }
  if (
    event.final_byte === 0x74 &&
    event.private_marker === null &&
    base &&
    event.params.length === 1 &&
    noSubparams(event)
  ) {
    const operation = event.params[0]?.value;
    if (
      operation === 14 ||
      operation === 16 ||
      operation === 18 ||
      operation === 19 ||
      operation === 20 ||
      operation === 21
    ) {
      return query(event.range, "window_ops_query", { op: operation });
    }
  }
  return undefined;
}

function classifyOsc(event: Osc, embedded: boolean): Query | undefined {
  if (embedded) return undefined;
  const payload = event.payload_hex;
  const length = payload.length / 2;
  if (
    (event.code === 10 || event.code === 11 || event.code === 12) &&
    payload === "3f"
  ) {
    return query(event.range, "osc_color_query", {
      osc_code: event.code,
      color_index: null,
    });
  }
  if (event.code === 4) {
    let separator = -1;
    let decimal = 0;
    for (let index = 0; index < length; index += 1) {
      const byte = byteAt(payload, index);
      if (byte === 0x3b) {
        if (separator !== -1) return undefined;
        separator = index;
      } else if (separator === -1) {
        if (byte < 0x30 || byte > 0x39) return undefined;
        decimal = decimal * 10 + byte - 0x30;
        if (decimal > 0xffff) return undefined;
      }
    }
    if (
      separator > 0 &&
      separator + 2 === length &&
      byteAt(payload, length - 1) === 0x3f
    ) {
      return query(event.range, "osc_color_query", {
        osc_code: 4,
        color_index: decimal,
      });
    }
  }
  if (event.code === 52) {
    let separator = -1;
    for (let index = 0; index < length; index += 1) {
      if (byteAt(payload, index) === 0x3b) {
        if (separator !== -1) return undefined;
        separator = index;
      }
    }
    if (
      separator >= 0 &&
      separator + 2 === length &&
      byteAt(payload, length - 1) === 0x3f
    ) {
      return query(event.range, "osc_clipboard_query", {
        selection_hex: payload.slice(0, separator * 2),
      });
    }
  }
  return undefined;
}

function classifyDcs(event: Dcs, embedded: boolean): Query | undefined {
  if (
    embedded ||
    event.private_marker !== null ||
    event.params.length !== 0 ||
    event.final_byte !== 0x71
  )
    return undefined;
  if (event.intermediates_hex === "2b")
    return query(event.range, "xtgettcap", { payload_hex: event.payload_hex });
  if (event.intermediates_hex === "24")
    return query(event.range, "decrqss", { payload_hex: event.payload_hex });
  return undefined;
}

/** Classifies the exact QRY-01 grammars. */
export function classify(
  event: Csi | Osc | Dcs,
  embedded: boolean,
): Query | undefined {
  switch (event.type) {
    case "csi":
      return classifyCsi(event, embedded);
    case "osc":
      return classifyOsc(event, embedded);
    case "dcs":
      return classifyDcs(event, embedded);
  }
}
