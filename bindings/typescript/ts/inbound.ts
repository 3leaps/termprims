// SPDX-License-Identifier: MIT OR Apache-2.0

import { resolveDetachedLimits, type DetachedLimits } from "./detached.js";
import {
  MAX_OFFSET,
  OffsetOverflow,
  TerminalError,
  resolveLimits,
  type Limits,
  type Range,
} from "./model.js";

const START = [0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e];
const END = [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e];
type Bytes = readonly number[] | Uint8Array;
const digits = Array.from({ length: 256 }, (_, n) =>
  n.toString(16).padStart(2, "0"),
);
function hex(bytes: Bytes) {
  let out = "";
  // Keep temporary string tables independent of the paste length.
  for (let i = 0; i < bytes.length; i += 4096) {
    const block: string[] = [];
    for (let j = i; j < Math.min(i + 4096, bytes.length); j++)
      block.push(digits[bytes[j]!]!);
    out += block.join("");
  }
  return out;
}

export type InboundEvent =
  | { type: "keystrokes"; range: Range; bytes_hex: string }
  | {
      type: "bracketed_paste";
      range: Range;
      payload_hex: string;
      had_nested_start: boolean;
    }
  | { type: "unmatched_paste_end"; range: Range }
  | { type: "paste_overflow"; range: Range }
  | { type: "incomplete_paste"; range: Range; overflowed: boolean };

type State = "keystroke" | "paste" | "discard";

export interface InboundOptions {
  initial_offset?: bigint;
  detached_limits?: Partial<DetachedLimits>;
  limits?: Partial<Limits>;
}

function equals(left: readonly number[], right: readonly number[]) {
  return (
    left.length === right.length &&
    left.every((byte, index) => byte === right[index])
  );
}

function isPrefix(bytes: readonly number[], marker: readonly number[]) {
  return (
    bytes.length < marker.length &&
    bytes.every((byte, index) => byte === marker[index])
  );
}

function longestMarkerPrefix(bytes: readonly number[]) {
  for (let start = 0; start < bytes.length; start += 1) {
    const suffix = bytes.slice(start);
    if (isPrefix(suffix, START) || isPrefix(suffix, END)) return suffix;
  }
  return [];
}

/**
 * Splits client input into ordinary keys and bounded bracketed-paste frames.
 * Its offsets form a domain independent of outbound terminal output.
 */
export class InboundSplitter {
  private readonly detached: DetachedLimits;
  private state: State = "keystroke";
  private prefix: number[] = [];
  private prefixStart = 0n;
  private frameStart = 0n;
  private payload = new Uint8Array();
  private used = 0;
  private hadNestedStart = false;
  private done = false;
  private position: bigint;

  constructor(options: InboundOptions = {}) {
    resolveLimits(options.limits);
    this.detached = resolveDetachedLimits(options.detached_limits);
    this.position = options.initial_offset ?? 0n;
    if (
      typeof this.position !== "bigint" ||
      this.position < 0n ||
      this.position > MAX_OFFSET
    )
      throw new TerminalError("invalid_origin");
  }

  get offset() {
    return this.position;
  }

  get finished() {
    return this.done;
  }

  feed(bytes: Uint8Array): InboundEvent[] {
    if (this.done) throw new TerminalError("stream_finished");
    if (BigInt(bytes.length) > MAX_OFFSET - this.position)
      throw new OffsetOverflow(this.position, bytes.length);
    const events: InboundEvent[] = [];
    for (let i = 0; i < bytes.length;) {
      const start = this.position;
      if (!this.prefix.length && bytes[i] !== 27) {
        const escape = bytes.indexOf(27, i);
        const end = escape < 0 ? bytes.length : escape;
        this.position += BigInt(end - i);
        this.displace(start, bytes.subarray(i, end), events);
        i = end;
      } else {
        this.position++;
        this.accept(bytes[i++]!, start, events);
      }
    }
    return events;
  }

