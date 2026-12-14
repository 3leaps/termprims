// SPDX-License-Identifier: MIT OR Apache-2.0

//! Per-screen Kitty keyboard flag stacks and `modifyOtherKeys` (`KBD-01`..`KBD-02`).

use crate::detached_types::{
    DetachedError, KeyboardState, KittyStack, ModifyOtherKeys, ModifyOtherKeysValue,
    CEILING_KEYBOARD_STACK_DEPTH,
};
use crate::types::{Event, InitialKnowledge, ModeState, ParamSlot, TriState};

/// Tracks per-screen Kitty keyboard stacks and `modifyOtherKeys`.
#[derive(Debug, Clone)]
pub struct KeyboardTracker {
    max_depth: usize,
    state: KeyboardState,
}

impl KeyboardTracker {
    pub fn new(knowledge: InitialKnowledge, max_depth: usize) -> Result<Self, DetachedError> {
        if max_depth == 0 || max_depth > CEILING_KEYBOARD_STACK_DEPTH {
            return Err(DetachedError::InvalidLimits);
        }
        let state = match knowledge {
            InitialKnowledge::FreshTerminal => KeyboardState {
                main_stack: KittyStack::Known {
                    entries: Vec::new(),
                    overflowed: false,
                    source_offset: None,
                },
                alt_stack: KittyStack::Known {
                    entries: Vec::new(),
                    overflowed: false,
                    source_offset: None,
                },
                modify_other_keys: ModifyOtherKeys {
                    value: ModifyOtherKeysValue::Known(0),
                    source_offset: None,
                },
            },
            InitialKnowledge::LateAttach => KeyboardState {
                main_stack: KittyStack::Unknown {
                    source_offset: None,
                },
                alt_stack: KittyStack::Unknown {
                    source_offset: None,
                },
                modify_other_keys: ModifyOtherKeys {
                    value: ModifyOtherKeysValue::Unknown,
                    source_offset: None,
                },
            },
        };
        Ok(Self { max_depth, state })
    }

    pub fn from_state(state: KeyboardState, max_depth: usize) -> Result<Self, DetachedError> {
        if max_depth == 0 || max_depth > CEILING_KEYBOARD_STACK_DEPTH {
            return Err(DetachedError::InvalidLimits);
        }
        for stack in [&state.main_stack, &state.alt_stack] {
            if let KittyStack::Known { entries, .. } = stack {
                if entries.len() > max_depth || entries.iter().any(|&f| f > 31) {
                    return Err(DetachedError::InvalidLimits);
                }
            }
        }
        if let ModifyOtherKeysValue::Known(level) = state.modify_other_keys.value {
            if level > 2 {
                return Err(DetachedError::InvalidLimits);
            }
        }
        Ok(Self { max_depth, state })
    }

    pub fn state(&self) -> &KeyboardState {
        &self.state
    }

    pub fn mark_gap(&mut self, offset: u64) {
        self.state.main_stack = KittyStack::Unknown {
            source_offset: Some(offset),
        };
        self.state.alt_stack = KittyStack::Unknown {
            source_offset: Some(offset),
        };
        self.state.modify_other_keys = ModifyOtherKeys {
            value: ModifyOtherKeysValue::Unknown,
            source_offset: Some(offset),
        };
    }

    /// Classify whether an event is a recognized keyboard protocol sequence
    /// (excluding RIS/DECSTR which are already tracked resets) and apply it.
    /// Returns `true` if the event was a keyboard protocol sequence.
    pub fn apply_event(&mut self, ev: &Event, modes: &ModeState) -> bool {
        match ev {
            Event::Esc {
                range,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
            } => {
                if !*had_embedded_c0_or_del && intermediates.is_empty() && *final_byte == b'c' {
                    // RIS
                    self.state.main_stack = KittyStack::Known {
                        entries: Vec::new(),
                        overflowed: false,
                        source_offset: Some(range.start),
                    };
                    self.state.alt_stack = KittyStack::Known {
                        entries: Vec::new(),
                        overflowed: false,
                        source_offset: Some(range.start),
                    };
                    self.state.modify_other_keys = ModifyOtherKeys {
                        value: ModifyOtherKeysValue::Known(0),
                        source_offset: Some(range.start),
                    };
                }
                false
            }
            Event::Csi {
                range,
                private_marker,
                params,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
            } => {
                if *had_embedded_c0_or_del {
                    return false;
                }
                // DECSTR: CSI ! p
                if private_marker.is_none()
                    && params.is_empty()
                    && intermediates.as_slice() == b"!"
                    && *final_byte == b'p'
                {
                    let reset_stack = KittyStack::Known {
                        entries: Vec::new(),
                        overflowed: false,
                        source_offset: Some(range.start),
                    };
                    match modes.alternate_screen.value {
                        TriState::Known(true) => self.state.alt_stack = reset_stack,
                        TriState::Known(false) => self.state.main_stack = reset_stack,
                        TriState::Unknown => {
                            self.state.main_stack = reset_stack.clone();
                            self.state.alt_stack = reset_stack;
                        }
                    }
                    self.state.modify_other_keys = ModifyOtherKeys {
                        value: ModifyOtherKeysValue::Known(0),
                        source_offset: Some(range.start),
                    };
                    return false;
                }

                if !intermediates.is_empty() || params.iter().any(|s| !s.subparams.is_empty()) {
                    return false;
                }

                // modifyOtherKeys: CSI > 4 ; level m  or  CSI > 4 m
                if *private_marker == Some(b'>') && *final_byte == b'm' {
                    if let Some(level) = parse_modify_other_keys(params) {
                        self.state.modify_other_keys = ModifyOtherKeys {
                            value: ModifyOtherKeysValue::Known(level),
                            source_offset: Some(range.start),
                        };
                        return true;
                    }
                    return false;
                }

                if *final_byte != b'u' {
                    return false;
                }

                match *private_marker {
                    // Push: CSI > flags u
                    Some(b'>') => {
                        let Some(flags) = parse_kitty_push(params) else {
                            return false;
                        };
                        self.apply_kitty_push(range.start, flags, modes.alternate_screen.value);
                        true
                    }
                    // Pop: CSI < count u
                    Some(b'<') => {
                        let Some(count) = parse_kitty_pop(params) else {
                            return false;
                        };
                        self.apply_kitty_pop(range.start, count, modes.alternate_screen.value);
                        true
                    }
                    // Set/Modify: CSI = flags ; mode u
                    Some(b'=') => {
                        let Some((flags, mode)) = parse_kitty_set(params) else {
                            return false;
                        };
                        self.apply_kitty_set(
                            range.start,
                            flags,
                            mode,
                            modes.alternate_screen.value,
                        );
                        true
                    }
                    _ => false,
                }
            }
            _ => false,
        }
    }

