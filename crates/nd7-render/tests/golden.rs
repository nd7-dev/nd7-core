//! Golden-image and property harness for the terminal renderer.
//!
//! Two kinds of check run over the same headless surfaces:
//!
//! * **Pixel goldens** compare a whole frame with a PNG under `tests/golden/`.
//!   They catch any change in output but only on the machine that blessed them,
//!   so `tests/golden/manifest.txt` records an environment fingerprint and the
//!   comparison is skipped when the fingerprint no longer matches.
//! * **Property checks** compare crops of one render with crops of another
//!   render made by this same harness. They need no stored image and keep
//!   working after a renderer rewrite.
//!
//! Checks that the renderer is known to fail are listed as `known_broken`. A
//! known-broken check that starts passing fails the run, so the list cannot rot.
//!
//! Run it with `cargo test -p nd7-render --test golden`, and rewrite the
//! references with `ND7_BLESS=1 cargo test -p nd7-render --test golden`.

use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use nd7_render::surface::{NullHost, Surface, SurfaceConfig};
use nd7term::grid::CellWide;

/// Font size and DPI scale every case renders at.
const FONT_PT: f32 = 13.0;
const SCALE: f32 = 2.0;

/// DEC mode 2027: store one grapheme cluster per cell. The VT core splits
/// emoji sequences across cells without it. [`Surface`] now sets it by default,
/// so the cases that send it only state what they depend on; `mode-2027-default`
/// is the case that leaves it out on purpose.
const M2027: &str = "\x1b[?2027h";
/// Hide the cursor. Property checks crop single cells, and a cursor block
/// parked on one of them would drown the glyph it is comparing.
const HIDE_CURSOR: &str = "\x1b[?25l";

/// Per-channel slack when comparing a frame with its PNG reference, and the
/// share of pixels allowed to exceed it.
///
/// Repeated runs on one machine read back byte-identical frames (measured with
/// both thresholds at zero: three consecutive suite runs, no differing pixel in
/// any reference), so these numbers are margin against driver rounding rather
/// than observed noise. 0.02% of the smallest reference is 13 pixels, well under
/// the 80-odd inked pixels of a single glyph, so one wrong character still fails.
const GOLDEN_DELTA: u8 = 2;
const GOLDEN_DIFF_FRACTION: f64 = 0.0002;

/// The same thresholds for crop-against-crop comparisons, which run inside one
/// process and are likewise bit-identical in practice. The looser channel slack
/// absorbs a stray antialiased edge pixel without hiding a different glyph.
const CROP_DELTA: u8 = 8;
const CROP_DIFF_FRACTION: f64 = 0.005;

/// A pixel counts as ink when any channel is this far from the background.
const INK_DELTA: u8 = 24;

/// Rendered once into a throwaway surface so the fingerprint lists every font
/// the suite can reach, whichever cases happen to be in the table: Latin,
/// Arabic, Hebrew, Persian, Urdu, Devanagari, Thai, CJK and emoji. Box drawing,
/// blocks and Powerline are left out: the renderer draws those itself, so they
/// reach no font and the pixels they produce do not depend on one.
const FINGERPRINT_PROBE: &str = "A \u{645} \u{5E9} \u{633} \u{6C1} \u{928} \u{E2A} \u{65E5} \
     \u{1F642}\u{1F44D}\u{1F3FD}\u{1F1EA}\u{1F1EC}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";

fn golden_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden")
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

/// Cell grid geometry in physical pixels, probed once from a scratch surface.
#[derive(Clone, Copy)]
struct Geom {
    cw: u32,
    ch: u32,
    pad_x: u32,
    pad_y: u32,
}

/// One rendered frame plus the surface that produced it.
struct Shot {
    surface: Surface,
    geom: Geom,
    width: u32,
    px: Vec<u8>,
    bg: [u8; 3],
}

impl Shot {
    /// Render `bytes` into a fresh headless surface sized to exactly `cols` x `rows`.
    fn new(geom: Geom, cols: u16, rows: u16, bytes: &str, select_all: bool) -> Self {
        let cfg = SurfaceConfig {
            width_px: geom.pad_x * 2 + u32::from(cols) * geom.cw,
            height_px: geom.pad_y * 2 + u32::from(rows) * geom.ch,
            scale_factor: SCALE,
            font_size_pt: FONT_PT,
            ..SurfaceConfig::default()
        };
        let mut surface = Surface::new_headless(cfg, Box::new(NullHost));
        surface.feed(bytes.as_bytes());
        if select_all {
            surface.select_all();
        }
        surface.render(true).expect("offscreen render");
        surface.wait_gpu_idle();
        let (width, _, px) = surface.readback().expect("offscreen readback");
        let bg = [px[0], px[1], px[2]];
        Self {
            surface,
            geom,
            width,
            px,
            bg,
        }
    }

    /// Render a reference string with the same geometry as this shot.
    fn reference(&self, cols: u16, text: &str) -> Shot {
        Shot::new(
            self.geom,
            cols,
            1,
            &format!("{HIDE_CURSOR}{M2027}{text}"),
            false,
        )
    }

    fn inked(&self, x: u32, y: u32) -> bool {
        let o = ((y * self.width + x) * 4) as usize;
        self.px[o].abs_diff(self.bg[0]) > INK_DELTA
            || self.px[o + 1].abs_diff(self.bg[1]) > INK_DELTA
            || self.px[o + 2].abs_diff(self.bg[2]) > INK_DELTA
    }

    fn cell_origin(&self, col: u32, row: u32) -> (u32, u32) {
        (
            self.geom.pad_x + col * self.geom.cw,
            self.geom.pad_y + row * self.geom.ch,
        )
    }

