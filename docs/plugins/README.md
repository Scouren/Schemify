# Plugins

What an author needs is public, in the [Schemify-Plugins](https://github.com/Scouren/Schemify-Plugins) repository
(here as the submodule [`deps/plugin-sdk/`](https://github.com/Scouren/Schemify-Plugins)): the SDKs, the templates, and the docs
[abi](https://github.com/Scouren/Schemify-Plugins/blob/main/docs/plugins/abi.md), [languages](https://github.com/Scouren/Schemify-Plugins/blob/main/docs/plugins/languages.md),
[publishing](https://github.com/Scouren/Schemify-Plugins/blob/main/docs/plugins/publishing.md) and [company plugins](https://github.com/Scouren/Schemify-Plugins/blob/main/docs/plugins/company.md).
Change them there: this repository pins a commit.

How the app's side works:

- [tabs.md](tabs.md): a package's own tab in the Marketplace, and the slots the app draws in it
- [process-plugins.md](process-plugins.md): packages that are a program of their own
- [layout-check.md](layout-check.md): what a layout check asks of a package, and what it answers
- [store.md](store.md): running the package index
