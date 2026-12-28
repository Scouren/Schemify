# Driving the user's own Claude Code, Codex and OpenCode from a native app

Research date: 2026-12-27. Every web page was fetched that day unless another date is given.
Versions on this machine: Claude Code 2.1.332, Codex CLI 0.172.0, Node 24.22.3; OpenCode is not installed.
Latest releases: Claude Code 2.1.358 (2026-12-24), Codex 0.180.0 (2026-12-23), OpenCode 2.6.7 (2026-12-22).

How each claim is marked:

- **[ran]** I ran it here. The probes used empty throwaway config folders and sent no prompt.
- **[doc]** vendor documentation or terms. **[src]** source code. **[issue]** a tracker issue.
- **[mine]** my reading or inference.

## 0. Short answer

1. **Protocol.** No single protocol covers all three well enough for an app that must supply the tools, replace the
   instructions and switch off shell and file editing. ACP covers the chat stream well. It has no standard way to turn
   off an agent's own tools, and its system prompt support differs per agent: replace or append on Claude, append only
   on Codex, none documented on OpenCode.
2. **Recommendation.** One tool server and one line-JSON child process layer, with three thin drivers: Claude Code's
   stream-json, Codex app-server, and an ACP v1 client for OpenCode (which speaks ACP itself). None of these needs Node.
3. **Terms come before code.** Claude Code: settled. Its text reads both ways (3.2), so the owner asked Anthropic, who
   said this use is fine (December 2026). Codex: open. OpenAI's app-server page says: "App-server authentication has
   never been permitted for commercial or hosted services."

## 1. Surfaces per CLI

### 1.1 What exists and what the vendor calls stable

