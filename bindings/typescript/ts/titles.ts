// SPDX-License-Identifier: MIT OR Apache-2.0

import { TerminalError, type Osc } from "./model.js";
import { resolveDetachedLimits, type DetachedLimits } from "./detached.js";
import { scalarAt, invalidSubpartLength, isBidiOverride } from "./utf8.js";

const MAX_SAFE_CAPACITY = 9007199254740991;
const REPLACEMENT = new Uint8Array([0xef, 0xbf, 0xbd]);

export interface TitleUpdate {
  text_bytes: Uint8Array;
  truncated: boolean;
  source_offset: bigint;
}

export interface TitleDelivery {
  delivered: TitleUpdate | null;
  next_due_ms: number | null;
}

interface Viewer {
  minInterval: number;
  lastClock: number | null;
  lastSent: number | null;
  lastDelivered: TitleUpdate | null;
  pending: TitleUpdate | null;
}

function bytesFromHex(hex: string): Uint8Array {
  if (!/^(?:[0-9a-f]{2})*$/i.test(hex)) return new Uint8Array();
  const result = new Uint8Array(hex.length / 2);
  for (let index = 0; index < result.length; index += 1) {
    result[index] = Number.parseInt(hex.slice(index * 2, index * 2 + 2), 16);
  }
  return result;
}

function isValidUtf8(bytes: Uint8Array): boolean {
  for (let index = 0; index < bytes.length;) {
    const byte = bytes[index]!;
    if (byte < 0x80) {
      index += 1;
      continue;
    }
    const scalar = scalarAt(bytes, index);
    if (scalar === null) return false;
    index += scalar.width;
  }
  return true;
}

function copyTitle(title: TitleUpdate): TitleUpdate {
  return {
    text_bytes: new Uint8Array(title.text_bytes),
    truncated: title.truncated,
    source_offset: title.source_offset,
  };
}

function sameTitle(left: TitleUpdate | null, right: TitleUpdate): boolean {
  if (
    left === null ||
    left.truncated !== right.truncated ||
    left.text_bytes.length !== right.text_bytes.length
  )
    return false;
  return left.text_bytes.every(
    (byte, index) => byte === right.text_bytes[index],
  );
}

function validViewerId(viewerId: string): boolean {
  let length = 0;
  for (let index = 0; index < viewerId.length; index += 1) {
    const unit = viewerId.charCodeAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const low = viewerId.charCodeAt(index + 1);
      if (!Number.isInteger(low) || low < 0xdc00 || low > 0xdfff) return false;
      length += 4;
      index += 1;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) return false;
    else if (unit < 0x80) length += 1;
    else if (unit < 0x800) length += 2;
    else length += 3;
    if (length > 128) return false;
  }
  return length > 0;
}

function validClock(clock: number): boolean {
  return (
    Number.isSafeInteger(clock) && clock >= 0 && clock <= MAX_SAFE_CAPACITY
  );
}

/** Extracts a bounded, terminal-safe title from a completed OSC 0 or OSC 2. */
export function extractTitle(
  token: Osc,
  limits: DetachedLimits,
): TitleUpdate | null {
  if (token.code !== 0 && token.code !== 2) return null;
  const bytes = bytesFromHex(token.payload_hex);
  const output: number[] = [];
  let truncated = false;
  for (let index = 0; index < bytes.length;) {
    const byte = bytes[index]!;
    let scalar: Uint8Array | null;
    let codepoint: number | null;
    if (byte < 0x80) {
      index += 1;
      scalar = new Uint8Array([byte]);
      codepoint = byte;
    } else {
      const decoded = scalarAt(bytes, index);
      if (decoded === null) {
        index += invalidSubpartLength(bytes, index);
        scalar = REPLACEMENT;
        codepoint = null;
      } else {
        scalar = bytes.subarray(index, index + decoded.width);
        index += decoded.width;
        codepoint = decoded.codepoint;
      }
    }
    if (
      (codepoint !== null && codepoint <= 0x1f) ||
      codepoint === 0x7f ||
      (codepoint !== null &&
        ((codepoint >= 128 && codepoint <= 159) || isBidiOverride(codepoint)))
    )
      continue;
    if (output.length + scalar.length <= limits.max_title_bytes) {
      output.push(...scalar);
    } else {
      truncated = true;
      break;
    }
  }
  return {
    text_bytes: Uint8Array.from(output),
    truncated,
    source_offset: token.range[0],
  };
}

