# How much harness should sit on top of the user's own agent?

27 December 2026. Read-only study of the working tree at `3aea8546` plus web sources. No model was called.

## 1. Answer

**Do a little, but do it where the host cannot.** Claude Code, Codex and OpenCode already supply the loop,
files, shell, web, subagents, memory, skills and tool discovery. What is left worth building is five things:

1. **Edits into the open editor**, staged so the person accepts them.
2. **Runs that answer with values**: which spec, which corner, how far off, which device.
3. **Numeric search over sizes.**
4. **Facts from the kit**: device limits and gm/Id tables.
5. **A verdict computed by the app**, from raw files, that the agent cannot write itself.

Everything else is a duplicate, a command-line verb, or a file in a skill.

| | Today | Proposed |
|---|---|---|
| Tools the model always sees | 68 | **14** (13 core, `gmid_point`) |
| Tools found on demand | 53 | **7** |
| Tokens of always-shown tool definitions | 17,800 | **about 5,000 to 6,000** (estimate) |
| Standing instructions | 5,235 characters | **at most 1,500**, the first 512 complete on their own |
| Method text | in the brief | one skill of 600 to 1,000 words, one layout guide, topology files |

**How sure is this?** The direction is well supported: extra harness parts mostly add cost and rarely
change success. The exact number is not: nothing I found separates 8 tools from 14 on a frontier model.