| CLI | Surface | Vendor's stability words |
| --- | --- | --- |
| Claude Code | `claude -p` with stream-json in and out | Documented. "To drive the same agent loop from a language other than Python or TypeScript, run the CLI as a subprocess" ([SDK overview](https://code.claude.com/docs/en/agent-sdk/overview)) [doc] |
| Claude Code | Control messages on that same pipe (permissions, interrupt, model change, host-served MCP) | The docs mention "a client that drives the CLI's control protocol directly" ([TypeScript reference](https://code.claude.com/docs/en/agent-sdk/typescript)), but I found no wire specification. The reference is the MIT-licensed [Python SDK source](https://github.com/anthropics/claude-agent-sdk-python) [doc][src] |
| Claude Code | Agent SDK (TypeScript, Python) | Supported, but it needs one of those runtimes [doc] |
| Codex | `codex app-server` (JSON-RPC over stdio) | Two official pages disagree in tone. "Use it when you want a deep integration inside your own product" ([app-server](https://learn.chatgpt.com/docs/app-server)); "experimental and isn't supported for production workloads" ([MCP server removal](https://learn.chatgpt.com/docs/mcp-server)). `codex --help` here also prints `[experimental]` [doc][ran] |
| Codex | `codex mcp-server` | Removed from current releases, same page. Version 0.172.0 no longer lists it [doc][ran] |
| Codex | `codex exec --json`, Codex SDK | For jobs and CI. OpenAI points custom clients with approvals to app-server ([SDK page](https://learn.chatgpt.com/docs/codex-sdk)) [doc] |
| OpenCode | `opencode acp` | Built in, ACP v1 over stdio, no adapter ([ACP page](https://opencode.ai/docs/cli/acp/)) [doc] |
| OpenCode | `opencode serve` (HTTP and events) and JS clients | Documented [API](https://opencode.ai/docs/build/api). It had a breaking V1 to V2 change [doc] |

App-server has its own stable subset: experimental fields are refused unless the client opts in. Verified here:
`thread/start` accepted `baseInstructions`, `developerInstructions` and `config` without the opt-in, and refused
`dynamicTools` with "requires experimentalApi capability" [ran].

### 1.2 Capability table (native surface)

| Need | Claude Code stream-json | Codex app-server | OpenCode over ACP |
| --- | --- | --- | --- |
| Streaming text | `--include-partial-messages` | `item/agentMessage/delta` | `session/update` |
| Tool-call events | `tool_use` / `tool_result` blocks | `item/started`, `item/completed`, `mcpToolCall` | `tool_call`, `tool_call_update` |
| Host answers permission prompts | `can_use_tool` control request, or the documented `--permission-prompt-tool` naming an MCP tool | `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`; MCP tool approvals arrive as `mcpServer/elicitation/request` | `session/request_permission` (once, always, reject) |
| Cancel | `interrupt` control request | `turn/interrupt` | `session/cancel` |
| Resume | `--resume <id>` from any directory | `thread/resume`, `thread/list` | `session/load`, `session/resume`, `session/list`; same project only |
| Image tool results | Yes: PNG, JPEG, GIF, WebP ([custom tools](https://code.claude.com/docs/en/agent-sdk/custom-tools)) | Yes, converted to model image input [src] | Reported fixed ([#32832](https://github.com/anomalyco/opencode/issues/32832), closed) [issue] |
| Model and effort | `--model`, `--effort`, and `set_model` while running | Per turn: `model`, `effort`; `model/list` | ACP config options `model` and `effort` |
| System prompt | Replace (`--system-prompt`) or append | Replace (`baseInstructions`) or add (`developerInstructions`) | Not in its ACP capability list. Use an agent's `system` field in config |
| Built-in tools off | `--tools ""` | `features.shell_tool=false`, `web_search="disabled"` and similar. I found no switch for `apply_patch` in 0.180.0: the model's metadata decides [src]. Use a read-only sandbox and decline file changes | Permission rules with `deny` per action |
| Sandbox | Bash only: macOS, Linux, WSL2, not native Windows. The docs say it "isn't a security boundary" ([sandboxing](https://code.claude.com/docs/en/sandboxing)) | OS sandbox on macOS, Linux, WSL2 and native Windows ([sandboxing](https://learn.chatgpt.com/docs/sandboxing)) | I found no built-in sandbox: "Shell has the host user's filesystem, process, and network authority" ([tools](https://opencode.ai/docs/tools)) |

**Verified on Claude Code 2.1.332 [ran].** With
`-p --input-format stream-json --output-format stream-json --verbose --tools= --strict-mcp-config --setting-sources= --permission-prompt-tool stdio --mcp-config '{"mcpServers":{"host":{"type":"sdk","name":"host"}}}'`,
Claude Code ran the MCP handshake over the same stdin and stdout, listed the tool the host served, and reported it
`connected` with transport `sdk`. `set_model` and `interrupt` were answered too. So on Claude the app can serve its tools
with no extra process, no port and no Node. `--permission-prompt-tool stdio` and `"type":"sdk"` are what the SDK sends;
neither appears in `--help`.

**A trap.** `--bare` "will become the default for `-p` in a future release", and bare mode never reads the claude.ai login
([headless](https://code.claude.com/docs/en/headless)) [doc]. A host that relies on the user's subscription must watch
for that change.

## 2. Is ACP the one protocol?

ACP v1 is stable and has filled out this year: resume (2026-04-22), client system prompts (2026-11-06), auth status
(2026-12-07), session options (2026-12-15). ACP v2 is in Preview since 2026-11-20 and is "not frozen"
([announcement](https://agentclientprotocol.com/announcements/acp-v2-preview)) [doc].

| | Claude | Codex | OpenCode |
| --- | --- | --- | --- |
| Who speaks ACP | [claude-agent-acp](https://github.com/agentclientprotocol/claude-agent-acp) 0.120.1 (2026-12-26) | [codex-acp](https://github.com/agentclientprotocol/codex-acp) 2.18.0 (2026-12-24) | OpenCode itself |
| Maintainers | The ACP organisation. Top committers include the lead maintainer from Zed; JetBrains features run through it. The registry also lists Anthropic as an author | Same organisation, JetBrains copyright. The registry also lists OpenAI | The OpenCode team |
| Runtime | Node 22+, or a standalone archive of 226 to 254 MB that includes its own Claude CLI. `CLAUDE_CODE_EXECUTABLE` selects the user's copy, 2.1.327 or newer | Node. The release has no binaries ([#746](https://github.com/agentclientprotocol/codex-acp/issues/746), open). `CODEX_PATH` selects the user's copy, 0.166.0 or newer | None |
| System prompt | Append or replace | Append only | Not advertised |
| Turning off built-in tools | Vendor field `_meta.claudeCode.options.tools` | `CODEX_CONFIG` environment JSON | OpenCode config |
| Rate limits | Vendor extension; the [quota RFD](https://agentclientprotocol.com/rfds/quotas-and-limits) is not in the stable method list | Same | Plain-text errors, per that RFD |
| Tools over the ACP pipe | Yes (draft) | Yes (draft; bridged through a loopback HTTP listener) | "doesn't support MCP over ACP" |
| Lost against native | Tool servers over the pipe rest on a draft; steering is v1 only | `baseInstructions`; config must go in at launch | Little |

**Verdict [mine].** ACP is good enough for an editor that hosts whole coding agents. This app wants the opposite: a model
loop with the coding agent's own tools removed. On exactly those points each agent needs its own handling, so "one
protocol" turns into one protocol plus three sets of exceptions plus Node for two of them.

## 3. Login and terms

### 3.1 How login works and how to detect state

| State | Claude Code | Codex | OpenCode |
| --- | --- | --- | --- |
| User logs in | `claude auth login` (browser) | `codex login` (browser), `--device-auth`, `--with-api-key` | `opencode auth login` |
| Not installed | not found on `PATH` | not found on `PATH` | not found on `PATH` |
| Not logged in | `claude auth status`: `"loggedIn": false`, exit 1 [ran] | `codex login status`: "Not logged in", exit 1 [ran]; `account/read` gives `account: null, requiresOpenaiAuth: true` [ran] | `auth_required` error on a prompt [doc] |
| Logged in | exit 0; JSON has `authMethod` and `subscriptionType` [ran] | exit 0, "Logged in using ChatGPT" [ran]; `account/read` gives type and plan | no status call found |
| Login lost mid-turn | error category `authentication_failed` | `codexErrorInfo: unauthorized` | `auth_required` |
| Rate limited | `rate_limit_event` with `status`, `resetsAt`, `utilization`; `api_retry` with `error: rate_limit` | `account/rateLimits/read` and `/updated` with `usedPercent` and `resetsAt`; `usageLimitExceeded` | provider error; `status` and `retryAfterMs` when the provider sent them |

A graphical app often does not inherit the shell's `PATH` on macOS. OpenCode's ACP page warns clients to use an absolute
path. Offer a "choose the program" setting.

### 3.2 Anthropic: what the text says

[Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance) (undated page, fetched 2026-12-27).

*Can customers offer Claude Code in their products?* In archive copies this section is absent on 2026-08-15 and present on 2026-08-31.

> "Unless we've mutually agreed otherwise, preinstalling or running Claude Code in your products or services (e.g. in
> hosted sandboxes or other agent infrastructure) requires agreeing to our Commercial Terms of Service and complying with
> the conditions below:"

> "The Claude Code binary must not be modified. Claude Code must be installed and run as published by Anthropic, and
> customers may not remove, disable, or restrict any authentication method built into it (including methods that permit
> signing in with a Claude account or the user's own API key)."

> "Customers may not pay for, resell, or intermediate Claude usage on their end users' behalf. Each end user must
> authenticate with their own Anthropic API key, Claude subscription plan credentials, or 3P inference provider
> credential [...]"

*Authentication and credential use*, same page:

> "Developers building products or services that interact with Claude's capabilities, including those using the Agent SDK,
> should use API key authentication [...] Anthropic does not permit third-party developers to offer Claude.ai login into
> their own applications, or to route requests through Free, Pro, Max, or Ultra plan credentials on behalf of their users.
> Moreover, developers may not collect, store, or intermediate Claude.ai credentials or session tokens — sign-in to a
> Claude account must complete through Anthropic's own flow."

> "Nor does it prevent an end user from signing in to the unmodified Claude Code binary with their own Claude
> subscription, including where a platform hosts Claude Code as described under *Can customers offer Claude Code in their
> products?* above."

[Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview):

> "Unless previously approved, Anthropic does not allow third party developers to offer claude.ai login or rate limits for
> their products, including agents built on the Claude Agent SDK."

[Support article](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan) (dated 2026-10-30):

> "when you're signed in with your Claude plan, the Claude Agent SDK and claude -p still draw from your subscription limits."

> "Update June 15, 2026: We've paused the previously-announced changes to Claude Agent SDK usage. For now, nothing has
> changed: Claude Agent SDK, claude -p, and third-party app usage still draw from your subscription limits."

[Consumer Terms](https://www.anthropic.com/legal/consumer-terms) (effective 2025-10-08) forbid:

> "Except when you are accessing our Services via an Anthropic API Key or where we otherwise explicitly permit it, to
> access the Services through automated or non-human means, whether through a bot, script, or otherwise."

**My reading, before Anthropic answered (section 0): ambiguous.**

- *For allowed:* the app runs the published binary, the user signed in through Anthropic's own flow, the app never sees a
  token, and usage is billed to the user. That matches the listed conditions.
- *Against:* "route requests through ... plan credentials on behalf of their users" can describe this app, the SDK page
  says "unless previously approved", and the docs call `claude -p` "the Agent SDK via the CLI".
- *Direction of travel:* the text has loosened. On 2026-04-01 the same page said using plan tokens "in any other product,
  tool, or service — including the Agent SDK — is not permitted" (archive copy). That sentence was gone by 2026-06-16.
- *Side effect:* the ban on restricting login methods suggests the app should not force API keys through `--bare` or hide
  the subscription login while running Claude Code.
- *Naming:* the SDK page forbids "Claude Code" as a product label and prefers "Claude Agent". The legal page allows saying
  in plain text that the product runs Claude Code.

How others read it:

- **JetBrains** (Nov 2026): "Claude Agent in Air's chat view requires a JetBrains AI subscription or an Anthropic API key."
  A Claude subscription works only in its terminal view ([post](https://blog.jetbrains.com/ai/2026/11/air-in-jetbrains-ides-ga/)).
  An adapter contributor wrote on 2026-04-08 that JetBrains "is not allowed to distribute Claude Code version that's
  logging in via Claude subscription" ([#517](https://github.com/agentclientprotocol/claude-agent-acp/issues/517)).
- **OpenCode** 2.2.3 (2026-10-30) runs the user's own `claude` with its own tools, almost the design considered here. A
  maintainer says: "We have internal communication with Anthropic where we received permission to do exactly what is in this
  PR" ([PR 58782](https://github.com/anomalyco/opencode/pull/58782)). That permission is private and does not extend to others.
- **Zed, Conductor and T3 Code** let users bring a Claude subscription. I found no public approval for them.

### 3.3 OpenAI: what the text says

[App-server, "Auth endpoints"](https://learn.chatgpt.com/docs/app-server). In archive copies the paragraph is absent on 2026-09-14 and present on 2026-09-29.

> "If you've built a local or open-source application using Codex app-server authentication, you can continue using it,
> though we recommend migrating to Sign in with ChatGPT [...] App-server authentication has never been permitted for
> commercial or hosted services. We launched Sign in with ChatGPT to support these use cases [...] Join our partner
> waitlist here."

[Sign in with ChatGPT quickstart](https://developers.openai.com/siwc/quickstart):

> "Sign in with ChatGPT is currently available to selected commercial partners through a limited trial. ChatGPT plan usage
> is available to all open-source partners and selected private clients."

**My reading.** For a paid, closed-source app this is a no until OpenAI approves it. One narrow gap remains: "app-server
authentication" could mean only the app starting the login, not a user who already ran `codex login`. I would not build a
product on that gap. The clean routes are:

- the user's own OpenAI API key, in Codex;
- approval through the [interest form](https://openai.com/form/sign-in-with-chatgpt-interest/). OpenAI documents how such
  an app passes its token to `codex app-server`
  ([guide](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server)). Conductor is on the
  [partner list](https://learn.chatgpt.com/docs/sign-in-with-chatgpt).

If the app were open source, OpenAI's text would allow plan usage today.

### 3.4 OpenCode

MIT licence; it runs whatever providers the user connected. I found nothing in its
[terms](https://opencode.ai/legal/terms-of-service) (effective 2026-11-25) about another program launching the CLI. They
cover its own services and forbid reselling accounts, keys or credits. The user's provider terms still apply. If the user
connects their Claude plan inside OpenCode, that rests on OpenCode's permission; whether it covers OpenCode launched by
another product is unknown.

## 4. What shipping products do

| Product | Surface | Source |
| --- | --- | --- |
| Zed | ACP for all external agents, installed from the ACP registry. "Billing, legal terms, retention, and data handling are between you and the agent provider" | [docs](https://zed.dev/docs/ai/external-agents) |
| JetBrains | ACP; helps maintain both adapters; Claude subscription limited to the terminal | above |
| T3 Code (MIT) | Native for Claude (Agent SDK), Codex (app-server) and OpenCode (server API); generic ACP for the rest | [provider rules](https://github.com/pingdotgg/t3code/blob/main/docs/internals/03_providers.md), `package.json` [src] |
| OpenCode | Agent SDK over the user's `claude`, built-in tools off, its own tools and permissions | [design notes](https://github.com/Tarquinen/opencode/blob/claude-agent-provider/specs/v2/claude-agent-provider.md) |
| Conductor | Bundles its own Claude Code and Codex and reuses the machine's login. I could not confirm which surface | [FAQ](https://www.conductor.build/docs/faq) |
| Neovim and Emacs (CodeCompanion, agentic.nvim, agent-shell) | ACP | their READMEs |

T3 Code is the closest precedent for the recommendation: native drivers for the big three, ACP for the long tail.

Known pain, from the trackers:

- **Hangs when the child dies.** codex-acp: `session/prompt` never resolves if app-server exits mid-turn ([#600](https://github.com/agentclientprotocol/codex-acp/issues/600), open).
- **Settings lost on resume.** codex-acp: a cold resume resets model, effort and read-only mode ([#880](https://github.com/agentclientprotocol/codex-acp/issues/880), open). Zed had the same class of bug ([#68293](https://github.com/zed-industries/zed/issues/68293), closed).
- **Slow replay.** claude-agent-acp: loading one long session took 100 to 170 s against 13 s ([#1721](https://github.com/agentclientprotocol/claude-agent-acp/issues/1721), open).
- **Approvals that wait forever.** Codex: an MCP approval can stay pending with no timeout or signal ([#39149](https://github.com/openai/codex/issues/39149), open).
- **Process and memory growth.** Codex on Windows: one set of stdio MCP processes per thread, 353 processes in one report ([#53285](https://github.com/openai/codex/issues/53285), open). Zed: high memory with Codex over ACP ([#60134](https://github.com/zed-industries/zed/issues/60134), open).
- **Login confusion.** The subscription refusal in #517 has 21 comments.

## 5. MCP limits per client

| | Claude Code | Codex | OpenCode |
| --- | --- | --- | --- |
| Tool count | No fixed cap. The docs say accuracy degrades with more than 30 to 50 tools loaded at once | No cap found | No cap found |
| Deferred tools | On by default: all MCP tools are found by search. `_meta["anthropic/alwaysLoad"]` pins one | MCP tools are deferred when the model supports search [src] | "Code Mode" by default: tools are reached through one `execute` tool. `codemode: false` lists them directly |
| Description length | 4,096 characters loaded upfront, 16,384 through search | Not documented. Keep the first 512 characters of server instructions self-contained | Not documented |
| Schema size | Not documented | Input schemas over 5,000 bytes are compacted; `tool_input_schema_max_bytes` raises that | Not documented |
| Names | Full name `mcp__<server>__<tool>`, at most 128 characters | At most 128 characters, then cut with a hash; anything but letters, digits and `_` becomes `_` [src] | `<server>_<tool>`; other characters become `_` |
| Output cap | 25,000 tokens (`MAX_MCP_OUTPUT_TOKENS`); text over 50,000 characters goes to a file unless the tool sets `anthropic/maxResultSizeChars` (up to 500,000) | The model's own budget; `output_token_limit` per tool | 2,000 lines or 51,200 bytes (`tool_output`) |
| Call timeout | About 28 h in total. Idle limit 30 min on stdio, 5 min on HTTP, none for SDK servers | Documented as 60 s; the source of 0.180.0 says 300 s. Set `tool_timeout_sec` yourself | 12 h |
| Progress | Counts as activity for the idle limit | Shown as an event. I found no code that extends the timeout [src] | Not checked |
| Elicitation | Form and URL | Form and URL, forwarded to the client; the timeout pauses meanwhile [src] | Form and URL |
| Startup wait | 30 s | 1 s for optional servers; set `required = true` | At most 2 s, then the first request goes out without the tools |

Sources: [Claude MCP](https://code.claude.com/docs/en/mcp), [tool search](https://code.claude.com/docs/en/agent-sdk/tool-search),
[Codex MCP](https://learn.chatgpt.com/docs/extend/mcp), [Codex config](https://learn.chatgpt.com/docs/config-file/config-reference),
[OpenCode MCP](https://opencode.ai/docs/mcp-servers), [OpenCode config](https://opencode.ai/docs/config).

**Fit with this app's registry [src].** 121 core tools, 68 of them "essential". Docs are capped at 2,048 bytes, which fits
Claude's upfront limit. Three things need care:

- Tool names contain dots. Publish them with `_`; I checked that no two of the 121 collide. The longest is 21 characters.
- Schemas may reach 8,192 bytes, above Codex's 5,000. Raise the limit in the Codex config.
- 68 always-loaded tools is above the range Anthropic warns about. The repo's own harness plan already proposes 51.

## 6. Recommendation

**Protocol:** native for Claude Code and Codex, ACP v1 for OpenCode, MCP for tools everywhere.

**Process model:** one CLI child per open conversation, started from the user's installed program, with line-delimited JSON
over stdin and stdout. The app hosts the tools itself: over the same pipe for Claude, and for Codex and OpenCode over a
loopback HTTP endpoint with a random token per launch. The app never reads a credential file.

**Approvals:** keep them in the app. `Harness.call` in `src/interactor/harness/tools/call.zig` is already the one door every
tool goes through, and it can already ask the person. Tell each CLI to allow the app's own tools, then hold the
`tools/call` reply while the person decides. That gives one approval card for all three CLIs. Answer "no" to any request
from a built-in tool.

**What the app must build, in order:**

1. **Send OpenAI the question first** (the interest form). The answer can change step 6. Anthropic has answered.
2. **Child process and tool server.** A two-way streaming child: `process.zig` runs to completion and `child.zig` has no
   pipes and is Linux only. An MCP handler for `initialize`, `tools/list` and `tools/call` over the existing registry,
   with image results and cancel.
3. **Claude driver.** Richest surface, no port, proven here up to the first prompt. Text stream, tool rows, interrupt,
   resume, model and effort, login and limit states.
4. **Setup screen.** Not installed, not logged in (show the command, or open the vendor's login in a terminal), logged in,
   limited until a time.
5. **OpenCode.** The loopback HTTP server plus a small ACP client. This also opens the door to other ACP agents.
6. **Codex driver.** API-key logins first; ChatGPT plans only after OpenAI says yes.
7. **Remove** the gateway, accounts and the agent loop once step 3 passes the repo's live evaluations.

**What is lost with the app's own loop:** the 80-step and repeat limits, the app's own summaries, the frozen tool list and
its subagents. The stop check can come back as a follow-up message when a gate is red. Repeat limits can move into
`Harness.call`, which still sees every tool call.

### The strongest argument against this

Both native surfaces are weakly promised. OpenAI calls app-server experimental and not for production. Claude's control
messages have no published specification, and the two CLIs ship new versions weekly or faster (30 Claude Code releases
between 2026-11-13 and 2026-12-24). A small Zig team would be tracking them alone, while Zed and JetBrains staff already do
that work in the ACP adapters, with several releases a week. Choosing ACP everywhere means one client, more agents for free, and someone
else absorbing the breakage. The price is Node (or a download of about 230 MB for Claude), and vendor-specific settings for
the prompt and tool lockdown.

I still prefer native because prompt and tool control is the whole product here, and because running the user's unmodified
program directly is the shape Anthropic's text describes. If the native drivers break more than about once a month, switch
that driver to its ACP adapter; the ACP client from step 5 will already exist.

## 7. Not verified

- No model turn was run. Permission prompts, image results, cancel during a turn, resume and long calls come from docs and
  source, not observation.
- OpenCode is not installed; everything about it is from its docs, source and issues. In particular I did not confirm that
  `opencode acp` honours inline config through `OPENCODE_CONFIG_CONTENT`, which the prompt and tool lockdown would use.
- Codex accepted a thread with the shell tool switched off, but I did not see the tool list the model would get.
- macOS and Windows behaviour is from docs only.
- OpenCode's permission from Anthropic is a maintainer's statement. I found no confirmation from Anthropic.
- Most tracker issues were read as titles and opening paragraphs.
- This is a reading of public text, not legal advice.
