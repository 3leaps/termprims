// SPDX-License-Identifier: MIT OR Apache-2.0

//! Bounded plain-text title extraction and per-viewer monotonic coalescing (`TTL-01`..`TTL-02`).

use std::collections::BTreeMap;

use crate::detached_types::{
    validate_clock, DetachedError, TitleDelivery, TitleUpdate, CEILING_TITLE_BYTES,
    CEILING_VIEWERS, MAX_VIEWER_ID_BYTES,
};
use crate::paste::{decode_utf8_step, is_bidi_override};
use crate::types::MAX_SAFE_CAPACITY;

const UTF8_REPLACEMENT: &[u8] = &[0xEF, 0xBF, 0xBD];

/// Extract a bounded plain-text title from an `OSC 0` or `OSC 2` payload (`TTL-01`).
pub fn extract_title(payload: &[u8], source_offset: u64, max_title_bytes: usize) -> TitleUpdate {
    let mut out = Vec::with_capacity(payload.len().min(max_title_bytes));
    let mut truncated = false;
    let mut i = 0usize;

    while i < payload.len() {
        match decode_utf8_step(&payload[i..]) {
            Ok((cp, len)) => {
                i += len;
                // Strip C0, DEL, C1 scalars, and bidi overrides.
                if cp <= 0x1F || cp == 0x7F || (0x80..=0x9F).contains(&cp) || is_bidi_override(cp) {
                    continue;
                }
                if out.len() + len <= max_title_bytes {
                    out.extend_from_slice(&payload[i - len..i]);
                } else {
                    truncated = true;
                    break;
                }
            }
            Err(bad_len) => {
                i += bad_len;
                if out.len() + UTF8_REPLACEMENT.len() <= max_title_bytes {
                    out.extend_from_slice(UTF8_REPLACEMENT);
                } else {
                    truncated = true;
                    break;
                }
            }
        }
    }

    TitleUpdate {
        text_bytes: out,
        truncated,
        source_offset,
    }
}

#[derive(Debug, Clone)]
struct ViewerState {
    min_interval_ms: u64,
    last_clock_ms: Option<u64>,
    last_sent_ms: Option<u64>,
    last_delivered: Option<TitleUpdate>,
    pending: Option<TitleUpdate>,
}

impl ViewerState {
    fn next_due_ms(&self) -> Option<u64> {
        self.pending.as_ref()?;
        let last_sent = self.last_sent_ms?;
        if self.min_interval_ms <= MAX_SAFE_CAPACITY - last_sent {
            Some(last_sent + self.min_interval_ms)
        } else {
            None
        }
    }
}

/// Per-viewer monotonic title coalescer (`TTL-02`).
#[derive(Debug, Clone)]
pub struct TitleCoalescer {
    max_viewers: usize,
    max_title_bytes: usize,
    viewers: BTreeMap<String, ViewerState>,
}

impl TitleCoalescer {
    pub fn new(max_viewers: usize, max_title_bytes: usize) -> Result<Self, DetachedError> {
        if max_viewers == 0
            || max_viewers > CEILING_VIEWERS
            || max_title_bytes == 0
            || max_title_bytes > CEILING_TITLE_BYTES
        {
            return Err(DetachedError::InvalidLimits);
        }
        Ok(Self {
            max_viewers,
            max_title_bytes,
            viewers: BTreeMap::new(),
        })
    }

    fn validate_viewer_id(viewer_id: &str) -> Result<(), DetachedError> {
        if viewer_id.is_empty() || viewer_id.len() > MAX_VIEWER_ID_BYTES {
            return Err(DetachedError::InvalidViewerId);
        }
        Ok(())
    }

    pub fn register_viewer(
        &mut self,
        viewer_id: &str,
        min_interval_ms: u64,
    ) -> Result<(), DetachedError> {
        Self::validate_viewer_id(viewer_id)?;
        validate_clock(min_interval_ms)?;
        if self.viewers.contains_key(viewer_id) {
            return Err(DetachedError::DuplicateViewer);
        }
        if self.viewers.len() >= self.max_viewers {
            return Err(DetachedError::ViewerLimitExceeded);
        }
        self.viewers.insert(
            viewer_id.to_string(),
            ViewerState {
                min_interval_ms,
                last_clock_ms: None,
                last_sent_ms: None,
                last_delivered: None,
                pending: None,
            },
        );
        Ok(())
    }

    pub fn unregister_viewer(&mut self, viewer_id: &str) -> Result<(), DetachedError> {
        Self::validate_viewer_id(viewer_id)?;
        if self.viewers.remove(viewer_id).is_none() {
            return Err(DetachedError::UnknownViewer);
        }
        Ok(())
    }

    pub fn on_title(
        &mut self,
        viewer_id: &str,
        title: TitleUpdate,
        now_ms: u64,
    ) -> Result<TitleDelivery, DetachedError> {
        Self::validate_viewer_id(viewer_id)?;
        validate_clock(now_ms)?;
        if title.text_bytes.len() > self.max_title_bytes
            || std::str::from_utf8(&title.text_bytes).is_err()
        {
            return Err(DetachedError::InvalidTitle);
        }
        let viewer = self
            .viewers
            .get_mut(viewer_id)
            .ok_or(DetachedError::UnknownViewer)?;
        if let Some(prev) = viewer.last_clock_ms {
            if now_ms < prev {
                return Err(DetachedError::BackwardClock);
            }
        }
        viewer.last_clock_ms = Some(now_ms);

        let due = match viewer.last_sent_ms {
            None => true,
            Some(last_sent) => now_ms - last_sent >= viewer.min_interval_ms,
        };

        let delivered = if viewer
            .last_delivered
            .as_ref()
            .is_some_and(|prev| prev.dup_eq(&title))
        {
            viewer.pending = None;
            None
        } else if due {
            viewer.last_delivered = Some(title.clone());
            viewer.last_sent_ms = Some(now_ms);
            viewer.pending = None;
            Some(title)
        } else {
            viewer.pending = Some(title);
            None
        };

        Ok(TitleDelivery {
            delivered,
            next_due_ms: viewer.next_due_ms(),
        })
    }

    pub fn tick(&mut self, viewer_id: &str, now_ms: u64) -> Result<TitleDelivery, DetachedError> {
        Self::validate_viewer_id(viewer_id)?;
        validate_clock(now_ms)?;
        let viewer = self
            .viewers
            .get_mut(viewer_id)
            .ok_or(DetachedError::UnknownViewer)?;
        if let Some(prev) = viewer.last_clock_ms {
            if now_ms < prev {
                return Err(DetachedError::BackwardClock);
            }
        }
        viewer.last_clock_ms = Some(now_ms);

        let due = match viewer.last_sent_ms {
            None => true,
            Some(last_sent) => now_ms - last_sent >= viewer.min_interval_ms,
        };

        let delivered = if due {
            if let Some(pending) = viewer.pending.take() {
                if viewer
                    .last_delivered
                    .as_ref()
                    .is_some_and(|prev| prev.dup_eq(&pending))
                {
                    None
                } else {
                    viewer.last_delivered = Some(pending.clone());
                    viewer.last_sent_ms = Some(now_ms);
                    Some(pending)
                }
            } else {
                None
            }
        } else {
            None
        };

        Ok(TitleDelivery {
            delivered,
            next_due_ms: viewer.next_due_ms(),
        })
    }
}
