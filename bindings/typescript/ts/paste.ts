// SPDX-License-Identifier: MIT OR Apache-2.0

import { resolveLimits, type Limits, type TriState } from "./model.js";
import { utf8Width, validContinuation } from "./utf8.js";

export type PasteDecision = "allow" | "confirm" | "reject";
export type PasteFraming = "none" | "unframed" | "bracketed";
export type PasteReason =
  | "paste_oversize"
  | "invalid_utf8"
  | "embedded_bracketed_paste_marker"
  | "forbidden_c0_control"
  | "forbidden_c1_control"
  | "multiline_unknown_mode"
  | "multiline_unbracketed"
  | "trailing_newline_unbracketed"
  | "bidi_override"
  | "invisible_format_char"
  | "multiline_bracketed";

export interface PastePolicy {
  readonly unknown_mode_multiline?: "reject" | "confirm";
  readonly allow_unbracketed_multiline?: boolean;
  readonly confirm_multiline_bracketed?: boolean;
  readonly bidi_policy?: PasteDecision;
  readonly invisible_format_policy?: PasteDecision;
}

export interface ObservedPasteMode {
  readonly bracketed_paste: TriState;
}

export interface AffectedRange {
  readonly start: bigint;
  readonly end: bigint;
  readonly reason: PasteReason;
}

export interface PasteAssessment {
  readonly decision: PasteDecision;
  readonly reasons: readonly PasteReason[];
  readonly affected_ranges: readonly AffectedRange[];
  readonly line_count: number;
  readonly line_break_count: number;
  readonly has_trailing_newline: boolean;
  readonly proposed_content: Uint8Array | null;
  readonly framing: PasteFraming;
}

export interface PasteConfirmation {
  readonly expected_decision: PasteDecision;
  readonly expected_framing: PasteFraming;
  readonly expected_reasons: readonly PasteReason[];
}

export interface PastePlan {
  readonly bytes: Uint8Array;
  readonly framing: Exclude<PasteFraming, "none">;
}

export interface PastePrepared {
  readonly assessment: PasteAssessment;
  readonly plan: PastePlan;
}

export interface PasteRefusal {
  readonly assessment: PasteAssessment;
  readonly plan: null;
  readonly code:
    | "confirmation_required"
    | "rejected"
    | "mode_changed"
    | "confirmation_stale";
}

const REASON_PRIORITY: readonly PasteReason[] = [
  "paste_oversize",
  "invalid_utf8",
  "embedded_bracketed_paste_marker",
  "forbidden_c0_control",
  "forbidden_c1_control",
  "multiline_unknown_mode",
  "multiline_unbracketed",
  "trailing_newline_unbracketed",
  "bidi_override",
  "invisible_format_char",
  "multiline_bracketed",
];

const OPEN_BRACKETED = new Uint8Array([0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e]);
const CLOSE_BRACKETED = new Uint8Array([0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]);

function isMarker(
  bytes: Uint8Array,
  start: number,
  prefixLength: number,
): boolean {
  const end = start + prefixLength + 4;
  if (end > bytes.length) return false;
  const marker = bytes[start + prefixLength];
  return (
    marker === 0x32 &&
    bytes[start + prefixLength + 1] === 0x30 &&
    (bytes[start + prefixLength + 2] === 0x30 ||
      bytes[start + prefixLength + 2] === 0x31) &&
    bytes[start + prefixLength + 3] === 0x7e
  );
}

function scalarAt(
  bytes: Uint8Array,
  start: number,
): { width: number; codepoint: number } | null {
  const lead = bytes[start];
  if (lead === undefined) return null;
  const width = utf8Width(lead);
  if (width < 2 || start + width > bytes.length) return null;
  for (let index = 1; index < width; index += 1) {
    const next = bytes[start + index];
    if (next === undefined || !validContinuation(lead, index, next))
      return null;
  }
  let codepoint = lead & ((1 << (8 - width - 1)) - 1);
  for (let index = 1; index < width; index += 1)
    codepoint = (codepoint << 6) | (bytes[start + index]! & 63);
  return { width, codepoint };
}

function invalidSubpartLength(bytes: Uint8Array, start: number): number {
  const lead = bytes[start];
  if (lead === undefined || lead < 0xc2 || lead > 0xf4) return 1;
  const width = utf8Width(lead);
  let length = 1;
  for (
    let index = 1;
    index < width && start + index < bytes.length;
    index += 1
  ) {
    const next = bytes[start + index];
    if (next === undefined || !validContinuation(lead, index, next)) break;
    length += 1;
  }
  return length;
}

