//! The UI faces: the two the vector exports embed (PDF `FontFile2`, PostScript Type 42), in
//! the canvas's fallback order (`ui`, then KaTeX Main for the arrows and relations it lacks),
//! and the window's prose faces (`view/gui/prose.zig` `FONTS`). All are TrueType files under the
//! SIL OFL 1.1 (their licences sit beside them). A module root so `@embedFile` reaches the files
//! here.
//!
//! The Schemify faces are cut from others with fontTools, their hints dropped, to the characters
//! the interface writes: Inter 4.1 (weight 420, optical size 14, digits of one width), with Noto
//! Sans's glyphs for the Greek, mathematical and invisible characters it lacks.

/// The interface's face, and the canvas's.
pub const ui = @embedFile("Schemify-UI.ttf");
/// KaTeX Main Regular.
pub const katex = @embedFile("KaTeX_Main-Regular.ttf");
/// `ui` at weight 620, with KaTeX Main Bold's arrows and relations it lacks: rows with `face
/// bold`, prose `**strong**` and headings.
pub const bold = @embedFile("Schemify-UI-Bold.ttf");
/// Inter Italic as `ui`: prose `*em*`.
pub const italic = @embedFile("Schemify-UI-Italic.ttf");
/// IBM Plex Mono, with KaTeX Typewriter's Greek capitals: monospace (`face mono`, `code`, fences,
/// the text tab).
pub const mono = @embedFile("Schemify-Mono.ttf");
/// KaTeX Math Italic: math letters and lowercase Greek.
pub const math_italic = @embedFile("KaTeX_Math-Italic.ttf");
/// KaTeX Size1: big operators (∑ ∏ ∮ …).
pub const big = @embedFile("KaTeX_Size1-Regular.ttf");
