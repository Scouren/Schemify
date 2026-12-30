# Plugins

| I want to | Read |
|---|---|
| Know what a plugin is to Schemify | [abi.md](abi.md): the ABI, normative |
| Write one, in any language | [languages.md](languages.md), [process-plugins.md](process-plugins.md) |
| Put it in the public store, and update it | [publishing.md](publishing.md) |
| Give plugins to my company only | [company.md](company.md) |
| Lay out its repository, test it, version it | [repository.md](repository.md), [testing.md](testing.md), [versioning.md](versioning.md) |
| Add a version-control system | [vcs.md](vcs.md) |

The library and its bindings are in [`sdk/`](../../sdk), and a small plugin in each language in
[`examples/plugins/`](../../examples/plugins).

## A plugin's folder

```
README.md  CHANGELOG.md  icon.png   its marketplace page
config/plugin.lua                   what it is and may do; the only file that is required
config/programs.lua                 the programs it offers
config/tools.lua                    the tools its child answers
config/tab.lua                      its page in the Marketplace
config/theme.lua                    the look of a theme, which holds nothing else
config/themes/<name>.lua            or many looks, each a theme by its file's name
config/skill.md                     what the agent is told of it (1 KiB)
config/lock/                        the lock files its programs are installed from
src/                                its code
tools/                              scripts that run on the person's computer, such as a build
tests/
```

`schemify plugin new plugin <name>` writes one, and every plugin that ships with the app is one: [Checks](https://github.com/Scouren/Checks),
[Simulators](https://github.com/Scouren/Simulators), and `schemify/` in the repositories of Interoperate, GmIdW,
Secular and cktImg (`build.zig.zon` pins them).
A file of `config/` is used because it is there; `plugin.lua` does not list it.

Each Lua file is `return { ... }`. It runs in a sandbox when the app reads it (no files, no programs, no
network, a limit on time and memory), so it may use loops and locals. An editor with a Lua language server
([LuaLS](https://luals.github.io)) completes and checks the keys from `assets/lua/types.lua`, which a new
plugin has a copy of (`.lua/`, `.luarc.json`). The app says what is wrong with the file, the row and the key:
`config/programs.lua: program magic: unknown key titel`.

A package of before, with `schemify.project` at its top and `.records` files, is read as it always was.

## How the app's side works

- [tabs.md](tabs.md): a package's own tab in the Marketplace, and the slots the app draws in it
- [layout-check.md](layout-check.md): what a layout check asks of a package, and what it answers
- [store.md](store.md): running the package index
