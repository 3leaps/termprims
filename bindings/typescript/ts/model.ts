// SPDX-License-Identifier: MIT OR Apache-2.0
export const MAX_OFFSET = (1n << 64n) - 1n;
export const DEFAULT_LIMITS = Object.freeze({
  max_csi_params: 16,
  max_csi_subparams: 16,
  max_intermediates: 4,
  max_control_string_bytes: 4096,
  max_paste_bytes: 1048576,
  max_buffer_bytes: 16777216,
});
export type Limits = { [K in keyof typeof DEFAULT_LIMITS]: number };
const ceilings: Limits = {
  max_csi_params: 64,
  max_csi_subparams: 64,
  max_intermediates: 16,
  max_control_string_bytes: 65536,
  max_paste_bytes: 16777216,
  max_buffer_bytes: 67108864,
};

export class TerminalError extends Error {
  constructor(
    readonly code:
      | "invalid_origin"
      | "invalid_limits"
      | "stream_finished"
      | "offset_overflow"
      | "invalid_dimensions"
      | "invalid_viewer_id"
      | "invalid_clock"
      | "invalid_title"
      | "duplicate_viewer"
      | "unknown_viewer"
      | "viewer_limit_exceeded"
      | "backward_clock"
      | "buffer_oversize",
  ) {
    super(code);
  }
}
export class OffsetOverflow extends TerminalError {
  readonly max_offset = MAX_OFFSET;
  constructor(
    readonly current_offset: bigint,
    readonly attempted_bytes: number,
  ) {
    super("offset_overflow");
  }
}

export function resolveLimits(input: Partial<Limits> = {}): Limits {
  const limits = { ...DEFAULT_LIMITS, ...input };
  for (const key of Object.keys(ceilings) as (keyof Limits)[]) {
    const n = limits[key];
    if (!Number.isSafeInteger(n) || n < 1 || n > ceilings[key])
      throw new TerminalError("invalid_limits");
  }
  return limits;
}
export interface StreamOptions {
  initial_offset?: bigint;
  initial_knowledge?: "FreshTerminal" | "LateAttach";
  c1_mode?: "utf8_only" | "raw_8bit_c1";
  limits?: Partial<Limits>;
}
export type TriState =
  { status: "unknown" } | { status: "known"; enabled: boolean };
export type Range = [bigint, bigint];
export interface Param {
  value: number | null;
  subparams: (number | null)[];
}
interface Header {
  range: Range;
  intermediates_hex: string;
  final_byte: number;
}
interface Parameters {
  private_marker: number | null;
  params: Param[];
}
export interface Esc extends Header {
  type: "esc";
  had_embedded_c0_or_del: boolean;
}
export interface Csi extends Header, Parameters {
  type: "csi";
  had_embedded_c0_or_del: boolean;
}
type Terminator = "st" | "c1_st";
export interface Dcs extends Header, Parameters {
  type: "dcs";
  payload_hex: string;
  terminator: Terminator;
}
export interface Osc {
  type: "osc";
  range: Range;
  code: number | null;
  payload_hex: string;
  terminator: Terminator | "bel";
}
export type Diagnostic =
  | "invalid_utf8"
  | "incomplete_utf8"
  | "incomplete_control"
  | "cancelled_control"
  | "control_overflow"
  | "param_overflow"
  | "malformed_control";
export type Token =
  | Esc
  | Csi
  | Dcs
  | Osc
  | { type: "text"; range: Range; bytes_hex: string }
  | { type: "c0" | "c1_raw"; range: Range; byte: number }
  | { type: "c1_scalar"; range: Range; codepoint: number }
  | {
      type: "control_string";
      range: Range;
      kind: "sos" | "pm" | "apc";
      payload_hex: string;
      terminator: Terminator;
    }
  | { type: "diagnostic"; range: Range; code: Diagnostic };
