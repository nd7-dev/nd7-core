//! Key-name parsing and `nd7term` key encoding for `block.input` (`send-key`).

use nd7term::{
    Terminal,
    input::{
        key::{Key, KeyAction, KeyEvent},
        mouse::mod_bits,
    },
};

/// Encodes a Rex/tmux-style key name (e.g. `Enter`, `Tab`, `C-c`, `M-x`, `Up`, `F1`, `a`)
/// using `term`'s current keyboard modes.
pub fn encode_key_name(term: &Terminal, spec: &str) -> Result<Vec<u8>, String> {
    if spec.is_empty() {
        return Err("empty key name".to_owned());
    }

    let (mods, base) = parse_modifiers(spec);
    if base.is_empty() {
        return Err(format!("key `{spec}` has modifiers without a key name"));
    }

    // Special alias `BTab` / `BackTab` => Shift+Tab.
    if base.eq_ignore_ascii_case("btab") || base.eq_ignore_ascii_case("backtab") {
        let ev = KeyEvent {
            action: KeyAction::Press,
            key: Key::Tab,
            mods: mods | mod_bits::SHIFT,
            ..KeyEvent::default()
        };
        return Ok(term.encode_key(&ev));
    }

    if let Some((key, unshifted)) = named_key(base) {
        let ev = KeyEvent {
            action: KeyAction::Press,
            key,
            mods,
            unshifted_codepoint: unshifted,
            ..KeyEvent::default()
        };
        let bytes = term.encode_key(&ev);
        if !bytes.is_empty() {
            return Ok(bytes);
        }
    }

    // Single character (ASCII or UTF-8).
    let mut chars = base.chars();
    if let (Some(ch), None) = (chars.next(), chars.next()) {
        if let Some((key, unshifted, extra_shift)) = char_to_key(ch) {
            let mut utf8_buf = [0u8; 4];
            let utf8 = if (mods & (mod_bits::CTRL | mod_bits::ALT | mod_bits::SUPER)) == 0 {
                ch.encode_utf8(&mut utf8_buf).as_bytes()
            } else {
                b""
            };
            let ev = KeyEvent {
                action: KeyAction::Press,
                key,
                mods: mods | if extra_shift { mod_bits::SHIFT } else { 0 },
                utf8,
                unshifted_codepoint: unshifted,
                ..KeyEvent::default()
            };
            let bytes = term.encode_key(&ev);
            if !bytes.is_empty() {
                return Ok(bytes);
            }
        }
        // Fallback for non-ASCII printable characters without Ctrl/Super.
        if (mods & (mod_bits::CTRL | mod_bits::SUPER)) == 0 {
            let mut out = Vec::new();
            if (mods & mod_bits::ALT) != 0 {
                out.push(0x1b);
            }
            let mut buf = [0u8; 4];
            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
            return Ok(out);
        }
    }

    Err(format!("unknown key `{spec}`"))
}

fn parse_modifiers(mut s: &str) -> (u16, &str) {
    let mut mods = 0u16;
    loop {
        if let Some(rest) = strip_prefix_ci(s, "c-")
            .or_else(|| strip_prefix_ci(s, "ctrl-"))
            .or_else(|| strip_prefix_ci(s, "ctrl+"))
        {
            mods |= mod_bits::CTRL;
            s = rest;
        } else if let Some(rest) = strip_prefix_ci(s, "m-")
            .or_else(|| strip_prefix_ci(s, "alt-"))
            .or_else(|| strip_prefix_ci(s, "alt+"))
            .or_else(|| strip_prefix_ci(s, "meta-"))
            .or_else(|| strip_prefix_ci(s, "meta+"))
        {
            mods |= mod_bits::ALT;
            s = rest;
        } else if let Some(rest) = strip_prefix_ci(s, "s-")
            .or_else(|| strip_prefix_ci(s, "shift-"))
            .or_else(|| strip_prefix_ci(s, "shift+"))
        {
            mods |= mod_bits::SHIFT;
            s = rest;
        } else if let Some(rest) = strip_prefix_ci(s, "super-")
            .or_else(|| strip_prefix_ci(s, "super+"))
            .or_else(|| strip_prefix_ci(s, "cmd-"))
            .or_else(|| strip_prefix_ci(s, "cmd+"))
        {
            mods |= mod_bits::SUPER;
            s = rest;
        } else {
            break;
        }
    }
    (mods, s)
}

fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if s.len() > prefix.len() && s.is_char_boundary(prefix.len()) {
        let head = &s[..prefix.len()];
        if head.eq_ignore_ascii_case(prefix) {
            return Some(&s[prefix.len()..]);
        }
    }
    None
}

