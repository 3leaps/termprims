// SPDX-License-Identifier: MIT OR Apache-2.0
import { Machine } from "./machine.js";
import {
  TerminalError,
  resolveLimits,
  type Limits,
  type Diagnostic,
  type Token,
} from "./model.js";
import { classify } from "./query.js";

export interface SanitizePolicy {
  allow_sgr?: boolean;
  invalid_utf8_mode?: "replace" | "omit";
  strip_bidi?: boolean;
}
export type DiscardReason =
  | Exclude<Diagnostic, "cancelled_control">
  | "suppressed_query"
  | "suppressed_clipboard"
  | "suppressed_title"
  | "suppressed_bell"
  | "suppressed_c0"
  | "suppressed_c1"
  | "suppressed_bidi"
  | "suppressed_control";
export interface Projection {
  output_bytes: Uint8Array;
  discarded_ranges: { start: bigint; end: bigint; reason: DiscardReason }[];
  reason_counts: Partial<Record<DiscardReason, number>>;
  had_incomplete_tail: boolean;
}
export function reasonFor(
  t: Token,
  embedded: boolean,
  policy: SanitizePolicy,
): DiscardReason | null {
  if (
    (t.type === "osc" || t.type === "csi" || t.type === "dcs") &&
    classify(t, embedded)
  )
    return "suppressed_query";
  switch (t.type) {
    case "text":
      return policy.strip_bidi !== false &&
        /^(?:e280a[a-e]|e281a[6-9]|e2808[ef]|d89c)$/.test(t.bytes_hex)
        ? "suppressed_bidi"
        : null;
    case "c0":
      if (t.byte === 9 || t.byte === 10 || t.byte === 13) return null;
      return t.byte === 7 ? "suppressed_bell" : "suppressed_c0";
    case "c1_scalar":
    case "c1_raw":
      return "suppressed_c1";
    case "diagnostic":
      return t.code === "cancelled_control" ? "incomplete_control" : t.code;
    case "osc":
      if (t.code === 52) return "suppressed_clipboard";
      if (t.code === 0 || t.code === 2) return "suppressed_title";
      return "suppressed_control";
    case "csi":
      if (
        policy.allow_sgr !== false &&
        t.final_byte === 109 &&
        t.private_marker === null &&
        !t.intermediates_hex &&
        !embedded
      )
        return null;
      return "suppressed_control";
    default:
      return "suppressed_control";
  }
}

export function sanitizeBuffer(
  bytes: Uint8Array,
  policy: SanitizePolicy = {},
  limits: Partial<Limits> = {},
): Projection {
  const resolved = resolveLimits(limits);
  if (bytes.length > resolved.max_buffer_bytes)
    throw new TerminalError("buffer_oversize");
  // Projection copies source runs after classification. Keep the source stable.
  bytes = new Uint8Array(bytes);
  const discarded_ranges: Projection["discarded_ranges"] = [];
  const reason_counts: Projection["reason_counts"] = {};
  let had_incomplete_tail = false;
  let finishing = false;
  // Copy contiguous admitted runs together. Only replacement can expand output.
  let output = new Uint8Array(bytes.length);
  let used = 0,
    run = 0;
  function reserve(n: number) {
    if (used + n <= output.length) return;
    const larger = new Uint8Array(Math.max(used + n, output.length * 2));
    larger.set(output);
    output = larger;
  }
  function flush(end: number) {
    reserve(end - run);
    output.set(bytes.subarray(run, end), used);
    used += end - run;
  }
  const machine = new Machine({ limits: resolved }, (token, embedded) => {
    if (embedded && token.type === "c0") return;
    const reason = reasonFor(token, embedded, policy);
    if (!reason) return;
    const [start, end] = token.range;
    if (
      finishing &&
      (reason === "incomplete_control" || reason === "incomplete_utf8")
    )
      had_incomplete_tail = true;
    // The primary diagnostic already owns this whole span (PRJ-05).
    if (discarded_ranges.at(-1)?.start === start) return;
    flush(Number(start));
    run = Number(end);
    discarded_ranges.push({ start, end, reason });
    reason_counts[reason] = (reason_counts[reason] ?? 0) + 1;
    if (
      (reason === "invalid_utf8" || reason === "incomplete_utf8") &&
      policy.invalid_utf8_mode !== "omit"
    ) {
      reserve(3);
      output.set([0xef, 0xbf, 0xbd], used);
      used += 3;
    }
  });
  machine.feed(bytes);
  finishing = true;
  machine.finish();
  flush(bytes.length);
  return {
    output_bytes: output.subarray(0, used),
    discarded_ranges,
    reason_counts,
    had_incomplete_tail,
  };
}

export function projectPlainText(
  bytes: Uint8Array,
  limits: Partial<Limits> = {},
): Projection {
  return sanitizeBuffer(bytes, { allow_sgr: false }, limits);
}