    /// Pixels of `span` cells starting at `(col, row)`, row by row.
    fn crop(&self, col: u32, row: u32, span: u32) -> Vec<u8> {
        let (x0, y0) = self.cell_origin(col, row);
        let bytes = (span * self.geom.cw * 4) as usize;
        let mut out = Vec::with_capacity(bytes * self.geom.ch as usize);
        for y in y0..y0 + self.geom.ch {
            let o = ((y * self.width + x0) * 4) as usize;
            out.extend_from_slice(&self.px[o..o + bytes]);
        }
        out
    }

    fn cell_ink(&self, col: u32, row: u32) -> u32 {
        let (x0, y0) = self.cell_origin(col, row);
        let mut n = 0;
        for y in y0..y0 + self.geom.ch {
            for x in x0..x0 + self.geom.cw {
                n += u32::from(self.inked(x, y));
            }
        }
        n
    }

    /// First and last inked pixel column of `row`, measured from the grid origin.
    fn ink_columns(&self, row: u32, cols: u32) -> Option<(u32, u32)> {
        let (x0, y0) = self.cell_origin(0, row);
        let (mut lo, mut hi) = (u32::MAX, 0u32);
        for y in y0..y0 + self.geom.ch {
            for x in x0..x0 + cols * self.geom.cw {
                if self.inked(x, y) {
                    lo = lo.min(x - x0);
                    hi = hi.max(x - x0);
                }
            }
        }
        (lo != u32::MAX).then_some((lo, hi))
    }

    /// The cell at `(col, row)` of the visible grid.
    fn cell(&self, col: u16, row: usize) -> nd7term::grid::PackedCell {
        let term = self.surface.terminal();
        term.screen_cell(term.viewport_row_offset() + row, col)
            .expect("cell inside the grid")
    }
}

/// Probe the cell geometry, or `None` when the machine has no GPU adapter.
fn probe_geometry() -> Option<Geom> {
    let mut surface = Surface::new_headless(
        SurfaceConfig {
            width_px: 400,
            height_px: 200,
            scale_factor: SCALE,
            font_size_pt: FONT_PT,
            ..SurfaceConfig::default()
        },
        Box::new(NullHost),
    );
    surface.render(true).ok()?;
    surface.readback()?;
    let g = surface.cell_grid_size();
    let (pad_x, pad_y) = surface.padding_px();
    Some(Geom {
        cw: g.cell_width_px,
        ch: g.cell_height_px,
        pad_x: pad_x as u32,
        pad_y: pad_y as u32,
    })
}

// ---------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------

/// Count pixels whose channels differ by more than `delta`.
fn differing_pixels(a: &[u8], b: &[u8], delta: u8) -> usize {
    a.as_chunks::<4>()
        .0
        .iter()
        .zip(b.as_chunks::<4>().0)
        .filter(|(p, q)| (0..3).any(|i| p[i].abs_diff(q[i]) > delta))
        .count()
}

/// Whether two crops show the same drawing.
fn same_crop(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let pixels = a.len() / 4;
    (differing_pixels(a, b, CROP_DELTA) as f64) <= CROP_DIFF_FRACTION * pixels as f64
}

// ---------------------------------------------------------------------------
// Cases
// ---------------------------------------------------------------------------

type CheckFn = fn(&Shot) -> Result<(), String>;

struct Check {
    name: &'static str,
    known_broken: bool,
    run: CheckFn,
}

