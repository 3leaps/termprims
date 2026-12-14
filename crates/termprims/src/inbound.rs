// SPDX-License-Identifier: MIT OR Apache-2.0

//! Inbound bracketed-paste splitter for native attach clients (`INB-01`..`INB-02`).

use crate::detached_types::{DetachedError, InboundEvent, CEILING_INBOUND_PASTE_BYTES};
use crate::types::{ByteRange, MAX_OFFSET};

const START_MARKER: &[u8; 6] = b"\x1b[200~";
const END_MARKER: &[u8; 6] = b"\x1b[201~";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum InboundState {
    Keystroke,
    InPaste,
    InPasteDiscard,
}

/// Streaming client-input splitter (`ESC[200~ ... ESC[201~` vs keystrokes).
#[derive(Debug, Clone)]
pub struct InboundSplitter {
    max_paste_bytes: usize,
    state: InboundState,
    offset: u64,
    finished: bool,
    prefix: [u8; 6],
    prefix_len: usize,
    prefix_start: u64,
    frame_start: u64,
    payload: Vec<u8>,
    had_nested_start: bool,
}

impl InboundSplitter {
    pub fn with_origin(initial_offset: u64, max_paste_bytes: usize) -> Result<Self, DetachedError> {
        if max_paste_bytes == 0 || max_paste_bytes > CEILING_INBOUND_PASTE_BYTES {
            return Err(DetachedError::InvalidLimits);
        }
        Ok(Self {
            max_paste_bytes,
            state: InboundState::Keystroke,
            offset: initial_offset,
            finished: false,
            prefix: [0; 6],
            prefix_len: 0,
            prefix_start: 0,
            frame_start: 0,
            payload: Vec::new(),
            had_nested_start: false,
        })
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn is_finished(&self) -> bool {
        self.finished
    }

    fn is_strict_marker_prefix(slice: &[u8]) -> bool {
        !slice.is_empty()
            && slice.len() < 6
            && (START_MARKER.starts_with(slice) || END_MARKER.starts_with(slice))
    }

    fn push_keystrokes(events: &mut Vec<InboundEvent>, range: ByteRange, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        if let Some(InboundEvent::Keystrokes {
            range: prev_range,
            bytes: prev_bytes,
        }) = events.last_mut()
        {
            if prev_range.end == range.start {
                prev_range.end = range.end;
                prev_bytes.extend_from_slice(bytes);
                return;
            }
        }
        events.push(InboundEvent::Keystrokes {
            range,
            bytes: bytes.to_vec(),
        });
    }

    fn append_payload(&mut self, bytes: &[u8]) {
        if self.state != InboundState::InPaste {
            return;
        }
        if self.payload.len() + bytes.len() > self.max_paste_bytes {
            self.payload.clear();
            self.state = InboundState::InPasteDiscard;
        } else {
            self.payload.extend_from_slice(bytes);
        }
    }

    fn emit_displaced(&mut self, start: u64, bytes: &[u8], events: &mut Vec<InboundEvent>) {
        if bytes.is_empty() {
            return;
        }
        match self.state {
            InboundState::Keystroke => {
                Self::push_keystrokes(
                    events,
                    ByteRange::new(start, start + bytes.len() as u64),
                    bytes,
                );
            }
            InboundState::InPaste => self.append_payload(bytes),
            InboundState::InPasteDiscard => {}
        }
    }

    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<InboundEvent>, DetachedError> {
        if self.finished {
            return Err(DetachedError::StreamFinished);
        }
        if chunk.is_empty() {
            return Ok(Vec::new());
        }
        let chunk_len_u64 = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
        if chunk_len_u64 > MAX_OFFSET - self.offset {
            return Err(DetachedError::OffsetOverflow {
                current_offset: self.offset,
                attempted_bytes: chunk.len(),
                max_offset: MAX_OFFSET,
            });
        }

        let mut events = Vec::new();
        for &b in chunk {
            let pos = self.offset;
            self.offset += 1;

            if self.prefix_len == 0 {
                self.prefix_start = pos;
            }
            self.prefix[self.prefix_len] = b;
            self.prefix_len += 1;

            let cur_len = self.prefix_len;
            let cur_slice = &self.prefix[..cur_len];

            if cur_len == 6 && cur_slice == START_MARKER {
                let mstart = self.prefix_start;
                self.prefix_len = 0;
                match self.state {
                    InboundState::Keystroke => {
                        self.state = InboundState::InPaste;
                        self.frame_start = mstart;
                        self.payload.clear();
                        self.had_nested_start = false;
                    }
                    InboundState::InPaste => {
                        self.had_nested_start = true;
                        self.append_payload(START_MARKER);
                    }
                    InboundState::InPasteDiscard => {}
                }
            } else if cur_len == 6 && cur_slice == END_MARKER {
                let mstart = self.prefix_start;
                let mend = pos + 1;
                self.prefix_len = 0;
                match self.state {
                    InboundState::Keystroke => {
                        events.push(InboundEvent::UnmatchedPasteEnd {
                            range: ByteRange::new(mstart, mend),
                        });
                    }
                    InboundState::InPaste => {
                        let payload = std::mem::take(&mut self.payload);
                        let nested = self.had_nested_start;
                        self.state = InboundState::Keystroke;
                        self.had_nested_start = false;
                        events.push(InboundEvent::BracketedPaste {
                            range: ByteRange::new(self.frame_start, mend),
                            payload,
                            had_nested_start: nested,
                        });
                    }
                    InboundState::InPasteDiscard => {
                        self.state = InboundState::Keystroke;
                        self.had_nested_start = false;
                        events.push(InboundEvent::PasteOverflow {
                            range: ByteRange::new(self.frame_start, mend),
                        });
                    }
                }
            } else if !Self::is_strict_marker_prefix(cur_slice) {
                // Find longest suffix of cur_slice that is a strict prefix of either marker.
                let mut keep = 0usize;
                for start_idx in 1..cur_len {
                    if Self::is_strict_marker_prefix(&cur_slice[start_idx..cur_len]) {
                        keep = cur_len - start_idx;
                        break;
                    }
                }
                let drop_len = cur_len - keep;
                let mut dropped = [0u8; 6];
                dropped[..drop_len].copy_from_slice(&self.prefix[..drop_len]);
                let old_start = self.prefix_start;
                if keep > 0 {
                    self.prefix.copy_within(drop_len..cur_len, 0);
                    self.prefix_start = old_start + drop_len as u64;
                }
                self.prefix_len = keep;
                self.emit_displaced(old_start, &dropped[..drop_len], &mut events);
            }
        }

        Ok(events)
    }

    pub fn finish(&mut self) -> Vec<InboundEvent> {
        if self.finished {
            return Vec::new();
        }
        self.finished = true;
        let mut events = Vec::new();
        let eof = self.offset;
        match self.state {
            InboundState::Keystroke => {
                if self.prefix_len > 0 {
                    let len = self.prefix_len;
                    let bytes = self.prefix[..len].to_vec();
                    self.prefix_len = 0;
                    Self::push_keystrokes(
                        &mut events,
                        ByteRange::new(self.prefix_start, eof),
                        &bytes,
                    );
                }
            }
            InboundState::InPaste => {
                let overflowed = self.payload.len() + self.prefix_len > self.max_paste_bytes;
                self.payload.clear();
                self.prefix_len = 0;
                self.had_nested_start = false;
                self.state = InboundState::Keystroke;
                events.push(InboundEvent::IncompletePaste {
                    range: ByteRange::new(self.frame_start, eof),
                    overflowed,
                });
            }
            InboundState::InPasteDiscard => {
                self.payload.clear();
                self.prefix_len = 0;
                self.had_nested_start = false;
                self.state = InboundState::Keystroke;
                events.push(InboundEvent::IncompletePaste {
                    range: ByteRange::new(self.frame_start, eof),
                    overflowed: true,
                });
            }
        }
        events
    }
}
