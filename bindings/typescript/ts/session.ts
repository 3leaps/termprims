// SPDX-License-Identifier: MIT OR Apache-2.0
import {
  MAX_OFFSET,
  OffsetOverflow,
  TerminalError,
  resolveLimits,
  type StreamOptions,
  type Range,
} from "./model.js";
import { initialModes, type Modes } from "./modes.js";
import { initialKeyboard, reconcile, type Keyboard } from "./keyboard.js";
import { extractTitle, type TitleUpdate } from "./titles.js";
import { resolveDetachedLimits, type DetachedLimits } from "./detached.js";
import {
  UnitScanner,
  alternate,
  copyState,
  replayReason,
  type Unit,
  type State,
  type ReplayPolicy,
  type ReplayReason,
  type RepaintReason,
  type Discard,
} from "./replay.js";

export interface Dimensions {
  cols: number;
  rows: number;
}
export interface SessionOptions extends StreamOptions {
  generation: bigint;
  initial_dimensions?: Dimensions | null;
  detached_limits?: Partial<DetachedLimits>;
}
export interface SnapshotResult {
  generation: bigint;
  earliest_retained: bigint;
  attach_offset: bigint;
  continuity: "complete" | "gap" | "resync_required" | "stale_generation";
  selected_interval: Range | null;
  lost_interval: Range | null;
  modes_at_start: Modes | null;
  modes_at_end: Modes;
  keyboard_at_start: Keyboard | null;
  keyboard_at_end: Keyboard;
  replay_bytes: Uint8Array;
  reconciliation_bytes: Uint8Array;
  next_cursor: bigint;
  pending_suffix_start: bigint | null;
  repaint_required: boolean;
  repaint_reasons: RepaintReason[];
  discarded_ranges: Discard[];
  reason_counts: Partial<Record<ReplayReason, number>>;
}
interface Checkpoint {
  offset: bigint;
  state: State;
}
function dimensions({ cols, rows }: Dimensions) {
  if (![cols, rows].every((n) => Number.isInteger(n) && n >= 1 && n <= 65535))
    throw new TerminalError("invalid_dimensions");
  return { cols, rows };
}
function unsigned(n: bigint) {
  if (typeof n !== "bigint" || n < 0n || n > MAX_OFFSET)
    throw new TerminalError("invalid_origin");
  return n;
}

/** A bounded raw FIFO with independent ingest and eviction decoders. */
export class SessionRing {
  readonly generation: bigint;
  private readonly limits: DetachedLimits;
  private readonly options: StreamOptions;
  private readonly ring: Uint8Array;
  private head = 0;
  private earliest: bigint;
  private live: UnitScanner;
  private tail: UnitScanner;
  private anchor: Checkpoint;
  // One lookahead may terminate more than one unit. Preserve the first boundary.
  private ahead: Checkpoint[] = [];
  private checkpoints: Checkpoint[] = [];
  private nextSlot = 0;
  private resizeFloor: bigint;
  private baseSize: Dimensions | null;
  private resizes: { offset: bigint; size: Dimensions }[] = [];
  private titles: TitleUpdate[] = [];
  private units: Unit[] | null = null;

  constructor(options: SessionOptions) {
    this.generation = unsigned(options.generation);
    this.limits = resolveDetachedLimits(options.detached_limits);
    this.options = {
      limits: resolveLimits(options.limits),
      c1_mode: options.c1_mode ?? "utf8_only",
    };
    this.earliest = this.resizeFloor = unsigned(options.initial_offset ?? 0n);
    this.baseSize = options.initial_dimensions
      ? dimensions(options.initial_dimensions)
      : null;
    this.ring = new Uint8Array(this.limits.ring_capacity_bytes);
    const fresh = options.initial_knowledge === "FreshTerminal";
    const state = {
      modes: initialModes(fresh),
      keyboard: initialKeyboard(fresh),
    };
    this.anchor = { offset: this.earliest, state };
    this.live = this.liveScanner(this.anchor);
    this.tail = this.tailScanner(this.anchor);
  }
  get offset() {
    return this.live.machine.offset;
  }
  get earliestRetained() {
    return this.earliest;
  }
  get keyboard() {
    return copyState(this.live.state).keyboard;
  }
  get modes() {
    return copyState(this.live.state).modes;
  }