enum Kind {
    /// Compare the whole frame with a PNG reference. `Some(reason)` marks a
    /// reference that records output we know is wrong.
    Pixel(Option<&'static str>),
    Property(&'static [Check]),
}

struct Case {
    name: &'static str,
    cols: u16,
    rows: u16,
    bytes: String,
    select_all: bool,
    kind: Kind,
}

fn pixel(
    name: &'static str,
    cols: u16,
    rows: u16,
    bytes: String,
    wrong: Option<&'static str>,
) -> Case {
    Case {
        name,
        cols,
        rows,
        bytes,
        select_all: false,
        kind: Kind::Pixel(wrong),
    }
}

fn property(
    name: &'static str,
    cols: u16,
    rows: u16,
    bytes: String,
    checks: &'static [Check],
) -> Case {
    Case {
        name,
        cols,
        rows,
        bytes,
        select_all: false,
        kind: Kind::Property(checks),
    }
}

// --- pixel golden content ---------------------------------------------------

fn colors_256() -> String {
    let mut s = String::from("\x1b[1;1H");
    for i in 0..16 {
        let _ = write!(s, "\x1b[48;5;{i}m  ");
    }
    let _ = write!(s, "\x1b[0m\x1b[2;1H");
    // 216 single-cell swatches wrap at exactly 80 columns: rows 2, 3 and part of 4.
    for i in 16..232 {
        let _ = write!(s, "\x1b[48;5;{i}m ");
    }
    let _ = write!(s, "\x1b[0m\x1b[5;1H");
    for i in 232..256 {
        let _ = write!(s, "\x1b[48;5;{i}m  ");
    }
    s.push_str("\x1b[0m");
    s
}

fn colors_truecolor() -> String {
    let mut s = String::from("\x1b[1;1H");
    for i in 0..80u32 {
        let v = (i * 255 / 79) as u8;
        let _ = write!(s, "\x1b[48;2;{v};0;0m ");
    }
    let _ = write!(s, "\x1b[0m\x1b[2;1H");
    for i in 0..80u32 {
        let v = (i * 255 / 79) as u8;
        let _ = write!(s, "\x1b[48;2;0;{v};0m ");
    }
    let _ = write!(s, "\x1b[0m\x1b[3;1H");
    for i in 0..80u32 {
        let v = (i * 255 / 79) as u8;
        let _ = write!(s, "\x1b[48;2;{};{};{v}m ", 255 - v, v / 2);
    }
    s.push_str("\x1b[0m");
    s
}

fn cases() -> Vec<Case> {
    vec![
        // ---- pixel goldens -------------------------------------------------
        pixel(
            "sgr-styles",
            50,
            3,
            "\x1b[1mbold\x1b[0m \x1b[3mitalic\x1b[0m \x1b[4munder\x1b[0m \
             \x1b[4:3mcurly\x1b[0m \x1b[9mstrike\x1b[0m \x1b[7mreverse\x1b[0m \
             \x1b[2mdim\x1b[0m"
                .to_owned(),
            None,
        ),
        pixel("colors-256", 80, 6, colors_256(), None),
        pixel("colors-truecolor", 80, 4, colors_truecolor(), None),
        pixel(
            "cjk-emoji-combining",
            70,
            3,
            format!(
                "{M2027}wide: \u{65E5}\u{672C}\u{8A9E}\u{30C6}\u{30AD}\u{30B9}\u{30C8} | \
                 emoji: \u{1F642}\u{1F44D}\u{1F3FD}\u{1F1EA}\u{1F1EC} | \
                 combining: e\u{301} a\u{308} | zwj: \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
            ),
            None,
        ),
        pixel(
            "box-powerline-arrows",
            40,
            10,
            "box: \u{250C}\u{2500}\u{2500}\u{252C}\u{2500}\u{2500}\u{2510}\r\n\
             box: \u{2502}ab\u{2502}cd\u{2502}\r\n\
             box: \u{2514}\u{2500}\u{2500}\u{2534}\u{2500}\u{2500}\u{2518}\r\n\
             powerline: \u{E0B0}\u{E0B1}\u{E0B2}\u{E0B3}\r\n\
             arrows: \u{2190} \u{2191} \u{2192} \u{2193}\r\n\
             |0123456789|\r\n\
             |ascii-----|\r\n\
             |\u{65E5}\u{672C}\u{8A9E}\u{6F22}\u{5B57}|"
                .to_owned(),
            None,
        ),
        pixel(
            "arabic",
            40,
            8,
            format!(
                "{M2027}joined:   \u{645}\u{631}\u{62D}\u{628}\u{627} \u{628}\u{627}\u{644}\u{639}\u{627}\u{644}\u{645}\r\n\
                 mixed:    hello \u{645}\u{631}\u{62D}\u{628}\u{627} world 123\r\n\
                 numbers:  \u{627}\u{644}\u{633}\u{639}\u{631} \u{662}\u{665}\u{660} \u{62C}\u{646}\u{64A}\u{647}\r\n\
                 harakat:  \u{628}\u{650}\u{633}\u{652}\u{645}\u{650} \u{627}\u{644}\u{644}\u{651}\u{647}\u{650}\r\n\
                 lam-alef: \u{644}\u{627} \u{633}\u{644}\u{627}\u{645}\r\n\
                 ref:      |0123456789|"
            ),
            Some(
                "Arabic is wrong in every line: isolated letter forms, left to right, \
                 no lam-alef ligature, harakat drawn after the base letter",
            ),
        ),
        pixel(
            "scripts",
            40,
            7,
            format!(
                "{M2027}hebrew:  \u{5E9}\u{5DC}\u{5D5}\u{5DD} \u{5E2}\u{5D5}\u{5DC}\u{5DD}\r\n\
                 persian: \u{633}\u{644}\u{627}\u{645} \u{62F}\u{646}\u{6CC}\u{627}\r\n\
                 urdu:    \u{6C1}\u{6CC}\u{644}\u{648} \u{62F}\u{646}\u{6CC}\u{627}\r\n\
                 hindi:   \u{928}\u{92E}\u{938}\u{94D}\u{924}\u{947} \u{926}\u{941}\u{928}\u{93F}\u{92F}\u{93E}\r\n\
                 thai:    \u{E2A}\u{E27}\u{E31}\u{E2A}\u{E14}\u{E35}\u{E0A}\u{E32}\u{E27}\u{E42}\u{E25}\u{E01}"
            ),
            Some(
                "Hebrew, Persian and Urdu run left to right, and the Persian and Urdu \
                 letters keep their isolated forms. Devanagari shapes each cell on its \
                 own, so the conjunct of \u{938}\u{94D}\u{924} never forms. Thai is right",
            ),
        ),
        Case {
            name: "selection-overlay",
            cols: 30,
            rows: 3,
            bytes: "select me\r\nand me too".to_owned(),
            select_all: true,
            kind: Kind::Pixel(None),
        },
        // ---- property checks -----------------------------------------------
        property(
            "arabic-joining",
            8,
            1,
            format!("{HIDE_CURSOR}\u{628}\u{628}\u{628}\u{628}"),
            &[Check {
                name: "initial-form-differs-from-medial",
                known_broken: true,
                run: check_arabic_joining,
            }],
        ),
        property(
            "arabic-rtl-order",
            8,
            1,
            format!("{HIDE_CURSOR}\u{627}\u{62F}\u{631}"),
            &[
                Check {
                    name: "first-letter-is-right-most",
                    known_broken: true,
                    run: check_arabic_first_right,
                },
                Check {
                    name: "last-letter-is-left-most",
                    known_broken: true,
                    run: check_arabic_last_left,
                },
            ],
        ),
        property(
            "hebrew-rtl-order",
            8,
            1,
            format!("{HIDE_CURSOR}\u{5E9}\u{5DC}\u{5D5}\u{5DD}"),
            &[Check {
                name: "last-letter-is-left-most",
                known_broken: true,
                run: check_hebrew_last_left,
            }],
        ),
        property(
            "mixed-line",
            24,
            1,
            format!("{HIDE_CURSOR}hello \u{627}\u{62F}\u{631} world 123"),
            &[
                Check {
                    name: "latin-prefix-stays-in-place",
                    known_broken: false,
                    run: check_mixed_prefix,
                },
                Check {
                    name: "latin-and-digits-stay-in-place",
                    known_broken: false,
                    run: check_mixed_tail,
                },
                Check {
                    name: "arabic-run-is-reversed",
                    known_broken: true,
                    run: check_mixed_arabic,
                },
            ],
        ),
        property(
            "lam-alef",
            8,
            1,
            format!("{HIDE_CURSOR}\u{644}\u{627}"),
            &[Check {
                name: "ligature-differs-from-isolated-parts",
                known_broken: true,
                run: check_lam_alef,
            }],
        ),
        property(
            "harakat",
            8,
            1,
            format!("{HIDE_CURSOR}\u{628}\u{650}"),
            &[Check {
                name: "mark-stays-over-the-base-letter",
                known_broken: true,
                run: check_harakat,
            }],
        ),
        property(
            "emoji-skin-tone",
            10,
            1,
            format!("{HIDE_CURSOR}{M2027}\u{1F44D}\u{1F3FD}"),
            &[
                Check {
                    name: "occupies-exactly-two-cells",
                    known_broken: false,
                    run: check_emoji_two_cells,
                },
                Check {
                    name: "differs-from-first-component",
                    known_broken: false,
                    run: check_skin_tone_differs,
                },
            ],
        ),
        property(
            "emoji-flag",
            10,
            1,
            format!("{HIDE_CURSOR}{M2027}\u{1F1EA}\u{1F1EC}"),
            &[
                Check {
                    name: "occupies-exactly-two-cells",
                    known_broken: false,
                    run: check_emoji_two_cells,
                },
                Check {
                    name: "differs-from-first-component",
                    known_broken: false,
                    run: check_flag_differs,
                },
            ],
        ),
        property(
            "emoji-zwj",
            10,
            1,
            format!("{HIDE_CURSOR}{M2027}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"),
            &[
                Check {
                    name: "occupies-exactly-two-cells",
                    known_broken: false,
                    run: check_emoji_two_cells,
                },
                Check {
                    name: "differs-from-first-component",
                    known_broken: false,
                    run: check_zwj_differs,
                },
            ],
        ),
        property(
            "mode-2027-default",
            10,
            1,
            format!("{HIDE_CURSOR}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"),
            &[Check {
                name: "zwj-sequence-is-one-cluster",
                known_broken: false,
                run: check_2027_default,
            }],
        ),
        property(
            "box-horizontal",
            8,
            1,
            format!("{HIDE_CURSOR}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}"),
            &[Check {
                name: "tiles-without-gaps",
                known_broken: false,
                run: check_hline,
            }],
        ),
        property(
            "box-vertical",
            8,
            3,
            format!("{HIDE_CURSOR}\u{2502}\r\n\u{2502}\r\n\u{2502}"),
            &[Check {
                name: "tiles-without-gaps",
                known_broken: false,
                run: check_vline,
            }],
        ),
        property(
            "full-block",
            8,
            1,
            format!("{HIDE_CURSOR}\u{2588}\u{2588}"),
            &[Check {
                name: "fills-the-cell-edge-to-edge",
                known_broken: false,
                run: check_block,
            }],
        ),
        property(
            "half-blocks",
            8,
            1,
            format!("{HIDE_CURSOR}\u{2580}\u{2590}"),
            &[
                Check {
                    name: "upper-half-covers-the-top-half",
                    known_broken: false,
                    run: check_upper_half,
                },
                Check {
                    name: "right-half-covers-the-right-half",
                    known_broken: false,
                    run: check_right_half,
                },
            ],
        ),
        property(
            "powerline",
            8,
            1,
            format!("{HIDE_CURSOR}\u{E0B0}\u{E0B2}"),
            &[
                Check {
                    name: "e0b0-is-a-solid-triangle",
                    known_broken: false,
                    run: check_powerline,
                },
                Check {
                    name: "e0b2-mirrors-e0b0",
                    known_broken: false,
                    run: check_powerline_mirror,
                },
            ],
        ),
        property(
            "cjk-width",
            10,
            1,
            format!("{HIDE_CURSOR}\u{65E5}\u{672C}\u{8A9E}"),
            &[Check {
                name: "two-cells-per-character",
                known_broken: false,
                run: check_cjk_width,
            }],
        ),
        property(
            "combining-width",
            8,
            1,
            format!("{HIDE_CURSOR}e\u{301}"),
            &[Check {
                name: "base-and-mark-share-one-cell",
                known_broken: false,
                run: check_combining_width,
            }],
        ),
        property(
            "ascii-alignment",
            16,
            1,
            format!("{HIDE_CURSOR}|0123456789|"),
            &[Check {
                name: "every-character-sits-in-its-own-cell",
                known_broken: false,
                run: check_ascii_alignment,
            }],
        ),
    ]
}

// ---------------------------------------------------------------------------
// Property checks
// ---------------------------------------------------------------------------

/// In `بببب` the letter nearest the start of the word takes the initial form
/// and the ones inside it take the medial form, so their cells must differ.
///
/// Cells 1 and 3 are compared rather than a cell against an isolated render:
/// `ب` spills three pixels into the cell on its right, and both of these cells
/// have a `ب` to their left, so the spill cancels out.
fn check_arabic_joining(shot: &Shot) -> Result<(), String> {
    if same_crop(&shot.crop(3, 0, 1), &shot.crop(1, 0, 1)) {
        return Err("cell 3 and cell 1 draw the same glyph: no joining forms".into());
    }
    Ok(())
}

/// Alef, dal and reh never join to the letter after them, so each keeps its
/// isolated form and bidi reordering is the only thing under test. None of the
/// three overflows its cell, so a crop holds exactly one letter.
fn check_arabic_first_right(shot: &Shot) -> Result<(), String> {
    let alef = shot.reference(8, "\u{627}");
    if !same_crop(&shot.crop(2, 0, 1), &alef.crop(0, 0, 1)) {
        return Err("logical first letter is not in the right-most cell of the run".into());
    }
    Ok(())
}

fn check_arabic_last_left(shot: &Shot) -> Result<(), String> {
    let reh = shot.reference(8, "\u{631}");
    if !same_crop(&shot.crop(0, 0, 1), &reh.crop(0, 0, 1)) {
        return Err("logical last letter is not in the left-most cell of the run".into());
    }
    Ok(())
}

/// Final mem must land in the left-most cell of `שלום`. The left-most cell is
/// the one to test: shin overflows to the right, so the other end of the run
/// would compare a crop that holds ink from its neighbour.
fn check_hebrew_last_left(shot: &Shot) -> Result<(), String> {
    let mem = shot.reference(8, "\u{5DD}");
    if !same_crop(&shot.crop(0, 0, 1), &mem.crop(0, 0, 1)) {
        return Err("logical last letter is not in the left-most cell of the run".into());
    }
    Ok(())
}

fn check_mixed_prefix(shot: &Shot) -> Result<(), String> {
    let hello = shot.reference(24, "hello");
    if !same_crop(&shot.crop(0, 0, 5), &hello.crop(0, 0, 5)) {
        return Err("`hello` moved out of cells 0..5".into());
    }
    Ok(())
}

fn check_mixed_tail(shot: &Shot) -> Result<(), String> {
    let tail = shot.reference(24, "          world 123");
    if !same_crop(&shot.crop(10, 0, 9), &tail.crop(10, 0, 9)) {
        return Err("`world 123` moved out of cells 10..19".into());
    }
    Ok(())
}

fn check_mixed_arabic(shot: &Shot) -> Result<(), String> {
    let alef = shot.reference(24, "\u{627}");
    if !same_crop(&shot.crop(8, 0, 1), &alef.crop(0, 0, 1)) {
        return Err("the Arabic run is not reversed: its first letter is not in cell 8".into());
    }
    Ok(())
}

/// `لا` is one ligature, so the pair of cells must not look like isolated lam
/// followed by isolated alef.
fn check_lam_alef(shot: &Shot) -> Result<(), String> {
    let lam = shot.reference(8, "\u{644}");
    let alef = shot.reference(8, "\u{627}");
    let (lam_c, alef_c) = (lam.crop(0, 0, 1), alef.crop(0, 0, 1));
    let row = (shot.geom.cw * 4) as usize;
    let mut side_by_side = Vec::with_capacity(lam_c.len() * 2);
    for r in 0..shot.geom.ch as usize {
        side_by_side.extend_from_slice(&lam_c[r * row..(r + 1) * row]);
        side_by_side.extend_from_slice(&alef_c[r * row..(r + 1) * row]);
    }
    if same_crop(&shot.crop(0, 0, 2), &side_by_side) {
        return Err("`lam alef` is drawn as two isolated letters, not a ligature".into());
    }
    Ok(())
}

/// A kasra belongs under its base letter, so every pixel `بِ` adds over plain
/// `ب` must sit inside the base letter's own span, give or take two pixels.
fn check_harakat(shot: &Shot) -> Result<(), String> {
    let base = shot.reference(8, "\u{628}");
    let (lo, hi) = base
        .ink_columns(0, 8)
        .ok_or("the base letter drew no ink at all")?;
    let (x0, y0) = shot.cell_origin(0, 0);
    let mut stray = None;
    for y in y0..y0 + shot.geom.ch {
        for x in x0..x0 + 8 * shot.geom.cw {
            let col = x - x0;
            if shot.inked(x, y) && !base.inked(x, y) && (col + 2 < lo || col > hi + 2) {
                stray =
                    Some(stray.map_or((col, col), |(a, b): (u32, u32)| (a.min(col), b.max(col))));
            }
        }
    }
    match stray {
        Some((a, b)) => Err(format!(
            "the mark adds ink in pixel columns {a}..{b}, outside the base letter's {lo}..{hi}"
        )),
        None => Ok(()),
    }
}

/// An emoji sequence held in one cluster cell draws one glyph two cells wide.
fn check_emoji_two_cells(shot: &Shot) -> Result<(), String> {
    if shot.cell_ink(0, 0) + shot.cell_ink(1, 0) == 0 {
        return Err("nothing was drawn in the first two cells".into());
    }
    let beyond: u32 = (2..10).map(|c| shot.cell_ink(c, 0)).sum();
    if beyond != 0 {
        return Err(format!("{beyond} inked pixels spill past the second cell"));
    }
    Ok(())
}

fn differs_from_component(shot: &Shot, component: &str) -> Result<(), String> {
    let first = shot.reference(10, component);
    if same_crop(&shot.crop(0, 0, 2), &first.crop(0, 0, 2)) {
        return Err(format!(
            "the sequence draws the same glyph as `{component}` alone"
        ));
    }
    Ok(())
}

fn check_skin_tone_differs(shot: &Shot) -> Result<(), String> {
    differs_from_component(shot, "\u{1F44D}")
}

fn check_flag_differs(shot: &Shot) -> Result<(), String> {
    differs_from_component(shot, "\u{1F1EA}")
}

fn check_zwj_differs(shot: &Shot) -> Result<(), String> {
    differs_from_component(shot, "\u{1F468}")
}

/// Without `CSI ? 2027 h` the VT core splits a ZWJ sequence over one cell per
/// emoji. The surface turns the mode on by default so it does not.
fn check_2027_default(shot: &Shot) -> Result<(), String> {
    let head = shot.cell(0, 0);
    if head.wide() != CellWide::Wide {
        return Err("the first cell is not a wide cell".into());
    }
    let term = shot.surface.terminal();
    let suffix = term
        .screen_cell_graphemes(term.viewport_row_offset(), 0)
        .unwrap_or(&[]);
    if suffix.len() != 4 {
        return Err(format!(
            "the cluster cell holds {} continuation codepoints, not the 4 of the sequence",
            suffix.len()
        ));
    }
    if shot.cell(2, 0) != nd7term::grid::PackedCell::EMPTY {
        return Err("the sequence spills into a third cell".into());
    }
    Ok(())
}

/// `─────` must leave an unbroken inked pixel row across all five cells.
fn check_hline(shot: &Shot) -> Result<(), String> {
    let (x0, y0) = shot.cell_origin(0, 0);
    let span = 5 * shot.geom.cw;
    let best = (y0..y0 + shot.geom.ch)
        .map(|y| (x0..x0 + span).filter(|&x| shot.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if best < span {
        return Err(format!(
            "the longest inked row is {best} of {span} pixels: the line breaks at a cell boundary"
        ));
    }
    Ok(())
}

/// `│` stacked over three rows must leave an unbroken inked pixel column.
fn check_vline(shot: &Shot) -> Result<(), String> {
    let (x0, y0) = shot.cell_origin(0, 0);
    let span = 3 * shot.geom.ch;
    let best = (x0..x0 + shot.geom.cw)
        .map(|x| (y0..y0 + span).filter(|&y| shot.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if best < span {
        return Err(format!(
            "the longest inked column is {best} of {span} pixels: the line breaks between rows"
        ));
    }
    Ok(())
}

/// `█` must cover its whole cell, or stacked blocks show seams.
fn check_block(shot: &Shot) -> Result<(), String> {
    let area = shot.geom.cw * shot.geom.ch;
    let ink = shot.cell_ink(0, 0);
    if ink < area {
        return Err(format!(
            "the block covers {ink} of the cell's {area} pixels"
        ));
    }
    Ok(())
}

/// Inked pixels of cell `col` inside `[x0, x1) x [y0, y1)`, in pixels measured
/// from the cell's own top-left corner.
fn ink_in(shot: &Shot, col: u32, x0: u32, y0: u32, x1: u32, y1: u32) -> u32 {
    let (ox, oy) = shot.cell_origin(col, 0);
    (y0..y1)
        .map(|y| (x0..x1).filter(|&x| shot.inked(ox + x, oy + y)).count() as u32)
        .sum()
}

/// `▀` inks the whole top half of its cell and nothing below the halfway line.
fn check_upper_half(shot: &Shot) -> Result<(), String> {
    let (cw, ch) = (shot.geom.cw, shot.geom.ch);
    let half = ch / 2;
    let top = ink_in(shot, 0, 0, 0, cw, half);
    if top != cw * half {
        return Err(format!(
            "the top half holds {top} inked pixels of {}",
            cw * half
        ));
    }
    let below = ink_in(shot, 0, 0, half, cw, ch);
    if below != 0 {
        return Err(format!("{below} inked pixels fall below the halfway line"));
    }
    Ok(())
}

/// `▐` inks the whole right half of its cell and nothing to the left of it.
fn check_right_half(shot: &Shot) -> Result<(), String> {
    let (cw, ch) = (shot.geom.cw, shot.geom.ch);
    let half = cw / 2;
    let right = ink_in(shot, 1, half, 0, cw, ch);
    if right != (cw - half) * ch {
        return Err(format!(
            "the right half holds {right} inked pixels of {}",
            (cw - half) * ch
        ));
    }
    let left = ink_in(shot, 1, 0, 0, half, ch);
    if left != 0 {
        return Err(format!("{left} inked pixels fall left of the halfway line"));
    }
    Ok(())
}

/// `U+E0B2` points the other way: it must be `U+E0B0` mirrored left to right.
fn check_powerline_mirror(shot: &Shot) -> Result<(), String> {
    let row = (shot.geom.cw * 4) as usize;
    let right = shot.crop(1, 0, 1);
    let mut mirrored = Vec::with_capacity(right.len());
    for line in right.chunks_exact(row) {
        mirrored.extend(line.as_chunks::<4>().0.iter().rev().flatten());
    }
    if !same_crop(&shot.crop(0, 0, 1), &mirrored) {
        return Err("U+E0B2 is not the mirror image of U+E0B0".into());
    }
    Ok(())
}

/// `U+E0B0` is a solid right-pointing triangle: its left edge runs the full
/// height of the cell and it covers a good part of the cell's area.
fn check_powerline(shot: &Shot) -> Result<(), String> {
    let (x0, y0) = shot.cell_origin(0, 0);
    let area = shot.geom.cw * shot.geom.ch;
    let ink = shot.cell_ink(0, 0);
    if ink * 4 < area {
        return Err(format!(
            "the cell holds {ink} inked pixels of {area}: no solid triangle"
        ));
    }
    let edge = (y0..y0 + shot.geom.ch)
        .filter(|&y| shot.inked(x0 + 1, y))
        .count() as u32;
    if edge * 10 < shot.geom.ch * 7 {
        return Err(format!(
            "the left edge column is inked over {edge} of {} rows",
            shot.geom.ch
        ));
    }
    Ok(())
}

fn check_cjk_width(shot: &Shot) -> Result<(), String> {
    for (i, cp) in [0x65E5u32, 0x672C, 0x8A9E].iter().enumerate() {
        let col = (i * 2) as u16;
        let head = shot.cell(col, 0);
        if head.wide() != CellWide::Wide || head.cp() != *cp {
            return Err(format!("cell {col} is not the wide head of U+{cp:04X}"));
        }
        if shot.cell(col + 1, 0).wide() != CellWide::SpacerTail {
            return Err(format!("cell {} is not a spacer tail", col + 1));
        }
    }
    Ok(())
}

fn check_combining_width(shot: &Shot) -> Result<(), String> {
    let head = shot.cell(0, 0);
    if head.cp() != u32::from('e') || head.content_tag() != 1 {
        return Err("cell 0 is not a grapheme cell holding `e`".into());
    }
    if shot.cell(1, 0) != nd7term::grid::PackedCell::EMPTY {
        return Err("the combining mark took a cell of its own".into());
    }
    Ok(())
}

fn check_ascii_alignment(shot: &Shot) -> Result<(), String> {
    for col in 0..12 {
        if shot.cell_ink(col, 0) == 0 {
            return Err(format!("cell {col} is blank"));
        }
    }
    if shot.cell_ink(12, 0) != 0 {
        return Err("ink spills past the twelfth cell".into());
    }
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(11, 0, 1)) {
        return Err("the two `|` bars are not drawn alike".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// PNG
// ---------------------------------------------------------------------------

fn bgra_to_rgba(px: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(px.len());
    for p in px.as_chunks::<4>().0 {
        out.extend_from_slice(&[p[2], p[1], p[0], 255]);
    }
    out
}

fn write_png(path: &Path, width: u32, height: u32, rgba: &[u8]) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    }
    let file = fs::File::create(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut encoder = png::Encoder::new(std::io::BufWriter::new(file), width, height);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    let mut writer = encoder
        .write_header()
        .map_err(|e| format!("{}: {e}", path.display()))?;
    writer
        .write_image_data(rgba)
        .map_err(|e| format!("{}: {e}", path.display()))
}

fn read_png(path: &Path) -> Result<(u32, u32, Vec<u8>), String> {
    let file = fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut reader = png::Decoder::new(std::io::BufReader::new(file))
        .read_info()
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let mut buf = vec![0u8; reader.output_buffer_size().unwrap_or(0)];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    if info.color_type != png::ColorType::Rgba || info.bit_depth != png::BitDepth::Eight {
        return Err(format!("{}: not 8-bit RGBA", path.display()));
    }
    buf.truncate(info.buffer_size());
    Ok((info.width, info.height, buf))
}

// ---------------------------------------------------------------------------
// Manifest
// ---------------------------------------------------------------------------

fn os_version() -> String {
    std::process::Command::new("uname")
        .arg("-sr")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .map(|s| s.trim().to_owned())
        .unwrap_or_else(|| std::env::consts::OS.to_owned())
}

/// Lines describing the environment the references were rendered in.
fn fingerprint(geom: Geom) -> Vec<String> {
    let probe = Shot::new(
        geom,
        70,
        2,
        &format!("{HIDE_CURSOR}{M2027}{FINGERPRINT_PROBE}"),
        false,
    );
    let mut lines = vec![
        format!("os {}", os_version()),
        format!(
            "cell {}x{} pad {}x{} scale {SCALE} font {FONT_PT}",
            geom.cw, geom.ch, geom.pad_x, geom.pad_y
        ),
    ];
    for (path, size) in probe.surface.font_files() {
        lines.push(format!("font {size} {}", path.display()));
    }
    lines
}

fn manifest_path() -> PathBuf {
    golden_dir().join("manifest.txt")
}

fn read_fingerprint() -> Vec<String> {
    fs::read_to_string(manifest_path())
        .unwrap_or_default()
        .lines()
        .filter(|l| l.starts_with("os ") || l.starts_with("cell ") || l.starts_with("font "))
        .map(str::to_owned)
        .collect()
}

fn write_manifest(fingerprint: &[String], cases: &[Case]) -> Result<(), String> {
    let mut s = String::from(
        "# Golden references for nd7-render, written by\n\
         #   ND7_BLESS=1 cargo test -p nd7-render --test golden\n\
         # Pixel comparisons are skipped unless the environment below still matches:\n\
         # the references depend on the host's OS and font files.\n",
    );
    for line in fingerprint {
        s.push_str(line);
        s.push('\n');
    }
    s.push_str("\n# `known-wrong` marks a reference that records output we know is wrong.\n");
    for case in cases {
        if let Kind::Pixel(wrong) = case.kind {
            match wrong {
                None => {
                    let _ = writeln!(s, "case {} ok", case.name);
                }
                Some(reason) => {
                    let _ = writeln!(s, "case {} known-wrong {reason}", case.name);
                }
            }
        }
    }
    fs::write(manifest_path(), s).map_err(|e| format!("{}: {e}", manifest_path().display()))
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

enum Outcome {
    Ok,
    StillBroken(String),
    Fixed,
    Failed(String),
    Skipped(String),
    Blessed,
}

fn compare_golden(case: &Case, shot: &Shot, height: u32) -> Outcome {
    let reference = golden_dir().join(format!("{}.png", case.name));
    let actual = bgra_to_rgba(&shot.px);
    let (rw, rh, expected) = match read_png(&reference) {
        Ok(v) => v,
        Err(e) => return Outcome::Failed(format!("{e} (run with ND7_BLESS=1 to write it)")),
    };
    if (rw, rh) != (shot.width, height) {
        return Outcome::Failed(format!(
            "reference is {rw}x{rh}, this frame is {}x{height}",
            shot.width
        ));
    }
    let diff = differing_pixels(&actual, &expected, GOLDEN_DELTA);
    let pixels = (shot.width * height) as usize;
    if (diff as f64) <= GOLDEN_DIFF_FRACTION * pixels as f64 {
        return Outcome::Ok;
    }

    let out = Path::new(env!("CARGO_TARGET_TMPDIR"));
    let actual_path = out.join(format!("{}.actual.png", case.name));
    let diff_path = out.join(format!("{}.diff.png", case.name));
    let mut diff_img = Vec::with_capacity(actual.len());
    for (p, q) in actual
        .as_chunks::<4>()
        .0
        .iter()
        .zip(expected.as_chunks::<4>().0)
    {
        if (0..3).any(|i| p[i].abs_diff(q[i]) > GOLDEN_DELTA) {
            diff_img.extend_from_slice(&[255, 0, 0, 255]);
        } else {
            diff_img.extend_from_slice(&[p[0] / 4, p[1] / 4, p[2] / 4, 255]);
        }
    }
    let mut note = String::new();
    for (path, data) in [(&actual_path, &actual), (&diff_path, &diff_img)] {
        if let Err(e) = write_png(path, shot.width, height, data) {
            let _ = write!(note, " (could not write {}: {e})", path.display());
        }
    }
    Outcome::Failed(format!(
        "{diff} of {pixels} pixels differ; wrote {} and {}{note}",
        actual_path.display(),
        diff_path.display()
    ))
}

fn main() {
    let bless = std::env::var_os("ND7_BLESS").is_some();

    let Some(geom) = probe_geometry() else {
        println!("golden: no GPU adapter on this machine, nothing to compare");
        return;
    };

    let current = fingerprint(geom);
    let stored = read_fingerprint();
    let fingerprint_matches = bless || stored == current;
    println!(
        "golden: cell {}x{} px, padding {}x{}, scale {SCALE}, font {FONT_PT}pt",
        geom.cw, geom.ch, geom.pad_x, geom.pad_y
    );
    if !fingerprint_matches {
        println!(
            "golden: pixel references were rendered in a different environment \
             (fonts or OS differ), comparing properties only"
        );
    }

    let cases = cases();
    let (mut ok, mut broken, mut skipped, mut failed, mut blessed) = (0, 0, 0, 0, 0);

    for case in &cases {
        println!("\n{}", case.name);
        let shot = Shot::new(geom, case.cols, case.rows, &case.bytes, case.select_all);
        let height = geom.pad_y * 2 + u32::from(case.rows) * geom.ch;

        let results: Vec<(&str, Outcome)> = match case.kind {
            Kind::Pixel(_) if bless => {
                let path = golden_dir().join(format!("{}.png", case.name));
                let outcome = match write_png(&path, shot.width, height, &bgra_to_rgba(&shot.px)) {
                    Ok(()) => Outcome::Blessed,
                    Err(e) => Outcome::Failed(e),
                };
                vec![("pixel-golden", outcome)]
            }
            Kind::Pixel(_) if !fingerprint_matches => vec![(
                "pixel-golden",
                Outcome::Skipped("environment fingerprint differs".into()),
            )],
            Kind::Pixel(_) => vec![("pixel-golden", compare_golden(case, &shot, height))],
            Kind::Property(checks) => checks
                .iter()
                .map(|c| {
                    let outcome = match ((c.run)(&shot), c.known_broken) {
                        (Ok(()), false) => Outcome::Ok,
                        (Ok(()), true) => Outcome::Fixed,
                        (Err(e), true) => Outcome::StillBroken(e),
                        (Err(e), false) => Outcome::Failed(e),
                    };
                    (c.name, outcome)
                })
                .collect(),
        };

        for (name, outcome) in results {
            match outcome {
                Outcome::Ok => {
                    ok += 1;
                    println!("  {name:<38} ok");
                }
                Outcome::Blessed => {
                    blessed += 1;
                    println!("  {name:<38} blessed");
                }
                Outcome::StillBroken(why) => {
                    broken += 1;
                    println!("  {name:<38} known broken: {why}");
                }
                Outcome::Skipped(why) => {
                    skipped += 1;
                    println!("  {name:<38} skipped: {why}");
                }
                Outcome::Fixed => {
                    failed += 1;
                    println!("  {name:<38} FAIL: now passing, drop `known_broken` for this check");
                }
                Outcome::Failed(why) => {
                    failed += 1;
                    println!("  {name:<38} FAIL: {why}");
                }
            }
        }
    }

    if bless {
        match write_manifest(&current, &cases) {
            Ok(()) => println!("\nwrote {}", manifest_path().display()),
            Err(e) => {
                failed += 1;
                println!("\nFAIL: {e}");
            }
        }
    }

    println!(
        "\n{} checks: {ok} ok, {broken} known broken, {skipped} skipped, {blessed} blessed, \
         {failed} failed",
        ok + broken + skipped + failed + blessed
    );
    if failed > 0 {
        std::process::exit(1);
    }
}
