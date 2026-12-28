# Running the store

For Scouren. Authors: [publishing.md](https://github.com/Scouren/Schemify-Plugins/blob/main/docs/plugins/publishing.md).

```
author's repository ──pull request──▶ Scouren/schemify-index  (packages/<name>, reviewed)
                                              │  tools/owner/store-publish, on the owner's machine
                                              ▼
                        gh-pages branch: index (signed), assets/<sha256>, media/<sha256>
                                              │  https://scouren.github.io/schemify-index/index
                                              ▼
                                  the app (verifies with its built-in key)
```

There is no server process. The app trusts only the signature, so the host needs no trust:
moving to `store.scouren.com` later is a change of `store_index`'s default and `--base`.

## Publishing the index

After merging a pull request, and before the index expires:

```sh
git clone git@github.com:Scouren/schemify-index ~/schemify-index   # once
git -C ~/schemify-index pull
tools/owner/store-publish ~/schemify-index HEAD --key /path/to/store.key           # dry run
tools/owner/store-publish ~/schemify-index HEAD --key /path/to/store.key --push    # live
```

It takes the packages of that commit, one serial above the live index's, fetches and checks every
file they name, copies the files, signs, reads the result back with the app's own verifier and,
with `--push`, commits it to `gh-pages`. A file that changed after review fails its pin and nothing
is written.

**The index expires** (30 days by default, `--days`). After that every app refuses it as stale and
the store shows only what is installed. Put a reminder a week before. Installed plugins keep
working.

## The key

Key 1's public half is in `src/entity/store/store.zig` (`KEYS`); the private half is the owner's
and never enters a repository or an agent's session, nor CI but for the approved `sign` workflow
(last section).

- Make one: `zig build store-sign && zig-out/bin/store_sign keygen store.key` (mode 0600, refuses
  to overwrite).
- Rotate: add the new public key to `KEYS` under the next id, release the app, and sign with
  `--key-id 2` once every supported release knows it.
- Lost: there is no recovery for shipped apps; release one with a new key. Keep an offline copy.
- Leaked: whoever has it can sign an index. Rotate at once and publish under the new id.

## Reviewing a listing

The checks prove the files are what the listing says. A person decides whether they should be
there. Look at: a new publisher (does the person own the organisation?), each permission against
its reason, `spawn:*` and `network` most of all, the diff since the last release's commit or
module source, names that imitate another package, and foundry or NDA material anywhere.
Read every `skills/*/SKILL.md` too: the checks cap and parse them, only a person sees what they
ask the agent to do.

Set `verified` yourself when the publisher proved it owns its GitHub organisation; a pull request
may not.

## Pulling a package

- A bad build: add its module's sha256 to `revoked`, or for a git release (anything with a `child`,
  a skill or no module) its full commit, and publish. Apps drop it at their next start after reading
  the index. A line that is neither stops the publish. An index with a commit in it is refused whole
  by apps older than commit revocation, so ship the app first.
- The whole package: delete `packages/<name>` (and revoke its builds if they are harmful).

## Signing from a workflow

Since 2026-12-01 (owner's decision) the index is signed by schemify-index's `sign` workflow, which
waits for its reviewer and runs on `main` only. The key is the `sign` environment's `STORE_KEY`
secret, which the owner sets with `gh secret set STORE_KEY --env sign -R Scouren/schemify-index <
FILE`. `tools/owner/store-publish` still signs by hand. The update key is not in any workflow: it can
offer every user an app.

The workflow runs a signer pinned by sha256. To change it: `tools/owner/signer FILE` (reproducible), a new
`signer-N` release there, then its URL and sha256 in `sign.yml` by pull request. A change to the
index format needs one, or the workflow signs the old format.
