# Fixtures

What the tests compare against. Most goldens were recorded once from the Rust version of Schemify this
one replaced (its revision `92a48911`): bytes, texts and bits that must not change by accident. The
programs that recorded them needed that code and are not kept; each folder's `PROVENANCE` says what every
file holds and how it is written, where "main" is that Rust version.

A golden that should change is rewritten by its own test: `SCHEMIFY_BLESS=1 zig build test -- <its name>`
(`zig build test-cli -- --bless` for `cli/verbs`). Look at the diff before you commit it.