function isBidiOverride(codepoint: number): boolean {
  return (
    (codepoint >= 0x202a && codepoint <= 0x202e) ||
    (codepoint >= 0x2066 && codepoint <= 0x2069) ||
    codepoint === 0x200e ||
    codepoint === 0x200f ||
    codepoint === 0x061c
  );
}

function isInvisibleFormat(codepoint: number, start: number): boolean {
  return (
    (codepoint >= 0x200b && codepoint <= 0x200d) ||
    (codepoint >= 0x2060 && codepoint <= 0x2064) ||
    codepoint === 0x00ad ||
    (codepoint === 0xfeff && start > 0)
  );
}

function equalReasons(
  left: readonly PasteReason[],
  right: readonly PasteReason[],
): boolean {
  return (
    left.length === right.length &&
    left.every((reason, index) => reason === right[index])
  );
}

function resolvedPolicy(policy: PastePolicy) {
  return {
    unknown_mode_multiline: policy.unknown_mode_multiline ?? "reject",
    allow_unbracketed_multiline: policy.allow_unbracketed_multiline ?? true,
    confirm_multiline_bracketed: policy.confirm_multiline_bracketed ?? false,
    bidi_policy: policy.bidi_policy ?? "confirm",
    invisible_format_policy: policy.invisible_format_policy ?? "confirm",
  } as const;
}

function highestDecision(
  current: PasteDecision,
  next: PasteDecision,
): PasteDecision {
  const rank: Record<PasteDecision, number> = {
    allow: 0,
    confirm: 1,
    reject: 2,
  };
  return rank[next] > rank[current] ? next : current;
}

