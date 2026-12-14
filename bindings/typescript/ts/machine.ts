// SPDX-License-Identifier: MIT OR Apache-2.0
import {
  MAX_OFFSET,
  OffsetOverflow,
  TerminalError,
  resolveLimits,
  type Diagnostic,
  type Limits,
  type Param,
  type Range,
  type StreamOptions,
  type Token,
} from "./model.js";
import { utf8Width, validContinuation } from "./utf8.js";

const digits = Array.from({ length: 256 }, (_, i) =>
  i.toString(16).padStart(2, "0"),
);
function hex(bytes: number[]) {
  return bytes.map((b) => digits[b]).join("");
}
function emptySlot(): Param {
  return { value: null, subparams: [] };
}
type Family = "esc" | "csi" | "dcs" | "osc" | "sos" | "pm" | "apc";
type Cause = "control_overflow" | "param_overflow" | "malformed_control";
type Sink = (token: Token, embedded: boolean) => void;

// Header and string states share one bounded sequence. A pending cause
// suppresses retention until a terminal transition decides the span.
class Sequence {
  marker: number | null = null;
  params: Param[] = [];
  mid: number[] = [];
  embedded = false;
  body: number[] = [];
  final = 0;
  string = false;
  pendingEsc = false;
  cause?: Cause;
  constructor(
    readonly start: bigint,
    public family: Family,
  ) {}
  parameter(b: number, limits: Limits) {
    if (!this.params.length) this.params.push(emptySlot());
    const slot = this.params.at(-1)!;
    const sub = slot.subparams;
    if (b === 0x3b) {
      if (this.params.length === limits.max_csi_params)
        this.cause = "param_overflow";
      else this.params.push(emptySlot());
    } else if (b === 0x3a) {
      if (sub.length === limits.max_csi_subparams)
        this.cause = "param_overflow";
      else sub.push(null);
    } else {
      const next = (n: number | null) =>
        Math.min(65535, (n ?? 0) * 10 + b - 48);
      if (sub.length) sub[sub.length - 1] = next(sub.at(-1) ?? null);
      else slot.value = next(slot.value);
    }
  }
}

function introduce(seq: Sequence, b: number) {
  switch (b) {
    case 0x5b:
      seq.family = "csi";
      break;
    case 0x50:
      seq.family = "dcs";
      break;
    case 0x5d:
      seq.family = "osc";
      break;
    case 0x58:
      seq.family = "sos";
      break;
    case 0x5e:
      seq.family = "pm";
      break;
    case 0x5f:
      seq.family = "apc";
      break;
    default:
      return false;
  }
  seq.string = seq.family !== "dcs" && seq.family !== "csi";
  return true;
}

function oscFields(body: number[]) {
  let code = 0;
  let i = 0;
  for (; i < body.length && body[i] !== 59; i++) {
    const b = body[i]!;
    code = code * 10 + b - 48;
    if (b < 48 || b > 57 || code > 65535)
      return { code: null, payload_hex: hex(body) };
  }
  return i === 0
    ? { code: null, payload_hex: hex(body) }
    : { code, payload_hex: hex(body.slice(i + 1)) };
}

