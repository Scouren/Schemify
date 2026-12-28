//! The offline evals of the harness: a scripted model played through the real loop, the real door
//! and a scripted gateway on 127.0.0.1, graded on what the tool layer left. They are tests of the
//! `harness` module, named `eval: …`, so `zig build test -- interactor.harness.` runs them; none
//! needs a gateway, a subscription or a network.
//!
//! - `test_tasks`: the 29 tasks on the essential catalogue (checked, and the scripted ones played);
//! - `test_examples`: every example of tools.records runs, or fails as it is listed;
//! - `test_new_tools`: one task for each new essential tool;
//! - `test_injection`: a hostile package description, skill, tool result and web page;
//! - `test_kit_leak`: `no_tool_returns_kit_text`, extended to package tools, Python, skills
//!   and artifacts;
//! - `drive`: the live evals' driver, which skips unless `data/evals/run.py` starts it.