/** Assess a complete paste without modifying it. All ranges are byte offsets. */
export function assessPaste(
  bytes: Uint8Array,
  policy: PastePolicy = {},
  observedMode: ObservedPasteMode,
  limits: Partial<Limits> = {},
): PasteAssessment {
  const resolvedLimits = resolveLimits(limits);
  if (bytes.length > resolvedLimits.max_paste_bytes) {
    return {
      decision: "reject",
      reasons: ["paste_oversize"],
      affected_ranges: [
        { start: 0n, end: BigInt(bytes.length), reason: "paste_oversize" },
      ],
      line_count: 0,
      line_break_count: 0,
      has_trailing_newline: false,
      proposed_content: null,
      framing: "none",
    };
  }

  // Use one bounded snapshot for scanning, preview and preparation.
  bytes = new Uint8Array(bytes);
  const settings = resolvedPolicy(policy);
  const ranges: AffectedRange[] = [];
  const actions = new Map<PasteReason, PasteDecision>();
  const add = (
    start: number,
    end: number,
    reason: PasteReason,
    action: PasteDecision,
  ): void => {
    ranges.push({ start: BigInt(start), end: BigInt(end), reason });
    actions.set(
      reason,
      highestDecision(actions.get(reason) ?? "allow", action),
    );
  };

  let lineBreakCount = 0;
  let hasTrailingNewline = false;
  const mode = observedMode.bracketed_paste;
  for (let index = 0; index < bytes.length;) {
    const byte = bytes[index]!;
    if (byte === 13 || byte === 10) {
      const end = index + (byte === 13 && bytes[index + 1] === 10 ? 2 : 1);
      lineBreakCount++;
      hasTrailingNewline = end === bytes.length;
      if (mode.status === "unknown")
        add(
          index,
          end,
          "multiline_unknown_mode",
          settings.unknown_mode_multiline,
        );
      else if (mode.enabled)
        add(
          index,
          end,
          "multiline_bracketed",
          settings.confirm_multiline_bracketed ? "confirm" : "allow",
        );
      else {
        const action = settings.allow_unbracketed_multiline
          ? "confirm"
          : "reject";
        // Only a single terminal line break can leave line_count at one.
        if (!hasTrailingNewline || lineBreakCount > 1)
          add(index, end, "multiline_unbracketed", action);
        if (hasTrailingNewline)
          add(index, end, "trailing_newline_unbracketed", action);
      }
      index = end;
      continue;
    }
    if (
      byte === 0x1b &&
      bytes[index + 1] === 0x5b &&
      isMarker(bytes, index, 2)
    ) {
      add(index, index + 6, "embedded_bracketed_paste_marker", "reject");
      index += 6;
      continue;
    }
    if (byte === 0x9b && isMarker(bytes, index, 1)) {
      add(index, index + 5, "embedded_bracketed_paste_marker", "reject");
      index += 5;
      continue;
    }
    if (
      byte === 0xc2 &&
      bytes[index + 1] === 0x9b &&
      isMarker(bytes, index, 2)
    ) {
      add(index, index + 6, "embedded_bracketed_paste_marker", "reject");
      index += 6;
      continue;
    }
    const scalar = scalarAt(bytes, index);
    if (scalar !== null) {
      if (scalar.codepoint >= 0x80 && scalar.codepoint <= 0x9f)
        add(index, index + scalar.width, "forbidden_c1_control", "reject");
      else if (isBidiOverride(scalar.codepoint))
        add(index, index + scalar.width, "bidi_override", settings.bidi_policy);
      else if (isInvisibleFormat(scalar.codepoint, index))
        add(
          index,
          index + scalar.width,
          "invisible_format_char",
          settings.invisible_format_policy,
        );
      index += scalar.width;
      continue;
    }
    if (byte <= 0x7f) {
      if (
        byte <= 0x08 ||
        byte === 0x0b ||
        byte === 0x0c ||
        (byte >= 0x0e && byte <= 0x1f) ||
        byte === 0x7f
      )
        add(index, index + 1, "forbidden_c0_control", "reject");
      index += 1;
    } else if (byte >= 0x80 && byte <= 0x9f) {
      add(index, index + 1, "forbidden_c1_control", "reject");
      index += 1;
    } else {
      const length = invalidSubpartLength(bytes, index);
      add(index, index + length, "invalid_utf8", "reject");
      index += length;
    }
  }

  const lineCount =
    lineBreakCount + (bytes.length && !hasTrailingNewline ? 1 : 0);
  const reasons = REASON_PRIORITY.filter((reason) => actions.has(reason));
  const decision = reasons.reduce<PasteDecision>(
    (current, reason) =>
      highestDecision(current, actions.get(reason) ?? "allow"),
    "allow",
  );
  const framing: PasteFraming =
    decision === "reject"
      ? "none"
      : observedMode.bracketed_paste.status === "known" &&
          observedMode.bracketed_paste.enabled
        ? "bracketed"
        : "unframed";
  return {
    decision,
    reasons,
    affected_ranges: ranges,
    line_count: lineCount,
    line_break_count: lineBreakCount,
    has_trailing_newline: hasTrailingNewline,
    proposed_content: decision === "reject" ? null : bytes,
    framing,
  };
}

/** Reassess and return a framed write plan only when the current result is admissible. */
export function preparePaste(
  bytes: Uint8Array,
  policy: PastePolicy = {},
  observedMode: ObservedPasteMode,
  confirmation: PasteConfirmation | null = null,
  limits: Partial<Limits> = {},
): PastePrepared | PasteRefusal {
  const assessment = assessPaste(bytes, policy, observedMode, limits);
  if (assessment.decision === "reject")
    return { assessment, plan: null, code: "rejected" };
  if (assessment.decision === "confirm" && confirmation === null)
    return { assessment, plan: null, code: "confirmation_required" };
  if (confirmation !== null) {
    if (confirmation.expected_framing !== assessment.framing)
      return { assessment, plan: null, code: "mode_changed" };
    if (
      confirmation.expected_decision !== assessment.decision ||
      !equalReasons(confirmation.expected_reasons, assessment.reasons)
    )
      return { assessment, plan: null, code: "confirmation_stale" };
  }
  bytes = assessment.proposed_content!;
  const planBytes =
    assessment.framing === "bracketed"
      ? new Uint8Array(
          OPEN_BRACKETED.length + bytes.length + CLOSE_BRACKETED.length,
        )
      : new Uint8Array(bytes);
  if (assessment.framing === "bracketed") {
    planBytes.set(OPEN_BRACKETED, 0);
    planBytes.set(bytes, OPEN_BRACKETED.length);
    planBytes.set(CLOSE_BRACKETED, OPEN_BRACKETED.length + bytes.length);
  }
  return {
    assessment,
    plan: {
      bytes: planBytes,
      framing: assessment.framing as Exclude<PasteFraming, "none">,
    },
  };
}
