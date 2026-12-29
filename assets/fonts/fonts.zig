//! The UI faces: the two the vector exports embed (PDF `FontFile2`, PostScript Type 42), in
//! the canvas's fallback order (the Noto Sans subset, then KaTeX Main for the arrows and
//! relations it lacks), and the window's prose faces (`view/gui/prose.zig` `FONTS`). All are
//! TrueType files under the SIL OFL 1.1 (their licences sit beside them). A module root so
//! `@embedFile` reaches the files here.

/// Noto Sans subset to the UI's scripts and symbols.
pub const noto = @embedFile("NotoSans-UI.ttf");
/// KaTeX Main Regular.
pub const katex = @embedFile("KaTeX_Main-Regular.ttf");
/// Noto Sans at weight 700 over `noto`'s characters, with KaTeX Main Bold's arrows and
/// relations it lacks: rows with `face bold`, prose `**strong**` and headings.
pub const bold = @embedFile("NotoSans-UI-Bold.ttf");
/// `noto` leaned by 12 degrees (its outlines sheared with fontTools, its hints dropped): prose
/// `*em*`.
pub const italic = @embedFile("NotoSans-UI-Oblique.ttf");
/// KaTeX Typewriter: monospace (`code`, fences, the text tab).
pub const mono = @embedFile("KaTeX_Typewriter-Regular.ttf");
/// KaTeX Math Italic: math letters and lowercase Greek.
pub const math_italic = @embedFile("KaTeX_Math-Italic.ttf");
/// KaTeX Size1: big operators (∑ ∏ ∮ …).
pub const big = @embedFile("KaTeX_Size1-Regular.ttf");
