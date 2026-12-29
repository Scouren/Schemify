# Your schematics as a web page

Keep drawing in xschem or Virtuoso. A workflow in your repository draws every schematic with Schemify and publishes them
on your GitHub Pages: a list of cells, zoom and pan, a click on an instance opens its schematic. Nobody installs
anything to look, and nothing is written to your design.

Add `.github/workflows/schematics.yml`:

```yaml
name: schematics
on:
  push:
    branches: [main]
jobs:
  site:
    uses: Scouren/Schemify/.github/workflows/site.yml@main
    permissions:
      contents: read
      pages: write
      id-token: write
```

and set *Settings → Pages → Source* to **GitHub Actions**. The first run builds Schemify; the next ones take it from the
cache. The run's summary lists what was drawn as a box because its symbol was not there.

## Who can see it

**A GitHub Pages site is public, also that of a private repository** (outside GitHub Enterprise). To let only some people
read it, give it a password: add one as a repository secret (*Settings → Secrets and variables → Actions*) and pass it on.

```yaml
    secrets:
      password: ${{ secrets.SCHEMATICS_PASSWORD }}
```

The drawings, their names and the list of cells are then encrypted before they leave the runner (AES-256, the key from the
password by PBKDF2), and the browser opens them with the password. Anyone can download the encrypted file and try passwords
on it, so take a long random one. If even that may not leave your organisation, as an NDA can say, set `publish: false`:
the page is then the run's artifact, `github-pages`, for those who can read the repository.

## Settings

| `with:` | |
|---|---|
| `project` | the folder of the design (default: the repository) |
| `libraries` | folders of xschem symbols outside of it, one a line |
| `publish` | `false`: no GitHub Pages, only the artifact |
| `virtuoso`, `virtuoso-…` | [fetch from Virtuoso](#cadence-virtuoso) |
| `schemify` | the branch, tag or commit of Schemify to draw with (default `main`) |

Every drawing is also a file, `<library>/<cell>.svg`, for your README:
`![amp](https://<you>.github.io/<repository>/xschem/amp.svg)`.

## xschem

Nothing to set up: xschem's own symbols and those of SKY130, GF180MCU and SG13G2 are there. Name the folders of any other
library in `libraries`.

## Cadence Virtuoso

Only Cadence's programs read its database (`.oa`), so your Virtuoso writes the library as text, a `.sfyx` file.

**The workflow can fetch it**, when GitHub's machines reach your Virtuoso host over ssh. Nothing is committed; run it by
hand or on a schedule.

```yaml
on:
  workflow_dispatch:
  schedule:
    - cron: "0 5 * * 1-5"
jobs:
  site:
    uses: Scouren/Schemify/.github/workflows/site.yml@main
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      virtuoso: you@host.example.edu
      virtuoso-libraries: myLib
      virtuoso-setup: /path/to/cadence.csh  # sourced before Virtuoso starts
      virtuoso-directory: work              # its cds.lib defines the libraries
    secrets:
      virtuoso-key: ${{ secrets.VIRTUOSO_KEY }}
      virtuoso-host-key: ${{ secrets.VIRTUOSO_HOST_KEY }}
```

`VIRTUOSO_KEY` is the private half of a key made for this alone (`ssh-keygen -t ed25519 -f key`); put `restrict` before its
public half in the host's `~/.ssh/authorized_keys`. It still runs commands as you there: ask whoever runs the host.
`VIRTUOSO_HOST_KEY` is what `ssh-keyscan host.example.edu` prints.

**Or commit the file**, wherever you like in the repository. These two lines do it from any computer that reaches both, by
hand or from cron, also behind a firewall:

```sh
schemify-interop virtuoso-pull /tmp/pull --host <host> --vlib myLib --pins
cp /tmp/pull/.schemify/virtuoso/myLib.sfyx . && git add myLib.sfyx && git commit -m "myLib from Virtuoso" && git push
```

In Virtuoso itself it is, after `load("schemify.il")` (`schemify-interop install-skill <dir>` writes that file):

```
SfyExport("/path/to/repository/myLib.sfyx" "myLib" nil ?ref nil ?pins t)
```

**What of the kit is in it.** With `--pins` (`?pins t`), of each device only its name, its terminals' names and where its
pins are, which is where your wires end. Schemify draws a transistor, resistor, capacitor or box of its own there. No
symbol, no parameter list, no model of the kit is taken along, unless you name its library with `--ref`. `virtuoso-pull`
does take the symbols of Cadence's `analogLib` and `basic`; `?ref nil` as above leaves those out too. The names of the
devices and the sizes you gave them are part of your schematics: read the file before you make it public. Always give
`?ref`: without it `SfyExport` takes the kit's symbols and parameters.

## On your computer

`tools/site <folder> <out>` does the same with the `schemify` and `schemify-interop` on your `PATH`, and
`schemify site <project> -o <out>` draws a Schemify project. With `PASSWORD` set, `tools/site` locks the page. Look at it with `python3 -m http.server -d <out>`.