    fn active_stack_mut(
        &mut self,
        alt_screen: TriState,
        seq_start: u64,
    ) -> Option<&mut KittyStack> {
        match alt_screen {
            TriState::Known(true) => Some(&mut self.state.alt_stack),
            TriState::Known(false) => Some(&mut self.state.main_stack),
            TriState::Unknown => {
                self.state.main_stack = KittyStack::Unknown {
                    source_offset: Some(seq_start),
                };
                self.state.alt_stack = KittyStack::Unknown {
                    source_offset: Some(seq_start),
                };
                None
            }
        }
    }

    fn apply_kitty_push(&mut self, seq_start: u64, flags: u8, alt_screen: TriState) {
        let max_depth = self.max_depth;
        let Some(stack) = self.active_stack_mut(alt_screen, seq_start) else {
            return;
        };
        if let KittyStack::Known {
            entries,
            overflowed,
            source_offset,
        } = stack
        {
            if entries.len() == max_depth {
                entries.remove(0);
                *overflowed = true;
            }
            entries.push(flags);
            *source_offset = Some(seq_start);
        }
    }

    fn apply_kitty_pop(&mut self, seq_start: u64, count: usize, alt_screen: TriState) {
        let Some(stack) = self.active_stack_mut(alt_screen, seq_start) else {
            return;
        };
        if let KittyStack::Known {
            entries,
            overflowed,
            source_offset,
        } = stack
        {
            if count > entries.len() && *overflowed {
                *stack = KittyStack::Unknown {
                    source_offset: Some(seq_start),
                };
            } else {
                let to_pop = count.min(entries.len());
                entries.truncate(entries.len() - to_pop);
                *source_offset = Some(seq_start);
            }
        }
    }

    fn apply_kitty_set(&mut self, seq_start: u64, flags: u8, mode: u8, alt_screen: TriState) {
        let Some(stack) = self.active_stack_mut(alt_screen, seq_start) else {
            return;
        };
        if let KittyStack::Known {
            entries,
            source_offset,
            ..
        } = stack
        {
            if entries.is_empty() {
                entries.push(0);
            }
            if let Some(top) = entries.last_mut() {
                match mode {
                    1 => *top = flags,
                    2 => *top |= flags,
                    3 => *top &= !flags,
                    _ => unreachable!(),
                }
            }
            *source_offset = Some(seq_start);
        }
    }
}

pub(crate) fn is_keyboard_csi(
    private_marker: Option<u8>,
    params: &[ParamSlot],
    intermediates: &[u8],
    final_byte: u8,
    had_embedded_c0_or_del: bool,
) -> bool {
    if had_embedded_c0_or_del
        || !intermediates.is_empty()
        || params.iter().any(|s| !s.subparams.is_empty())
    {
        return false;
    }
    if private_marker == Some(b'>') && final_byte == b'm' {
        return parse_modify_other_keys(params).is_some();
    }
    if final_byte != b'u' {
        return false;
    }
    match private_marker {
        Some(b'>') => parse_kitty_push(params).is_some(),
        Some(b'<') => parse_kitty_pop(params).is_some(),
        Some(b'=') => parse_kitty_set(params).is_some(),
        _ => false,
    }
}

fn parse_modify_other_keys(params: &[ParamSlot]) -> Option<u8> {
    if params.is_empty() || params.len() > 2 || params[0].value != Some(4) {
        return None;
    }
    if params.len() == 1 {
        return Some(0);
    }
    match params[1].value {
        None | Some(0) => Some(0),
        Some(1) => Some(1),
        Some(2) => Some(2),
        _ => None,
    }
}

fn parse_kitty_push(params: &[ParamSlot]) -> Option<u8> {
    if params.is_empty() {
        return Some(0);
    }
    if params.len() == 1 {
        let v = params[0].value.unwrap_or(0);
        if v <= 31 {
            return Some(v as u8);
        }
    }
    None
}

fn parse_kitty_pop(params: &[ParamSlot]) -> Option<usize> {
    if params.is_empty() {
        return Some(1);
    }
    if params.len() == 1 {
        let v = params[0].value.unwrap_or(0);
        return Some(if v == 0 { 1 } else { usize::from(v) });
    }
    None
}

fn parse_kitty_set(params: &[ParamSlot]) -> Option<(u8, u8)> {
    if params.is_empty() || params.len() > 2 {
        return None;
    }
    let flags = params[0].value?;
    if flags > 31 {
        return None;
    }
    let mode = if params.len() == 1 {
        1
    } else {
        match params[1].value {
            None | Some(1) => 1,
            Some(2) => 2,
            Some(3) => 3,
            _ => return None,
        }
    };
    Some((flags as u8, mode))
}