fn named_key(name: &str) -> Option<(Key, u32)> {
    let lower = name.to_ascii_lowercase();
    let res = match lower.as_str() {
        "enter" | "return" | "cr" => (Key::Enter, '\r' as u32),
        "tab" => (Key::Tab, '\t' as u32),
        "escape" | "esc" => (Key::Escape, 0x1b),
        "backspace" | "bspace" | "bs" => (Key::Backspace, 0x7f),
        "space" => (Key::Space, ' ' as u32),
        "up" | "arrowup" => (Key::ArrowUp, 0),
        "down" | "arrowdown" => (Key::ArrowDown, 0),
        "left" | "arrowleft" => (Key::ArrowLeft, 0),
        "right" | "arrowright" => (Key::ArrowRight, 0),
        "home" => (Key::Home, 0),
        "end" => (Key::End, 0),
        "pageup" | "pgup" | "ppage" => (Key::PageUp, 0),
        "pagedown" | "pgdn" | "npage" => (Key::PageDown, 0),
        "insert" | "ins" | "ic" => (Key::Insert, 0),
        "delete" | "del" | "dc" => (Key::Delete, 0),
        "f1" => (Key::F1, 0),
        "f2" => (Key::F2, 0),
        "f3" => (Key::F3, 0),
        "f4" => (Key::F4, 0),
        "f5" => (Key::F5, 0),
        "f6" => (Key::F6, 0),
        "f7" => (Key::F7, 0),
        "f8" => (Key::F8, 0),
        "f9" => (Key::F9, 0),
        "f10" => (Key::F10, 0),
        "f11" => (Key::F11, 0),
        "f12" => (Key::F12, 0),
        _ => return None,
    };
    Some(res)
}

fn char_to_key(ch: char) -> Option<(Key, u32, bool)> {
    let (key, unshifted, shifted) = match ch {
        'a'..='z' => {
            let k = match ch {
                'a' => Key::KeyA,
                'b' => Key::KeyB,
                'c' => Key::KeyC,
                'd' => Key::KeyD,
                'e' => Key::KeyE,
                'f' => Key::KeyF,
                'g' => Key::KeyG,
                'h' => Key::KeyH,
                'i' => Key::KeyI,
                'j' => Key::KeyJ,
                'k' => Key::KeyK,
                'l' => Key::KeyL,
                'm' => Key::KeyM,
                'n' => Key::KeyN,
                'o' => Key::KeyO,
                'p' => Key::KeyP,
                'q' => Key::KeyQ,
                'r' => Key::KeyR,
                's' => Key::KeyS,
                't' => Key::KeyT,
                'u' => Key::KeyU,
                'v' => Key::KeyV,
                'w' => Key::KeyW,
                'x' => Key::KeyX,
                'y' => Key::KeyY,
                'z' => Key::KeyZ,
                _ => unreachable!(),
            };
            (k, ch as u32, false)
        }
        'A'..='Z' => {
            let lower = ch.to_ascii_lowercase();
            let (k, u, _) = char_to_key(lower)?;
            (k, u, true)
        }
        '0' => (Key::Digit0, '0' as u32, false),
        '1' => (Key::Digit1, '1' as u32, false),
        '2' => (Key::Digit2, '2' as u32, false),
        '3' => (Key::Digit3, '3' as u32, false),
        '4' => (Key::Digit4, '4' as u32, false),
        '5' => (Key::Digit5, '5' as u32, false),
        '6' => (Key::Digit6, '6' as u32, false),
        '7' => (Key::Digit7, '7' as u32, false),
        '8' => (Key::Digit8, '8' as u32, false),
        '9' => (Key::Digit9, '9' as u32, false),
        ' ' => (Key::Space, ' ' as u32, false),
        '-' => (Key::Minus, '-' as u32, false),
        '=' => (Key::Equal, '=' as u32, false),
        '[' => (Key::BracketLeft, '[' as u32, false),
        ']' => (Key::BracketRight, ']' as u32, false),
        '\\' => (Key::Backslash, '\\' as u32, false),
        ';' => (Key::Semicolon, ';' as u32, false),
        '\'' => (Key::Quote, '\'' as u32, false),
        '`' => (Key::Backquote, '`' as u32, false),
        ',' => (Key::Comma, ',' as u32, false),
        '.' => (Key::Period, '.' as u32, false),
        '/' => (Key::Slash, '/' as u32, false),
        _ => return None,
    };
    Some((key, unshifted, shifted))
}

#[cfg(test)]
mod tests {
    use super::*;
    use nd7term::Config;

    #[test]
    fn encodes_common_keys_and_respects_terminal_modes() {
        let mut term = Terminal::new(Config::new(80, 24));
        assert_eq!(encode_key_name(&term, "Enter").unwrap(), b"\r");
        assert_eq!(encode_key_name(&term, "Tab").unwrap(), b"\t");
        assert_eq!(encode_key_name(&term, "Escape").unwrap(), b"\x1b");
        assert_eq!(encode_key_name(&term, "C-c").unwrap(), b"\x03");
        assert_eq!(encode_key_name(&term, "Ctrl+d").unwrap(), b"\x04");
        assert_eq!(encode_key_name(&term, "Up").unwrap(), b"\x1b[A");

        // Enable DECCKM application cursor keys: Up becomes ESC O A.
        term.feed(b"\x1b[?1h");
        assert_eq!(encode_key_name(&term, "Up").unwrap(), b"\x1bOA");
    }
}
