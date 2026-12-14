#!/usr/bin/env node
// SPDX-License-Identifier: MIT OR Apache-2.0

/**
 * Test-only bridge between the language-neutral conformance runner and the
 * browser-safe TypeScript API. Process I/O deliberately lives here, outside
 * the published package.
 */

import {
  Observer,
  SessionRing,
  MAX_OFFSET,
  InboundSplitter,
  TitleCoalescer,
  filterLiveHandoff,
  assessPaste,
  preparePaste,
  sanitizeBuffer,
  projectPlainText,
} from "../dist/index.js";

function bytesFromHex(hex) {
  const result = new Uint8Array(hex.length / 2);
  for (let index = 0; index < result.length; index += 1) {
    result[index] = Number.parseInt(hex.slice(index * 2, index * 2 + 2), 16);
  }
  return result;
}

function hexFromBytes(bytes) {
  let result = "";
  for (const byte of bytes) result += byte.toString(16).padStart(2, "0");
  return result;
}

function errorObservation(error) {
  if (typeof error?.code !== "string") throw error;
  const result = { code: error.code };
  if (error.code === "offset_overflow") {
    result.current_offset = error.current_offset;
    result.attempted_bytes = error.attempted_bytes;
    result.max_offset = error.max_offset;
  }
  return result;
}

function streamObservation(observer, events, error, includeModes) {
  const result = {
    events,
    offset: observer.offset,
    finished: observer.finished,
  };
  if (error !== undefined) result.error = errorObservation(error);
  if (includeModes) result.modes = observer.modes;
  return result;
}

function detached(request) {
  let ring, inbound, coalescer;
  const { limits, detached_limits } = request;
  try {
    ring = new SessionRing({
      ...request,
      generation: BigInt(request.generation),
      initial_offset: BigInt(request.initial_offset),
    });
    inbound = new InboundSplitter({
      limits,
      detached_limits,
      initial_offset: BigInt(request.inbound_initial_offset),
    });
    coalescer = new TitleCoalescer(detached_limits);
  } catch (e) {
    return [{ error: errorObservation(e) }];
  }
  let attachment, policy, lastUnit;
  return request.ops.map((op) => {
    try {
      const chunks = () => (op.chunks_hex ?? [op.bytes_hex]).map(bytesFromHex);
      switch (op.op) {
        case "feed": {
          const titles = [];
          lastUnit = undefined;
          for (const chunk of chunks()) {
            // Keep overflow refusal atomic even when observing each live unit.
            if (
              attachment === undefined ||
              BigInt(chunk.length) > MAX_OFFSET - ring.offset
            ) {
              for (const title of ring.feed(chunk).titles) titles.push(title);
              continue;
            }
            for (const byte of chunk) {
              const result = ring.feedByte(byte);
              for (const title of result.titles) titles.push(title);
              if (result.units.length) lastUnit = result.units.at(-1);
            }
          }
          return { offset: ring.offset, titles };
        }
        case "keyboard":
          return ring.keyboard;
        case "resize":
          ring.resize(op.cols, op.rows);
          return { ok: true };
        case "mark_gap":
          ring.markGap();
          return { ok: true };
        case "snapshot": {
          policy = op.policy;
          const s = ring.snapshot(
            BigInt(op.generation),
            BigInt(op.requested_cursor),
            op.viewer_dims,
            policy,
          );
          attachment = s.attach_offset;
          return s;
        }
        case "filter_live_handoff":
          return filterLiveHandoff(
            lastUnit,
            op.raw_bytes_for_span === null
              ? null
              : bytesFromHex(op.raw_bytes_for_span),
            attachment,
            policy,
          );
        case "register_viewer":
          return coalescer.registerViewer(op.viewer_id, op.min_interval_ms);
        case "unregister_viewer":
          return coalescer.unregisterViewer(op.viewer_id);
        case "on_title":
          return coalescer.onTitle(
            op.viewer_id,
            {
              ...op.title,
              text_bytes: bytesFromHex(op.title.text_bytes),
              source_offset: BigInt(op.title.source_offset),
            },
            op.now_ms,
          );
        case "tick":
          return coalescer.tick(op.viewer_id, op.now_ms);
        case "inbound_feed":
        case "inbound_finish": {
          const events = [];
          if (op.op === "inbound_finish") events.push(...inbound.finish());
          else
            for (const chunk of chunks())
              for (const event of inbound.feed(chunk)) events.push(event);
          return {
            inbound_offset: inbound.offset,
            events,
            finished: inbound.finished,
          };
        }
        default:
          throw new Error("unsupported operation");
      }
    } catch (e) {
      return { error: errorObservation(e) };
    }
  });
}

function runRequest(request) {
  if (request.contract_revision === "v2-draft-05") return detached(request);
  let observer;
  try {
    observer = new Observer({
      initial_offset: BigInt(request.initial_offset),
      limits: request.limits,
      c1_mode: request.c1_mode,
      initial_knowledge: request.initial_knowledge,
    });
  } catch (error) {
    return [{ error: errorObservation(error) }];
  }

  const observations = [];
  for (let index = 0; index < request.ops.length; index += 1) {
    const operation = request.ops[index];
    const includeModes =
      request.observe_modes && index === request.ops.length - 1;
    if (operation.op === "feed") {
      const chunks = operation.chunks_hex ?? [operation.bytes_hex];
      const events = [];
      let failure;
      for (const chunk of chunks) {
        try {
          for (const event of observer.feed(bytesFromHex(chunk)))
            events.push(event);
        } catch (error) {
          failure = error;
          break;
        }
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "finish") {
      let events = [];
      let failure;
      try {
        events = observer.finish();
      } catch (error) {
        failure = error;
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "mark_gap") {
      let events = [];
      let failure;
      try {
        events = observer.markGap();
      } catch (error) {
        failure = error;
      }
      observations.push(
        streamObservation(observer, events, failure, includeModes),
      );
      continue;
    }
    if (operation.op === "assess_paste") {
      observations.push(
        assessPaste(
          bytesFromHex(operation.bytes_hex),
          operation.policy,
          operation.observed_mode,
          request.limits,
        ),
      );
      continue;
    }
    if (operation.op === "prepare_paste") {
      observations.push(
        preparePaste(
          bytesFromHex(operation.bytes_hex),
          operation.policy,
          operation.observed_mode,
          operation.confirmation,
          request.limits,
        ),
      );
      continue;
    }
    try {
      const bytes = bytesFromHex(operation.bytes_hex);
      const projection =
        operation.op === "sanitize_buffer"
          ? sanitizeBuffer(bytes, operation.policy, request.limits)
          : projectPlainText(bytes, request.limits);
      observations.push(projection);
    } catch (error) {
      observations.push({ error: errorObservation(error) });
    }
  }
  return observations;
}

async function main() {
  const source = await new Promise((resolve, reject) => {
    let result = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (chunk) => {
      result += chunk;
    });
    process.stdin.once("end", () => resolve(result));
    process.stdin.once("error", reject);
  });
  const envelope = JSON.parse(source);
  const response = {
    run_id: envelope.run_id,
    observations: runRequest(envelope.request),
  };
  process.stdout.write(
    `${JSON.stringify(response, (_key, value) => {
      if (typeof value === "bigint") return value.toString();
      if (value instanceof Uint8Array) return hexFromBytes(value);
      return value;
    })}\n`,
  );
}

main().catch((error) => {
  process.stderr.write(`${error?.stack ?? error}\n`);
  process.exitCode = 1;
});