export class Machine {
  offset: bigint;
  finished = false;
  private readonly limits: Limits;
  private readonly raw: boolean;
  private seq: Sequence | null = null;
  private pending: number[] = [];
  constructor(
    options: StreamOptions,
    private readonly emit: Sink,
  ) {
    this.offset =
      options.initial_offset === undefined ? 0n : options.initial_offset;
    if (
      typeof this.offset !== "bigint" ||
      this.offset < 0n ||
      this.offset > MAX_OFFSET
    )
      throw new TerminalError("invalid_origin");
    this.limits = resolveLimits(options.limits);
    this.raw = options.c1_mode === "raw_8bit_c1";
  }
  gap() {
    this.seq = null;
    this.pending = [];
  }
  private diagnostic(code: Diagnostic, start: bigint, end: bigint) {
    this.emit({ type: "diagnostic", code, range: [start, end] }, false);
  }
  private abort(s: Sequence, end: bigint) {
    if (s.cause) this.diagnostic(s.cause, s.start, end);
    this.diagnostic("incomplete_control", s.start, end);
    this.seq = null;
  }
  finish() {
    if (this.finished) return;
    if (this.pending.length)
      this.diagnostic(
        "incomplete_utf8",
        this.offset - BigInt(this.pending.length),
        this.offset,
      );
    if (this.seq) this.abort(this.seq, this.offset);
    this.gap();
    this.finished = true;
  }
  feed(bytes: Uint8Array) {
    if (this.finished) throw new TerminalError("stream_finished");
    if (BigInt(bytes.length) > MAX_OFFSET - this.offset)
      throw new OffsetOverflow(this.offset, bytes.length);
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i]!;
      const pos = this.offset++;
      if (this.seq) {
        this.control(this.seq, b, pos);
        continue;
      }
      if (this.pending.length) {
        const lead = this.pending[0]!;
        const start = pos - BigInt(this.pending.length);
        if (validContinuation(lead, this.pending.length, b)) {
          this.pending.push(b);
          if (this.pending.length === utf8Width(lead)) {
            const range: Range = [start, this.offset];
            if (lead === 0xc2 && b <= 0x9f)
              this.emit({ type: "c1_scalar", range, codepoint: b }, false);
            else
              this.emit(
                { type: "text", range, bytes_hex: hex(this.pending) },
                false,
              );
            this.pending = [];
          }
          continue;
        }
        this.diagnostic("invalid_utf8", start, pos);
        this.pending = [];
      }
      this.ground(b, pos);
    }
  }
  private ground(b: number, pos: bigint) {
    const range: Range = [pos, this.offset];
    if (b === 27) this.seq = new Sequence(pos, "esc");
    else if (b < 32 || b === 127)
      this.emit({ type: "c0", byte: b, range }, false);
    else if (b < 127)
      this.emit({ type: "text", bytes_hex: digits[b]!, range }, false);
    else if (this.raw && b <= 0x9f) {
      const s = new Sequence(pos, "esc");
      if (introduce(s, b - 0x40)) this.seq = s;
      else this.emit({ type: "c1_raw", byte: b, range }, false);
    } else if (utf8Width(b)) this.pending.push(b);
    else this.diagnostic("invalid_utf8", pos, this.offset);
  }
  private control(s: Sequence, b: number, pos: bigint) {
    if (b === 24 || b === 26) {
      this.diagnostic("cancelled_control", s.start, this.offset);
      this.seq = null;
      return;
    }
    if (s.pendingEsc) {
      if (b === 92) return this.endString(s, "st");
      // Reprocess the held ESC and lookahead as a new escape sequence.
      this.abort(s, pos - 1n);
      this.seq = new Sequence(pos - 1n, "esc");
      return this.header(this.seq, b, pos);
    }
    if (!s.string) return this.header(s, b, pos);
    if (b === 27) s.pendingEsc = true;
    else if (b === 7 && s.family === "osc") this.endString(s, "bel");
    else if (b === 0x9c && this.raw) this.endString(s, "c1_st");
    else if (!s.cause) {
      if (s.body.length === this.limits.max_control_string_bytes) {
        s.body = [];
        s.cause = "control_overflow";
      } else s.body.push(b);
    }
  }
  private endString(s: Sequence, terminator: "st" | "c1_st" | "bel") {
    this.seq = null;
    if (s.cause) return this.diagnostic(s.cause, s.start, this.offset);
    const range: Range = [s.start, this.offset];
    if (s.family === "osc")
      return this.emit(
        { type: "osc", range, ...oscFields(s.body), terminator },
        s.embedded,
      );
    if (terminator === "bel" || s.family === "esc" || s.family === "csi")
      throw new Error("invalid string termination");
    const payload_hex = hex(s.body);
    if (s.family === "dcs")
      this.emit(
        {
          type: "dcs",
          range,
          private_marker: s.marker,
          params: s.params,
          intermediates_hex: hex(s.mid),
          final_byte: s.final,
          payload_hex,
          terminator,
        },
        s.embedded,
      );
    else
      this.emit(
        {
          type: "control_string",
          range,
          kind: s.family,
          payload_hex,
          terminator,
        },
        s.embedded,
      );
  }
  private header(s: Sequence, b: number, pos: bigint) {
    if (b === 27 || b >= 128) {
      this.abort(s, pos);
      this.ground(b, pos);
      return;
    }
    if (b < 32 || b === 127) {
      s.embedded = true;
      if (b !== 127)
        this.emit({ type: "c0", byte: b, range: [pos, this.offset] }, true);
      return;
    }
    if (s.family === "esc" && !s.mid.length && introduce(s, b)) return;
    if (b >= (s.family === "esc" ? 48 : 64)) {
      if (s.family === "dcs") {
        s.string = true;
        s.final = b;
        return;
      }
      this.seq = null;
      if (s.cause) return this.diagnostic(s.cause, s.start, this.offset);
      const range: Range = [s.start, this.offset];
      const common = {
        range,
        final_byte: b,
        intermediates_hex: hex(s.mid),
        had_embedded_c0_or_del: s.embedded,
      };
      if (s.family === "esc") this.emit({ type: "esc", ...common }, s.embedded);
      else
        this.emit(
          {
            type: "csi",
            ...common,
            private_marker: s.marker,
            params: s.params,
          },
          s.embedded,
        );
      return;
    }
    if (s.cause) return;
    if (b < 48) {
      if (s.mid.length === this.limits.max_intermediates)
        s.cause = "param_overflow";
      else s.mid.push(b);
    } else if (s.mid.length) s.cause = "malformed_control";
    else if (b < 60) s.parameter(b, this.limits);
    else if (s.marker === null && !s.params.length) s.marker = b;
    else s.cause = "malformed_control";
    if (s.cause && s.family === "dcs") s.string = true;
  }
}
