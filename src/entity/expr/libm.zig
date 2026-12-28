//! The only door to transcendental math in expr: Rust `libm 0.2.16` ported line for line, so every
//! result is bit-identical on every target. Nothing in expr calls `@sin`, `@exp`, `@log` or
//! `std.math` transcendentals; `@sqrt`, `@floor`, `@ceil`, `@trunc`, `@round`, `@abs` and `@rem`
//! are exact IEEE operations and used directly.

const trig = @import("libm/trig.zig");
const atrig = @import("libm/atrig.zig");
const exps = @import("libm/exp.zig");
const pows = @import("libm/pow.zig");
const gammas = @import("libm/lgamma.zig");

/// Sine.
pub const sin = trig.sin;
/// Cosine.
pub const cos = trig.cos;
/// Tangent.
pub const tan = trig.tan;
/// Arc sine; NaN outside [-1, 1].
pub const asin = atrig.asin;
/// Arc cosine; NaN outside [-1, 1].
pub const acos = atrig.acos;
/// Arc tangent.
pub const atan = atrig.atan;
/// atan2(y, x): the argument of x + iy.
pub const atan2 = atrig.atan2;
/// e^x.
pub const exp = exps.exp;
/// e^x - 1.
pub const expm1 = exps.expm1;
/// Natural logarithm; NaN below 0, -inf at 0.
pub const log = exps.log;
/// Base-10 logarithm.
pub const log10 = exps.log10;
/// Hyperbolic sine.
pub const sinh = exps.sinh;
/// Hyperbolic cosine.
pub const cosh = exps.cosh;
/// Hyperbolic tangent.
pub const tanh = exps.tanh;
/// x^y.
pub const pow = pows.pow;
/// √(x² + y²) without overflow.
pub const hypot = pows.hypot;
/// x · 2^n.
pub const scalbn = pows.scalbn;
/// ln|Γ(x)|; +inf at 0 and the negative integers.
pub const lgamma = gammas.lgamma;
/// ln(1 + x), accurate near 0.
pub const log1p = gammas.log1p;
