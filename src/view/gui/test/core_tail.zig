//! Test data: the nodes the core adds to the default UI, for tables composed without an editor.

/// The core's state contribution's nodes in a default session (presenter/editor
/// `account.bar`, signed out; its `tooltip` and the other items of its menu are left out).
pub const TAIL = "node core.account.bar dropdown\n  parent activity\n  order 100\n" ++
    "  label Account\n  style activity-button\n  value out\n" ++
    "  icon \"M8 2.67 C9.47 2.67 10.67 3.86 10.67 5.33 C10.67 6.8 9.47 8 8 8 " ++
    "C6.53 8 5.33 6.8 5.33 5.33 C5.33 3.86 6.53 2.67 8 2.67 " ++
    "M2.67 14 C3.34 10.67 12.66 10.67 13.33 14\"\n" ++
    "node core.account.signin.bar item\n  parent core.account.bar\n" ++
    "  label \"Sign in…\"\n  command core.account.signin\n";