  private scanner(cp: Checkpoint, visit: (unit: Unit) => void) {
    return new UnitScanner(
      { ...this.options, initial_offset: cp.offset },
      cp.state,
      this.limits.max_keyboard_stack_depth,
      visit,
    );
  }
  private liveScanner(cp: Checkpoint) {
    return this.scanner(cp, (u) => {
      const cap = this.limits.max_checkpoints - 1;
      if (cap) {
        this.checkpoints[this.nextSlot] = {
          offset: u.token.range[1],
          state: u.after,
        };
        this.nextSlot = (this.nextSlot + 1) % cap;
      }
      if (u.token.type === "osc") {
        const title = extractTitle(u.token, this.limits);
        if (title) this.titles.push(title);
      }
      this.units?.push({
        ...u,
        before: copyState(u.before),
        after: copyState(u.after),
      });
    });
  }
  private tailScanner(cp: Checkpoint) {
    return this.scanner(cp, (u) =>
      this.ahead.push({ offset: u.token.range[1], state: u.after }),
    );
  }
  private index(pos: bigint) {
    return (this.head + Number(pos - this.earliest)) % this.ring.length;
  }
  private read(from: bigint, to: bigint) {
    const start = this.index(from),
      len = Number(to - from);
    if (start + len <= this.ring.length)
      return this.ring.subarray(start, start + len);
    const data = new Uint8Array(len);
    data.set(this.ring.subarray(start));
    data.set(
      this.ring.subarray(0, len - (this.ring.length - start)),
      this.ring.length - start,
    );
    return data;
  }
  // Feed every evicted byte exactly once. If eviction cuts a unit, advance
  // through retained lookahead on demand, never restarting at a guessed suffix.
  private advanceAnchor(floor: bigint, until: bigint) {
    while (this.anchor.offset < floor) {
      const next = this.ahead.shift();
      if (next) {
        this.anchor = next;
        continue;
      }
      const pos = this.tail.machine.offset;
      if (pos >= until) break;
      const i = this.index(pos);
      this.tail.machine.feed(this.ring.subarray(i, i + 1));
    }
  }
  /** Normal bulk ingest never accumulates per-unit observer state. */
  feed(input: Uint8Array) {
    const { offset, titles } = this.ingest(input, false);
    return { offset, titles };
  }
  /** At a live boundary, one byte can complete multiple units via lookahead. */
  feedByte(byte: number) {
    if (!Number.isInteger(byte) || byte < 0 || byte > 255)
      throw new RangeError("Expected a byte");
    return this.ingest(Uint8Array.of(byte), true);
  }
  private ingest(input: Uint8Array, collectUnits: boolean) {
    if (BigInt(input.length) > MAX_OFFSET - this.offset)
      throw new OffsetOverflow(this.offset, input.length);
    this.units = collectUnits ? [] : null;
    const capacity = BigInt(this.ring.length);
    // Snapshot small blocks so the ring and live decoder consume identical
    // bytes even from shared input, without copying an unbounded feed.
    for (let i = 0; i < input.length; i += 8192) {
      const bytes = new Uint8Array(input.subarray(i, i + 8192));
      let pos = this.offset;
      this.live.machine.feed(bytes);
      for (const b of bytes) {
        if (pos - this.earliest === capacity) {
          this.advanceAnchor(this.earliest + 1n, pos);
          this.head = (this.head + 1) % this.ring.length;
          this.earliest++;
        }
        this.ring[this.index(pos++)] = b;
      }
    }
    const result = {
      offset: this.offset,
      titles: this.titles,
      units: this.units ?? [],
    };
    this.units = null;
    this.titles = [];
    return result;
  }
  markGap() {
    const offset = this.offset;
    this.earliest = this.resizeFloor = offset;
    this.baseSize = this.resizes.at(-1)?.size ?? this.baseSize;
    this.resizes = [];
    this.checkpoints = [];
    this.nextSlot = this.head = 0;
    this.ahead = [];
    this.anchor = {
      offset,
      state: {
        modes: initialModes(false, offset),
        keyboard: initialKeyboard(false, offset),
      },
    };
    this.tail = this.tailScanner(this.anchor);
    this.live = this.liveScanner(this.anchor);
  }
  resize(cols: number, rows: number) {
    const size = dimensions({ cols, rows });
    if (this.resizes.at(-1)?.offset === this.offset) this.resizes.pop();
    this.resizes.push({ offset: this.offset, size });
    if (this.resizes.length > this.limits.max_resizes) {
      const evicted = this.resizes.shift()!;
      this.baseSize = evicted.size;
      this.resizeFloor = evicted.offset + 1n;
    }
  }
  private matches(start: bigint, end: bigint, dims: Dimensions) {
    if (start < this.resizeFloor) return false;
    const same = (d: Dimensions | null) =>
      d?.cols === dims.cols && d.rows === dims.rows;
    let atStart = this.baseSize;
    for (const { offset, size } of this.resizes) {
      if (offset <= start) atStart = size;
      else if (offset <= end && !same(size)) return false;
    }
    return same(atStart);
  }
  snapshot(
    generation: bigint,
    requested_cursor: bigint,
    viewer_dims: Dimensions,
    policy: ReplayPolicy = {},
  ): SnapshotResult {
    const end = copyState(this.live.state);
    const hwm = this.live.boundary;
    const r: SnapshotResult = {
      generation: this.generation,
      earliest_retained: this.earliest,
      attach_offset: this.offset,
      continuity: "resync_required",
      selected_interval: null,
      lost_interval: null,
      modes_at_start: null,
      modes_at_end: end.modes,
      keyboard_at_start: null,
      keyboard_at_end: end.keyboard,
      replay_bytes: new Uint8Array(),
      reconciliation_bytes: new Uint8Array(),
      next_cursor: hwm,
      pending_suffix_start: hwm === this.offset ? null : hwm,
      repaint_required: true,
      repaint_reasons: [],
      discarded_ranges: [],
      reason_counts: {},
    };
    if (unsigned(generation) !== this.generation) {
      r.continuity = "stale_generation";
      r.repaint_reasons.push("stale_generation");
      return r;
    }
    const cursor = unsigned(requested_cursor);
    const dims = dimensions(viewer_dims);
    this.advanceAnchor(this.earliest, this.offset);
    if (
      cursor > hwm ||
      hwm < this.earliest ||
      this.anchor.offset < this.earliest
    ) {
      if (cursor < hwm) r.lost_interval = [cursor, hwm];
      r.repaint_reasons.push("no_proven_boundary");
      return r;
    }
    let cp = this.anchor;
    for (const candidate of this.checkpoints) {
      if (candidate.offset > cp.offset && candidate.offset <= cursor)
        cp = candidate;
    }
    let start = cp.offset;
    let state = cp.state;
    // The cursor can fall inside a unit. Include the lookahead that proved
    // its boundary, even when that lookahead starts a still-pending unit.
    const source = this.read(cp.offset, this.offset);
    if (start < cursor) {
      const seek = this.scanner(cp, (u) => {
        if (start < cursor) {
          start = u.token.range[1];
          state = u.after;
        }
      });
      for (let i = 0; start < cursor && i < source.length; i++)
        seek.machine.feed(source.subarray(i, i + 1));
    }
    const initial = copyState(state);
    r.modes_at_start = initial.modes;
    r.keyboard_at_start = initial.keyboard;
    r.continuity = cursor < start ? "gap" : "complete";
    if (cursor < start) r.lost_interval = [cursor, start];
    const matches = this.matches(start, hwm, dims);
    if (!matches) r.repaint_reasons.push("size_mismatch");
    if (r.lost_interval) r.repaint_reasons.push("history_gap");
    let alt = alternate(initial) === true || alternate(end) === true;
    let unsupported = false;
    const input = source.subarray(Number(start - cp.offset));
    const output = new Uint8Array(matches ? input.length * 3 : 0);
    let used = 0;
    const scan = this.scanner({ offset: start, state }, (u) => {
      if (u.activatedAlternate) alt = true;
      if (!matches) return;
      const [from, to] = u.token.range;
      const reason = replayReason(u, end, policy);
      if (reason) {
        r.discarded_ranges.push({ start: from, end: to, reason });
        r.reason_counts[reason] = (r.reason_counts[reason] ?? 0) + 1;
        if (reason === "suppressed_control") unsupported = true;
        if (reason === "invalid_utf8" && policy.invalid_utf8_mode !== "omit") {
          output.set([239, 191, 189], used);
          used += 3;
        }
      } else {
        const bytes = input.subarray(Number(from - start), Number(to - start));
        output.set(bytes, used);
        used += bytes.length;
      }
    });
    scan.machine.feed(input);
    if (alt) r.repaint_reasons.push("alternate_screen");
    if (!matches) return r;
    r.selected_interval = [start, hwm];
    r.replay_bytes = output.slice(0, used);
    const rec = reconcile(initial, end);
    r.reconciliation_bytes = rec.bytes;
    if (unsupported || rec.unsupported)
      r.repaint_reasons.push("unsupported_state_change");
    r.repaint_required = r.repaint_reasons.length > 0;
    return r;
  }
}