/** Per-viewer monotonic title coalescer. */
export class TitleCoalescer {
  private readonly limits: DetachedLimits;
  private readonly viewers = new Map<string, Viewer>();

  constructor(detachedLimits: Partial<DetachedLimits> = {}) {
    this.limits = resolveDetachedLimits(detachedLimits);
  }

  registerViewer(viewerId: string, minIntervalMs: number): { ok: true } {
    if (!validViewerId(viewerId)) throw new TerminalError("invalid_viewer_id");
    if (!validClock(minIntervalMs)) throw new TerminalError("invalid_clock");
    if (this.viewers.has(viewerId)) throw new TerminalError("duplicate_viewer");
    if (this.viewers.size >= this.limits.max_viewers) {
      throw new TerminalError("viewer_limit_exceeded");
    }
    this.viewers.set(viewerId, {
      minInterval: minIntervalMs,
      lastClock: null,
      lastSent: null,
      lastDelivered: null,
      pending: null,
    });
    return { ok: true };
  }

  unregisterViewer(viewerId: string): { ok: true } {
    if (!this.viewers.delete(viewerId))
      throw new TerminalError("unknown_viewer");
    return { ok: true };
  }

  onTitle(viewerId: string, title: TitleUpdate, nowMs: number): TitleDelivery {
    const viewer = this.viewerFor(viewerId);
    if (!validClock(nowMs)) throw new TerminalError("invalid_clock");
    // Check and retain the same private snapshot, including for shared buffers.
    const bytes = title.text_bytes;
    const size = bytes.length;
    if (size > this.limits.max_title_bytes)
      throw new TerminalError("invalid_title");
    const text_bytes = new Uint8Array(size);
    text_bytes.set(new Uint8Array(bytes.buffer, bytes.byteOffset, size));
    if (!isValidUtf8(text_bytes)) throw new TerminalError("invalid_title");
    title = {
      text_bytes,
      truncated: title.truncated,
      source_offset: title.source_offset,
    };
    this.refuseBackwardClock(viewer, nowMs);
    viewer.lastClock = nowMs;
    if (sameTitle(viewer.lastDelivered, title)) {
      viewer.pending = null;
      return this.delivery(null, viewer);
    }
    if (this.isDue(viewer, nowMs)) {
      const delivered = copyTitle(title);
      viewer.lastDelivered = title;
      viewer.lastSent = nowMs;
      viewer.pending = null;
      return this.delivery(delivered, viewer);
    }
    viewer.pending = title;
    return this.delivery(null, viewer);
  }

  tick(viewerId: string, nowMs: number): TitleDelivery {
    const viewer = this.viewerFor(viewerId);
    if (!validClock(nowMs)) throw new TerminalError("invalid_clock");
    this.refuseBackwardClock(viewer, nowMs);
    viewer.lastClock = nowMs;
    if (viewer.pending !== null && this.isDue(viewer, nowMs)) {
      const pending = viewer.pending;
      viewer.pending = null;
      if (!sameTitle(viewer.lastDelivered, pending)) {
        const delivered = copyTitle(pending);
        viewer.lastDelivered = copyTitle(pending);
        viewer.lastSent = nowMs;
        return this.delivery(delivered, viewer);
      }
    }
    return this.delivery(null, viewer);
  }

  private viewerFor(viewerId: string): Viewer {
    const viewer = this.viewers.get(viewerId);
    if (viewer === undefined) throw new TerminalError("unknown_viewer");
    return viewer;
  }

  private refuseBackwardClock(viewer: Viewer, nowMs: number): void {
    if (viewer.lastClock !== null && nowMs < viewer.lastClock) {
      throw new TerminalError("backward_clock");
    }
  }

  private isDue(viewer: Viewer, nowMs: number): boolean {
    return (
      viewer.lastSent === null || nowMs - viewer.lastSent >= viewer.minInterval
    );
  }

  private delivery(
    delivered: TitleUpdate | null,
    viewer: Viewer,
  ): TitleDelivery {
    let next_due_ms: number | null = null;
    if (
      viewer.pending !== null &&
      viewer.lastSent !== null &&
      viewer.minInterval <= MAX_SAFE_CAPACITY - viewer.lastSent
    ) {
      next_due_ms = viewer.lastSent + viewer.minInterval;
    }
    return { delivered, next_due_ms };
  }
}