**The strongest reason to build less.** On Analog Design Bench, stock Claude Code with Opus 5.5 passes
97.3 % of 150 two-hour transistor-level attempts, and Codex with GPT-6 Astra 98.7 %, with only files, a
shell and ngspice ([paper, v2 of 17 December 2026](https://arxiv.org/html/2609.33356v2)). For sizing with
such a model, domain tools can no longer buy much pass rate. They can buy time, cost, weaker models,
work inside the real editor, and trust in the result.

**The strongest reason not to build nothing.** In the same study 23 of 27 configurations stay below 88 %.
In layout, stock agents mostly fail (section 4). And agents keep reporting passes that a separate check
refuses.

Evidence marks: **[M]** measured, **[V]** a vendor's report about its own product, **[R]** reasoning only.
"Own" means this repository's 93 recorded trials (Sonnet 5.5, small OTA tasks, no kit, no gate, no layout).

## 2. What "does a little" means, part by part

| Part | A little means | Best evidence | Grade | Survives on stronger models? |
|---|---|---|---|---|
| Tool count | One tool per question or action. No tool the host already has | [HarnessTax](https://arxiv.org/html/2612.05657v1), 3 Dec 2026, 8 models, 3 harnesses, 4 benchmarks: cost differs detectably in 51 of 72 comparisons, success in 2 of 72 and in none after correction. Four-tool Pi is on the best cost-success line on every benchmark | M | Yes for cost. No accuracy effect to lose |
| Tool grain | Neither one tool per field nor one tool for everything | [MCP-GRANITE](https://arxiv.org/html/2609.24161v1), Sep 2026: 4 tools beat 8 to 10 fine ones by 16.4 % and one single tool by 33.6 %. Models up to 20.9B only | M, weak models | Unknown |
| Tool descriptions | Say what it does and what it returns. Do not polish | HarnessTax: cutting 492 tokens of descriptions changed cost by +2 % and nothing else | M | Yes |
| Hidden tools | Leave discovery to the host | Vendor numbers: Opus 4 from 49 to 74 %, Opus 4.5 from 79.5 to 88.1 % with tool search ([Anthropic, Nov 2025](https://www.anthropic.com/engineering/advanced-tool-use)) | V, old | The gain shrank from 25 to 9 points in one generation |
| Code calling tools | Let the host do it. Return JSON that a script can use | Section 3 | mixed | Yes for loops over many items |
| Planning, to-do list | None | [Component study](https://arxiv.org/html/2609.20804v1), Sep 2026: planning raises success of a 30B model, and for stronger ones only lowers cost. Amp and Claude Code removed theirs | M + V | No |
| Subagents | None of ours | HarnessTax: 3.0x cost on Terminal-Bench 2 and 14.2x on TB-Science in Codex, no detectable gain | M | No gain found on frontier models |
| Verifier | One, at the end, computed by code, returning values | Section 5 | M | Yes |
| Reviews at every step | None | Support-desk toy benchmark: a reviewer of every call cost 89 % more, no accuracy ([Anthropic, 8 Dec 2026](https://claude.dev/blog/unhobbling-agent-harnesses/)) | V | No |
| Standing instructions | Facts and limits of this app, not method | Claude Code removed over 80 % of its prompt for Opus 5 and Fable 5 with "no measurable loss" ([24 Jul 2026](https://claude.com/blog/the-new-rules-of-context-engineering-for-claude-5-generation-models)). Repository context files: no general gain, over 20 % more cost ([2602.11988](https://arxiv.org/abs/2602.11988)) | V + M | Yes |
| Skills | Two or three, short, only what the model lacks | [SkillsBench](https://arxiv.org/html/2602.12670v3), 2026: +16.2 points on average, +4.5 in software and +41.9 in manufacturing. Compact ones +17.1, exhaustive ones -2.9 | M | Gain with Opus 4.6 (+13.9) below Opus 4.5 (+23.3) |
| Compaction | The host's | HarnessTax: compacting earlier cost 1.47 to 1.70x and lowered success | M | Yes |

## 3. Comparisons that matter, and where they disagree

**Minimal against rich**

| Source | Setup | Result |
|---|---|---|
| [HarnessTax](https://arxiv.org/html/2612.05657v1), Dec 2026 | Claude Code, Codex, Pi; Fable 5, Opus 5.5 and 4.8, Sonnet 4.6, Haiku 4.5, GPT-5.6 Sol and Luna, Kimi K3 | Median extra cost 1.33x, up to 5.1x, at similar success. On short tasks Claude Code sends 33.5K tokens first, 24.4K of them for 18 tools it never calls |
| Same, inside Codex | Its tool set replaced by four tools | Cheaper in 10 of 12 comparisons, no detectable success change. One variant was 7.6 % lower, inside the noise |
| [Freehand](https://arxiv.org/html/2612.02442v1), Dec 2026 | One shell tool, about 200 words | +5.1 points and 49 % cheaper over 11 frontier settings. **Lost** by 5.1 to 6.7 points on three smaller models, Sonnet 5.5 among them (34.9 against 41.6 %) |
| [Component study](https://arxiv.org/html/2609.20804v1), Sep 2026 | Same loop, shell only against full tools | Nemotron 550B: +3.6 and +5.6 %, 53 and 30 % cheaper. 30B: 15.0 and 10.1 % worse. Mistral Medium 3.5: 23.2 % worse on code repair, 6.7 % better in the terminal |
| [Shandong study](https://arxiv.org/abs/2610.04433), Oct 2026, read through [VentureBeat](https://venturebeat.com/orchestration/a-coding-agents-harness-can-triple-its-cost-without-making-it-more-accurate-study-finds) | 492 SWE-bench tasks, open models | Claude Code and mini-SWE-agent within 2 points |
| [SHarP](https://arxiv.org/html/2610.04178v1), Oct 2026, Qwen 122B | Parts removed one by one | 24 of 27 parts gone: 29.4 to 35.0 %. All 27 gone: 14.4 % |
| [Schmid](https://thenewstack.io/bash-only-agent-harness/), Dec 2026, Gemini 4 | 16 tools and 12,400 tokens against one shell tool and 574 | Scores 69.4 to 74.9 %, one run per task. Shell only was the **most** expensive until a media viewer was added |

Freehand and HarnessTax conflict. Freehand finds the minimal harness better, HarnessTax finds it only
cheaper. HarnessTax has more models, corrects for many comparisons and does not sell a harness, so I weigh
it more. Both agree that the rich one is not better on frontier models.

**Tool calls against command line**

| Source | Result |
|---|---|
| [Scale](https://labs.scale.com/blog/mcp-vs-cli), Jul 2026, 50 tasks, 113 and 140 tools, same operations in both | Opus 4.6 differs by task type. Opus 4.8 and GPT-5.5: no real difference in success. In Claude Code, Opus 4.8 was **cheaper with MCP** ($18.9 against $25.1 a solved task); GPT-5.5 the reverse. Given both, models hardly touched the command line |
| [Restricting to `execute_code`](https://arxiv.org/html/2607.10569v1), Jul 2026, Sonnet 4.6 and GPT-5.5 | Pass rates tied. Cost ratios 0.75, 0.93, 1.14, 0.80 depending on task and agent |
| [Arize](https://arize.com/blog/mcp-vs-cli-skills-for-agents-what-our-eval-found-and-which-you-should-use.md), May 2026, Opus 4.6, 500 runs | Correctness 0.83 to 0.85 in all arms, best with no skill at all. MCP cost over 6x on open analysis |

**Code mode.** On a small-model benchmark ([27 Nov 2026](https://towardsdatascience.com/code-mode-vs-tool-calling-benchmarks-find-a-16-tool-crossover/))
plain calls were cheaper and more reliable below about 16 tools, tool search paid from 7 to 17, and code won
from 3.7x to 120x when one step repeats over many items. OpenCode makes it the default for MCP servers and
reports 15 % fewer steps and 18 % fewer tokens at equal pass rate
([second-hand, 23 Dec](https://alphasignal.ai/news/opencode-s-code-mode-cuts-ai-agent-steps-and-tokens-by-18)).
Codex documents it as off by default, though HarnessTax describes it as Codex's native mode. **For us:** do
not build a script bridge. Corners and sweeps are the repeated step here, and `sim_run` already batches them.

**What vendors removed, and why**

- Claude Code: over 80 % of the prompt, examples in tool texts, repeated rules, the to-do tool ("limiting"
  as models improved), its code index ([Apr 2026](https://claude.com/blog/seeing-like-an-agent)).
- Anthropic's app builder: context resets, sprints, then per-sprint review. Kept one final evaluator, worth
  it only beyond what the model does alone ([Mar 2026](https://www.anthropic.com/engineering/harness-design-long-running-apps)).
- Amp: the to-do list, "no longer needed" with Opus 4.5 ([Jan 2026](https://ampcode.com/news/todos-are-done)).
- GitHub Copilot: 40 built-in tools to 13, 2 to 5 points better with GPT-5 and Sonnet 4.5
  ([2025 models](https://github.blog/ai-and-ml/github-copilot/how-were-making-github-copilot-smarter-with-fewer-tools/)).
  Its command line now loads everything below [about 30 tools](https://docs.github.com/en/copilot/concepts/agents/copilot-cli/tool-search).
- **ltspice-mcp, the closest project to ours: 31 tools in April, 49 in June, 8 since September 2026**: run,
  jobs, analyse, inspect, edit, verify, plot, run code ([changelog](https://github.com/cognitohazard/ltspice-mcp/blob/master/CHANGELOG.md)).
  It says itself that the effect was not measured.

## 4. Harnesses for circuits and simulation

| Study | What it had | What helped | What did not |
|---|---|---|---|
| [Analog Design Bench v2](https://arxiv.org/html/2609.33356v2), Sep to Dec 2026, 50 tasks, 4,050 runs | Stock agents, ngspice, SKY130 | The matching unsized topology: +18.0 points for DeepSeek V4 Pro, +0.7 for GPT-5.6 Sol. More time: +14 to 20 | General and distilled guides: -6.7 to +3.3. Harness: 56 to 72 % at two hours, 80 to 86 % at six (one run each) |
| [Simulation agents beyond a generic harness](https://arxiv.org/html/2609.03718v1), Sep 2026, OpenFOAM and others, Opus 4.6 | Stock agents against specialised multi-agent systems | Solver tutorials: 80.9 to 96.4 %. Repeated runs: 71.8 to 96.4 % | Scripted reflection: 96.4 to 96.4 %. Role teams: 88.2 %, on older models. Single runs |
| [Run, read back, refine](https://arxiv.org/html/2611.19056v2), Nov 2026, 449 EDA scripting tasks, five runs | **Four MCP tools on an unmodified agent**: two searches, one doc lookup, one run | 19.7 to 76.5 %. Full read-back 76.5 against 71.9 for pass/fail alone | Pass/fail alone: +3.1 over nothing, and 22 runs a task instead of 10. Errors without a line number led to blind rewriting |
| [CRAFT](https://arxiv.org/abs/2611.25908), Nov 2026, Opus 5.5, 28 nm | One JSON client over device tables and a fast solver, plus a manual | 10 of 10 against 6 of 10 with HSPICE, 2.0x faster | Nothing separated: speed, tables and analysis came together. My Fisher p is 0.09 |
| [CASCoDe](https://arxiv.org/html/2611.11710v1), Nov 2026, 5 circuits | Structured layout actions and search | Without the actions, 15 to 51 % less merit and DRC errors on two circuits | Tree search mostly saved cost |
| [AnalogLayoutWorld](https://arxiv.org/html/2611.16991v1), Nov 2026, 40 layouts | Stock agents, no typed tools given | GPT-6 Astra in Codex: 70.8 % accepted, against 72.5 % for the authors' own specialised system | Most others: 0 to 35 % |
| [BeyondDRC](https://arxiv.org/html/2612.35410v1), 21 Dec 2026, 30 circuits, Claude Code for all models | Hidden stress tests | A short layout handbook: via losses 93.8 to 37.5 %, losses on the other four tests 31.3 to 6.3 %; overall win rate +16.3 points (p = 0.016, 8 circuits) | Pictures: no change. Slow checks in the loop: over 60 minutes a call on eight circuits |
| [AnalogTriage](https://arxiv.org/html/2612.23942v2), Dec 2026 | Numeric repair, verified by the official checker | 18 to 38 of 60 passes, with no model tokens for the numeric repair but 16,769 checker calls instead of 86 | Using a stand-in objective: only 21 |
| [RTL to GDS](https://arxiv.org/html/2607.17528v3), Jul 2026, one design, one run each | Shell, shell and skills, typed gateway | Typed gateway: 8 of 8 finished; plain Claude Code 3 of 8 | Skills made it worse on average (2 of 8). The gateway is the authors' own |
| [Vibe tapeout](https://arxiv.org/html/2610.15240v2), Oct to Nov 2026 | General agents with thin shell wrappers | Text summaries from every tool: "the single largest impact". Post-extraction signoff reached | Self-checking: repeated false passes. Agents did not know when to stop |

**One pattern explains most rows.** Text about general method does not help. Text about something the agent
is *not measured on or cannot guess* does: solver idioms, layout reliability, the right topology. And an
answer that says what is wrong beats one that says only that something is.

Commercial tools: Siemens exposes its suite through one MCP server used from Claude Code
([Jul 2026](https://blogs.sw.siemens.com/cicv/2026/07/29/self-verifying-eda-ai-agents/)). Its speed-up
figures have no published method. I found nothing independent on Cadence or Synopsys.

## 5. What keeps paying, what decays

| Part | Verdict | For | Against |
|---|---|---|---|
| Verification separate from the agent | **Keeps** | False passes on Sonnet 5.5, GPT-6 and Gemini 4 runs in the tapeout study. 94.5 % of agent layouts that passed the usual checks still lost to the human one on a stress test | It only sees what it checks. Reviews in the middle cost money for nothing |
| Rich, fast observation | **Keeps** | The read-back study above, on every tool chain; CRAFT | Only one of them varied observation alone, on one mid-tier model |
| Errors that say what is allowed | **Probably keeps** | [Structured feedback](https://arxiv.org/abs/2607.14167): 14 to 36 of 50, nearly all from listing the allowed values; JSON or prose made no difference. [Type errors](https://arxiv.org/abs/2606.01522): more detail repairs more | The first is on 8B and 14B models. Better reasoning removes many such errors: 36 to 16 % for GPT-5.4 in Scale's data |
| Numeric search | **Keeps** | AnalogTriage; own trials | Models could write their own optimiser in the shell. Nobody compared |
| Kit and tool facts | **Keeps** while the kit is not in the training data | Tutorials, SkillsBench by domain | No gain where the model already knew |
| Staged, reversible edits | **Keeps for the person, not for the score** | [88,787 Claude Code tasks](https://arxiv.org/abs/2612.36092): of typed refusals 64 % redirect the work, 5 % mention danger | Not a safety net: refusals were 3.5 % of edits. No study shows a better pass rate |
| Best design kept | **Small** | Runs do pass and then regress | 15 of 990 audited runs |
| Memory of what was measured | **Unproven** | [One testbench study](https://arxiv.org/abs/2612.14480): 78 to 86 % | Distilled experience scored -6.7 to +3.3 in Analog Design Bench |
| Method text, plans, roles, reflection, step-by-step rules | **Decays** | | Sections 2 to 4 |
| Tool discovery, compaction, to-do | **Gone: the host's job** | | |

## 6. What changes because the host owns the loop

Checked in the vendors' documentation today, or read in our code.

1. **Discovery is duplicated.** Claude Code defers MCP tools by default and loads names and server
   instructions only ([docs](https://code.claude.com/docs/en/mcp)). Codex has tool search. OpenCode puts MCP
   tools behind Code Mode ([docs](https://opencode.ai/docs/mcp-servers/)). Our `tools.call` layer would be a
   second, worse one. Mark four or five tools `anthropic/alwaysLoad`: read, stage, run, results, gate.
2. **The brief will be cut.** Claude Code shows the first 4,096 characters of server instructions (2,048
   before version 2.1.296). Ours has 5,235, so Design flow, Honesty and Rules would disappear. Codex asks that the
   [first 512 characters](https://developers.openai.com/codex/mcp) stand alone.
3. **A gate verdict can be forged.** `gate_state.zig` appends plain rows to
   `.schemify/tools/flow/gates.records`, and I found no signature there. An agent with its own Write tool can
   add a green row. The design memory already signs its records with a key outside the project: do the same
   for verdicts, or recompute on every read. **This matters more than any tool count.**
4. **Staging can be bypassed.** The host can edit a `.shcomp` directly. Treat a change on disk as a proposal
   to review, and ship a hook that points the agent to `netlist_stage`. Plugins can carry
   [hooks](https://code.claude.com/docs/en/hooks) in Claude Code and in Codex.
5. **Kit secrecy moves.** Our tools hide kit text, the host's Read does not. It now takes deny rules or a
   sandbox in the host, and the app should say so when a kit is marked confidential. The same holds for our
   refusal of web access in private projects.
6. **"Done" becomes a Stop hook** that runs `gate_check` where the person opened a design block. Claude Code
   and Codex have one. For OpenCode I only saw an idle event.
7. **Two traps other people hit** ([ltspice-mcp 0.8](https://github.com/cognitohazard/ltspice-mcp/blob/master/CHANGELOG.md)):
   Claude Code dropped a tool whose schema had a top-level `allOf`, and showed only the text part of a failed
   call, so hints kept in the structured part were lost. Merged tools need flat schemas and hints in the text.

## 7. The tools, by family

All 121 rows of `tools.records`, each once (checked by script): 14 kept, 63 merged, 30 dropped, 13 left to the
command line or store, 1 left to the person. 28 of the 30 dropped repeat something the host has.

**Discovery**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `commands.search`, `commands.describe`, `tools.list`, `tools.call` | DROP | The hosts do this: ToolSearch in Claude Code, tool_search in Codex, Code Mode search in OpenCode. They return full schemas, which our dispatcher did not (first use failed 14 of 18 times). | vendor docs + own measurement |
| `commands.run` | KEEP, on demand (`command_run`) | The one general door to the editor commands. Give it a `query` so it also searches them. | reasoning |

**Reading the design**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `netlist.read` | KEEP, always | 229 calls in 85 of 93 trials, 0 errors. Print evaluated widths beside expressions and add roles. | measured (own) |
| `doc.find`, `elab.nets`, `doc.tree`, `doc.list`, `expr.eval` | MERGE into `netlist_read` | Same question at another scope: a cell, one object, one net, the hierarchy, the list. 4 calls together in 93 trials, 2 of them errors. | own usage + reasoning |
| `doc.read` | DROP | The host reads files. Kit text is then no longer hidden by us, see section 6. | reasoning |
| `doc.diff`, `netlist.emit` | LEAVE TO THE CLI | `schemify diff` and `schemify netlist` exist; the host has a shell. `netlist` is a dev-build verb today: ship it in release. | reasoning |

**Editing**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `netlist.stage` | KEEP, always | 143 calls, 0 errors. Unaided compound netlist edits fall from 80 % at 3 steps to 26 % at 15 in [NetlistBench](https://arxiv.org/html/2608.12197) (Sonnet 4.6); the answer must show the resulting lines. | measured (own); outside measurement is single-shot, no thinking |
| `edit.stage` | KEEP, always | Specs, corners, parameters and Verilog-A bodies. The only edit path into an open, unsaved document. | reasoning |
| `best.restore` | MERGE into `edit_stage` (`restore`) | Pass-then-regress is real but rare: 15 of 990 audited runs in Analog Design Bench. Cheap insurance, not a tool. | measured (outside) |
| `edit.show`, `select.get` | MERGE into `editor_state` | What the person sees, selected and has not accepted. No host can know it. | reasoning |
| `select.set` | MERGE into `editor_show` | An action for the person, not evidence for the model. | reasoning |
| `topology.search` | DROP: ship as files in the skill | A matched unsized topology is the only supplied knowledge that clearly helped sizing (+18 points on a mid model, +0.7 on a strong one). The host searches files well. | measured (outside), upper bound |
| `topology.stage` | MERGE into `netlist_stage` (`from`) | Staging a library cell is a netlist edit with a source. | reasoning |

**Elaboration**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `check` | MERGE into the answers of every stage and run; CLI keeps `check` | 1 call in 93 trials: the model simulates instead. Errors must arrive unasked, with line and allowed values. | own usage; outside measurement on feedback content |

**Netlist exchange**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `netlist.script`, `netlist.dialects`, `netlist.translate`, `netlist.to_script` | LEAVE TO THE CLI | Batch conversion, 0 calls. `schemify netlist --dialect --python` covers two of the four; two need a verb. | reasoning |
| `netlist.import` | KEEP, on demand (`netlist_import`) | Writes several staged cells at once, so it needs the editor. | reasoning |
| `netlist.draw` | MERGE into `netlist_stage` answer and `netlist_import` | Which hints held is an answer, not a separate step. A picture alone did not improve layouts in BeyondDRC. | measured (outside, layout), else reasoning |

**Simulation**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `sim.run` | KEEP, always | 325 calls in 87 of 93 trials, 0 errors. Running and repairing took OpenFOAM tasks from 71.8 to 96.4 %; a sandbox added 7.9 points in EDA scripting. | measured (own + outside) |
| `sim.sweep`, `sim.mc`, `sim.stability` | MERGE into `sim_run` | One executor, one more argument. ltspice-mcp made the same merge. All 5 `sim.mc` errors were the busy refusal, not the tool. | own measurement + one project |
| `sim.optimize` | KEEP, always (`sim_search`) | 12/12 against 9/12, and used in 12 of 12 trials once the run answer pointed at it. A verified numeric repair path raised passes from 18 to 38 of 60 elsewhere. | measured (own, p = 0.22; outside, p < 0.001 but unpaired) |
| `sim.sensitivity` | MERGE into `sim_search` (`goal: slopes`) | Same `vary` grammar, no staging. | reasoning |
| `sim.cancel` | DROP | Also stops the person's own run. `job {cancel}` stops one. | read in the code |
| `results.read` | KEEP, always | Which spec fails, where, by how much. | measured (own usage) |
| `results.list`, `sim.log` | MERGE into `results_read` | Same object. The error lines belong in the failed run's answer. | reasoning |
| `sim.active`, `sim.list` | MERGE into the run's error and `editor_state` | 1 call in 93 trials. Say it when a bench needs something this simulator lacks. | own usage |

**Waveforms**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `waves.op` | KEEP, always (`device_op`) | Bias, region, headroom. CRAFT: 10/10 against 6/10 and 2x faster with fast device and operating-point answers. | measured (outside, p = 0.09, bundled) |
| `waves.noise` | MERGE into `device_op` | Ranked per device, like the rest of that answer. | reasoning |
| `waves.measure` | KEEP, always | Named numbers instead of samples. | weak: one 2025 study; own usage 3 calls |
| `waves.read`, `waves.list` | MERGE into `waves_measure` | Return samples to a file the host can script over; an unknown vector's error lists the names. | reasoning |
| `waves.show`, `waves.image` | MERGE into `editor_show` | For the person. The host can plot a file itself. | reasoning |

**Layout**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `layout.drc`, `layout.lvs`, `layout.pex`, `layout.erc` | MERGE into `layout_check`, always | One block, one GDS, one report shape. Agents report passes that separate checks refuse. | need: measured (outside); merge: reasoning |
| `layout.report`, `layout.read`, `layout.tools` | MERGE into `layout_check` | Witnesses belong in the answer: a bare verdict added 3.1 points and cost more calls than full read-back in EDA scripting. | measured (outside) |
| `layout.open`, `layout.image` | MERGE into `editor_show` | For the person. Visual feedback alone left stress-test losses unchanged. | measured (outside) |

**Kits**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `pdk.devices` | KEEP, always | Facts the model cannot know, and the host must not read from kit files. | reasoning + SkillsBench by analogy |
| `pdk.list`, `pdk.info` | MERGE into `pdk_devices` | No library named: answer the kits, corners and decks. | reasoning |

**Packages**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `store.install` | KEEP, on demand | Asks the person; the "not installed" error names the package. | reasoning |
| `store.list`, `store.info`, `store.update`, `store.remove`, `store.outdated`, `packages.list`, `packages.enable` | LEAVE TO THE CLI and the store window | 0 successful uses in 93 trials. The person's job. | own usage |

**Editor window**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `ui.state` | MERGE into `editor_state` | See `select.get`. | reasoning |
| `ui.screenshot`, `doc.image` | MERGE into `editor_show` | Rare; pictures are for the person. | reasoning |

**Settings**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `settings.list`, `settings.set`, `keymap.list`, `config.read`, `config.stage` | DROP | init.lua is a file the host edits; the app already checks and shows a config change. `command_run` covers the rest. | reasoning |

**Files, Python, web**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `file.list`, `file.search`, `file.stage` | DROP | Native in every host. | vendor docs |
| `project.info` | MERGE into `editor_state` | One line of kit, trust and privacy. | reasoning |
| `python.run`, `python.env` | DROP | The host has a shell. Our sandbox goes with it. | reasoning |
| `web.fetch`, `web.search` | DROP | Native. Our refusal in private and NDA projects goes with it, see section 6. | vendor docs |

**Flow and gates**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `gate.check` | KEEP, always | A verdict computed apart from the agent is what the layout and tapeout studies ask for. Must return values and margins, not only red or green. | measured (outside); never tested live here |
| `gate.status`, `gate.done`, `recompute.bench`, `recompute.yield`, `recompute.center`, `recompute.equivalence`, `recompute.assertions`, `recompute.sndr`, `recompute.em`, `recompute.freeze`, `recompute.burndown`, `recompute.widths`, `recompute.lookups`, `recompute.labels`, `recompute.drc`, `recompute.lvs`, `recompute.coupling` | MERGE into `gate_check` (`only`; no gate named: status) | `gate.check` already returns every recompute. "Done" becomes a Stop hook where the host has one. | read in the code |
| `gate.infeasible` | KEEP, on demand | Stops a false "impossible". 20 of 27 calls failed on arguments, a fault of our dispatcher. | measured (own) |
| `gate.add_block` | LEAVE TO THE PERSON (a button) | It only asks them. | reasoning |
| `todo.write` | DROP | 1 call in 93 trials. Amp removed its list, Claude Code replaced its own. | own usage + vendor reports |
| `task.status`, `task.list`, `task.cancel` | MERGE into `job`, always | Long runs outlive one call. One tool: wait, cancel, list. | reasoning; same shape in ltspice-mcp |
| `memory.read`, `memory.write` | DROP | Hosts keep memory and project files themselves. | vendor docs |
| `experience.ask`, `experience.note`, `experience.map` | MERGE into one on-demand `design_memory` | The only memory a host cannot have: what this circuit measured. Benefit unproven here; written-up experience moved analog pass rates by -6.7 to +3.3 points. | outside evidence mixed |
| `artifact.read`, `skill.read` | DROP | Hosts read files and skills. Write large output to a project file and return its path. | vendor docs |

**Subagents**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `subagent.spawn`, `subagent.status`, `subagent.send`, `subagent.cancel`, `subagent.read`, `subagent.adopt` | DROP | 0 calls here. In Codex, turning subagents on cost 3.0x to 14.2x with no detectable gain. | measured (outside, coding) |

**Package tools**

| Tools | Decision | Why | Evidence |
|---|---|---|---|
| `gmid.point` | KEEP, always | Table lookup is what CRAFT's agent worked from | measured (outside, bundled) |
| `gmid.characterize` | KEEP, on demand | A long job, named by the error "no table for this device" | reasoning |
| `gmid.lookup` `idw.lookup` `gmw.lookup` `gmid.size` | DROP | Their author marks them deprecated | read in the code |
| `sprack.script` | DROP | The host has a shell | reasoning |
| The nine private providers | No change | Never shown to a model | - |

**What the 21 look like**

- **Always (14):** `netlist_read` `netlist_stage` `edit_stage` `sim_run` `sim_search` `job` `results_read`
  `device_op` `waves_measure` `pdk_devices` `gmid_point` `layout_check` `gate_check` `editor_state`
- **On demand (7):** `editor_show` `netlist_import` `command_run` `gate_infeasible` `design_memory`
  `store_install` `gmid_characterize`

A project without layout can leave out `layout_check`, and one without a gm/Id table `gmid_point`: then 12.

**Why 14 and not 4 or 40.** The numbers in use are 4 (Pi, the EDA scripting agent), 8 (ltspice-mcp), 13
(Copilot) and about 20 (Claude Code). Plain calls stay cheap below roughly 16, and Copilot starts hiding at
30. I stop at 14 because merging further puts two questions behind one argument list, and that is where
arguments go wrong. That last step is judgement.

**Token estimate.** Fourteen existing rows close to this set come to about 4,800 tokens with the plan's 0.411
tokens a byte. The merges add arguments.

## 8. Instructions

- **Server instructions, at most 1,500 characters.** First 512: what this server is, that edits are staged for
  the person, that a pass is only what `gate_check` or `results_read` says, that unmeasured is not passed.
  Then: read circuits as netlists; never read kit files; stage and run in one step; when a run misses, use
  `sim_search`. That last pointer took the search from 0 of 12 to 12 of 12 uses in our own test.
- **One skill for sizing and verification, 600 to 1,000 words.** Expect little from it on pass rate. In Analog
  Design Bench a 5,716-word playbook ended at 53.3 %, a 1,042-word one at 62.0 %, no skill at 60.0 %.
- **One layout guide.** The best supported text of all, so grow it rather than cut it: redundant vias, current
  limits, guard rings, well ties, common centroid, dummies, shielding. It covers what DRC and LVS do not test.
- **The 12 topologies and 7 benches as files** beside the skill.
- **Leave out:** diagrams, team, research, "check your work", tool lists.

## 9. Where I disagree with our earlier research

| Earlier | Now |
|---|---|
| 41 always-shown tools (our register then), or 51 then 31 | 14. Those counts assumed our loop and our dispatcher |
| "No evidence here for permanently deleting a core implementation" | Still true of the engine code. Not of the model-facing rows: 28 repeat the host |
| Repair the deferred list with argument names (E2) | Not needed: hosts return full schemas on discovery |
| "Do not cut tools to save money", $0.002 a step | Right for our own cached prefix. In Claude Code unused definitions were 31 % of cost on short tasks, though little on long ones |
| Freehand as the main outside evidence | One team, its own harness. HarnessTax does not reproduce the gain in success |
| Analog Design Bench: +18.7, guides -6.0 to +3.3 | Version 2 says +18.0 and -6.7 to +3.3 |
| Best-design checkpoint justified by regressions | They are 1.5 % of audited runs there |
| Verdicts app-owned, therefore safe | Only while the app owned the file tools (section 6, point 3) |

Confirmed when I re-read the sources: CASCoDe's 15 to 51 %, CRAFT's 10 against 6, SHarP's 24 of 27, the
evolved system prompt that cost 2.3 points while tools and memory gained
([AHE](https://arxiv.org/abs/2604.25850)), and the size search as the best own result.

## 10. Where the evidence is weak

- **No study tests tool count for schematic editing** in any host, or our tools in any host at all.
- Our 93 trials are one mid-tier model on small ideal circuits. Gates, kits, gm/Id, layout and memory were
  never used live. "0 calls" there is weak evidence.
- Almost everything is a preprint or a vendor post. Several compare the authors' own system.
- No result here is on Opus 5.6. The newest measured are Opus 5.5, GPT-6 Astra and Gemini 4.
- "No detectable difference" is not "equal". HarnessTax rules out an average loss above 5 %, not a loss on one
  kind of task.
- **Evidence for more structure exists**, all from EDA: CASCoDe, the typed RTL-to-GDS gateway, AnalogTriage.
  All three are small or single-run and built by their authors. If one of them is right for us, it is in
  layout, so test there first.
- Weaker models may need more. Freehand's three smaller models and the 30B model lost with one shell tool.
  Four-tool Pi did not lose on success with Sonnet 4.6 or Haiku 4.5, but those two solved almost nothing on
  the hard benchmark.

**The test that would settle it.** Same host and model, three arms: (a) shell, the `schemify` command line and
the skill; (b) the 14 tools; (c) today's 68 through the host's own tool search. Eight hard tasks, two of them
layout, three seeds, on Opus 5.6 and Sonnet 5.5. Compare verified passes, false pass claims, time and cost. If
(a) ties (b) on sizing, keep only the tools that need the open editor and the gate.

## 11. Order of work

1. Sign or recompute gate verdicts.
2. Serve the tools over MCP without the 28 duplicates. No merging needed, no risk of new argument errors.
3. Write the 1,500-character instructions. Ship `run`, `netlist` and `tree` in release builds: they are
   dev-only verbs today.
4. Merge one family at a time, reads first, with flat schemas. Keep old names callable for scripts.
5. Run the three-arm test before merging layout and gates.

## Sources not opened in full

Abstract only: 2602.11988, 2606.01522, 2607.14167, 2612.14480, 2612.36092. Through an article: the Shandong study, Philipp
Schmid's talk, OpenCode's design note. Seen only in earlier repository research: AutoSizer, AnalogScout, OPERA,
LAMP, AgenticSizing, Vercel. I read the relevant sections of the others, not every appendix.
