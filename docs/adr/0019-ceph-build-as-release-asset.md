# 19. The Ceph build as release assets

Status: Accepted (2026-12)

Amends 0010 and 0011 (who can read the cached build); it changes neither their cache mechanism nor their key.

## Context

Ceph is built here with our overrides (0011), so cache.nixos.org has no Ceph and the Actions cache (0010) is visible
only to this repo's own branches. A consumer of the flake, such as lhns/ceph-hosts, which takes `cephadm-tentacle.host`
and `ceph-client-tentacle` from it, therefore compiled Ceph (about 2 h) per cold run, although the same derivation had
been built here. A derivation is the same in both repos when nixpkgs resolves to the same revision: ceph-hosts pins
nixpkgs to the revision in this repo's `flake.lock` and makes the input follow it.

## Decision

- Each release attaches, per track, the Ceph build: `ceph-store-<track>-<drv hash>.nar.zst`, a
  `nix-store --export | zstd` stream of the closure paths of `ceph-<track>` (all outputs) that cache.nixos.org does not
  serve, and `ceph-store-<track>-<drv hash>.json`. The hash is that of `.#ceph-<track>`'s derivation, so a consumer
  finds the asset from its own evaluation, whether it pins a tag or a commit.
- The manifest has the derivation, its output paths, the exported paths (`keep`), the paths cache.nixos.org serves
  (`substitute`, to be realised before the import: the exported paths reference them), and name, size and sha256 of
  each file. A stream above 1900 MiB is split into `.nar.zst.part-NN`, listed in order (GitHub allows 2 GiB per asset).
  The current stream is about 240 MB.
- The `ceph-asset` action does not build. It restores the Actions cache entry that the ceph run on the same
  commit saved (`ceph-build`'s `keep.nar.zst`), imports it and checks with `nix build --dry-run` that nothing is left to
  build, then writes the assets. No entry (evicted) or an incomplete one fails the release job; re-running ceph.yml
  saves one.
- Trust is that of the cache (0010): the paths are unsigned and this repo's release is the trust root; the manifest's
  hashes detect a corrupt download, not a malicious release. Hardening, if wanted: `nix store sign` the paths in the
  release job (key in a secret) and have consumers import with the public key pinned (`trusted-public-keys`), or
  attest the assets (`gh attestation`).

## Consequences

- Consumers import the closure and build only what is theirs; ceph-hosts keeps its own cache action as the fallback
  for a pin without an asset.
- Releases before the first one with assets (up to `v20.2.5-6`, `v21.2.0-6`) have none and never will: Ceph does not
  build bit for bit reproducibly (0013), so an old release's paths cannot be re-exported.
- The asset comes from the newest cache entry for the derivation, which is not necessarily the build the released image
  contains: Ceph is not bit-reproducible (0013), so two builds of one derivation differ in bytes, not in store path.
  That does not matter for ceph-hosts: it needs the same derivation and output paths, and takes only `cephadm` and
  `ceph-client` from the closure; its daemons run from the container image. A consumer that needs the image's exact
  Ceph bytes must take them from the image.
- The release depends on the cache entry being alive when it runs (7 days after its last use, 0010).

## Amendment: draft first, publish last

A release whose asset upload failed after `gh release create` counted as existing on the next run, so the assets were
never attached. The publish step now creates the release as a draft, uploads all assets, then publishes it
(`gh release edit --draft=false`). Publishing creates the git tag at the image's commit, so the tag exists only for
complete releases.

- A failed run leaves a draft (or just the pushed image). Plan treats only a published release as existing, looked up
  through the releases list (`draft == false`), so the next run repairs it: publish finds the draft, uploads the assets
  again (`--clobber`) and publishes. The image push and the notes are not redone.
  gh finds a draft by its tag; two drafts for one tag make that ambiguous, so publish fails until one is deleted.
- Readers see only published releases: drafts are hidden from tokens without push access and from `releases/tags`
  lookups, such as ceph-hosts' asset lookup, and the git tag does not exist yet. The ghcr tag is pushed before the
  release, as before; the tag-based patch list of the next release falls back to "no change list" if the previous one
  is still a draft.