  finish(): InboundEvent[] {
    if (this.done) return [];
    const events: InboundEvent[] = [];
    if (this.state === "keystroke") {
      if (this.prefix.length)
        this.keystrokes(this.prefixStart, this.prefix, events);
    } else if (this.state === "paste") {
      const overflowed =
        this.used + this.prefix.length > this.detached.max_inbound_paste_bytes;
      events.push({
        type: "incomplete_paste",
        range: [this.frameStart, this.position],
        overflowed,
      });
    } else {
      events.push({
        type: "incomplete_paste",
        range: [this.frameStart, this.position],
        overflowed: true,
      });
    }
    this.reset();
    this.done = true;
    return events;
  }

  private accept(byte: number, position: bigint, events: InboundEvent[]) {
    const candidate = [...this.prefix, byte];
    const start = this.prefix.length ? this.prefixStart : position;
    if (equals(candidate, START) || equals(candidate, END)) {
      this.prefix = [];
      this.marker(candidate, start, events);
      return;
    }
    if (isPrefix(candidate, START) || isPrefix(candidate, END)) {
      this.prefix = candidate;
      this.prefixStart = start;
      return;
    }
    const retained = longestMarkerPrefix(candidate);
    const displaced = candidate.slice(0, candidate.length - retained.length);
    this.displace(start, displaced, events);
    this.prefix = retained;
    if (retained.length) this.prefixStart = start + BigInt(displaced.length);
  }

  private marker(
    marker: readonly number[],
    start: bigint,
    events: InboundEvent[],
  ) {
    const range: Range = [start, this.position];
    const isStart = equals(marker, START);
    if (this.state === "keystroke") {
      if (isStart) {
        this.state = "paste";
        this.frameStart = start;
        this.payload = new Uint8Array();
        this.used = 0;
        this.hadNestedStart = false;
      } else events.push({ type: "unmatched_paste_end", range });
      return;
    }
    if (this.state === "paste") {
      if (isStart) {
        this.hadNestedStart = true;
        this.append(marker);
      } else {
        events.push({
          type: "bracketed_paste",
          range: [this.frameStart, this.position],
          payload_hex: hex(this.payload.subarray(0, this.used)),
          had_nested_start: this.hadNestedStart,
        });
        this.reset();
      }
      return;
    }
    if (!isStart) {
      events.push({
        type: "paste_overflow",
        range: [this.frameStart, this.position],
      });
      this.reset();
    }
  }

  private displace(start: bigint, bytes: Bytes, events: InboundEvent[]) {
    if (!bytes.length) return;
    if (this.state === "keystroke") this.keystrokes(start, bytes, events);
    else if (this.state === "paste") this.append(bytes);
  }

  private append(bytes: Bytes) {
    const size = this.used + bytes.length;
    const cap = this.detached.max_inbound_paste_bytes;
    if (size > cap) {
      this.payload = new Uint8Array();
      this.used = 0;
      this.state = "discard";
      return;
    }
    if (size > this.payload.length) {
      const grown = new Uint8Array(
        Math.min(cap, Math.max(64, size, 2 * this.payload.length)),
      );
      grown.set(this.payload);
      this.payload = grown;
    }
    this.payload.set(bytes, this.used);
    this.used = size;
  }

  private keystrokes(start: bigint, bytes: Bytes, events: InboundEvent[]) {
    const previous = events.at(-1);
    const end = start + BigInt(bytes.length);
    if (previous?.type === "keystrokes" && previous.range[1] === start) {
      previous.range[1] = end;
      previous.bytes_hex += hex(bytes);
    } else
      events.push({
        type: "keystrokes",
        range: [start, end],
        bytes_hex: hex(bytes),
      });
  }

  private reset() {
    this.state = "keystroke";
    this.prefix = [];
    this.payload = new Uint8Array();
    this.used = 0;
    this.hadNestedStart = false;
  }
}
