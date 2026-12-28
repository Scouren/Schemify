# Running the store

For Scouren. Authors: [publishing.md](publishing.md).

```
author's repository ──pull request──▶ store/packages/<name>, reviewed
                                              │  the store-sign workflow, after its reviewer approves
                                              ▼
                        gh-pages branch: store/index (signed), store/assets/<sha256>, store/media/<sha256>
                                              │  https://scouren.github.io/Schemify/store/index
                                              ▼
                                  the app (verifies with its built-in key)
```

There is no server process. The app trusts only the signature, so the host needs no trust:
moving it is a change of `store_index`'s default and of `BASE` in `store/publish.sh`.

## Publishing the index

The `store-sign` workflow does it, from the Actions tab or by itself on the 1st and the 15th. It waits for the
`sign` environment's reviewer. Approving signs what is on `main`, so read that first.

It takes the listings of that commit, one serial above the live index's, fetches and checks every
file they name, copies the files, signs, reads the result back with the app's own verifier and
commits it to `gh-pages`. A file that changed after review fails its pin and nothing is written.
`store/publish.sh` is what it runs, and says how to run it by hand.

**The index expires** after 30 days (`DAYS`). After that every app refuses it as stale and
the store shows only what is installed. Put a reminder a week before. Installed plugins keep
working.

## The key

Key 1's public half is in `src/entity/store/store.zig` (`KEYS`); the private half is the owner's
and never enters a repository or an agent's session, nor CI but for the approved `store-sign`
workflow (last section).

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

## The workflow's key and signer

The key is the `sign` environment's `STORE_KEY` secret, which only an approved job on `main` can read. The owner sets
it with `gh secret set STORE_KEY --env sign -R Scouren/Schemify < FILE`. The update key is not in any workflow: it can
offer every user an app.

The workflow runs a signer pinned by sha256. To change it: `tools/owner/signer FILE` (reproducible), a new
`signer-N` release, then its URL and sha256 in `store-sign.yml` by pull request. A change to the
index format needs one, or the workflow signs the old format.
