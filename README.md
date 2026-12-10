# Meshtastic

<!--Project specific badges here-->
[![CLA assistant](https://cla-assistant.io/readme/badge/meshtastic/meshtastic)](https://cla-assistant.io/meshtastic/repo)
[![Fiscal Contributors](https://opencollective.com/meshtastic/tiers/badge.svg?label=Fiscal%20Contributors&color=deeppink)](https://opencollective.com/meshtastic/)
[![Vercel](https://img.shields.io/static/v1?label=Powered%20by&message=Vercel&style=flat&logo=vercel&color=000000)](https://vercel.com?utm_source=meshtastic&utm_campaign=oss)

## Overview

Meshtastic® is a project that lets you use inexpensive LoRa radios as a long range off-grid communicator for areas without reliable cellular service. These radios are great for hiking, skiing, paragliding - essentially any hobby where you don't have reliable internet access. Each member of the mesh can send and view text messages and enable optional GPS based location features.

The radios automatically create a mesh to forward packets as needed, so everyone in the group can receive messages from even the furthest member. The radios will optionally work with your phone, but no phone is required.

## Shared CI for the Kotlin libraries

The Kotlin Toolchain libraries (kzstd, kp1812, TAKPacket-SDK, the protobufs KMP package and others) share their CI, release and update tooling from this repo. Pin every reference to a full commit SHA; each `action.yml` and workflow documents its own inputs.

| Path | What it does |
| --- | --- |
| `actions/kotlin-toolchain-setup` | Restores the Toolchain and Kotlin/Native caches. |
| `actions/kotlin-toolchain-test` | Runs `./kotlin test`, annotates failures and writes a job summary. |
| `actions/kotlin-toolchain-abi` | Compiles only the jars and klibs `./kotlin check abi` reads, then runs the check, so the macOS job needs no `./kotlin build` first. |
| `actions/ci-scope` | Decides whether the macOS and Windows jobs run: a pull request skips them when it changes only files they never read, a push to the default branch when they already passed on that commit. |
| `actions/changelog` | Checks the repo's `scripts/changelog.sh` equals the shared copy and validates `changelog.d` fragments; exports `CHANGELOG_SH`. |
| `actions/kotlin-toolchain-release` | Exports `RELEASE_CHECKS`, the release gates: green CI on the commit, no `-SNAPSHOT` dependency, wasm ids, Central bundle contents. |
| `actions/kotlin-toolchain-publish` | Stages and checks a release, uploads it with `publishingMode: manual`, compares the upload with the checked bundle and publishes through the Portal API. A dry run rehearses against a local stand-in Portal. |
| `.github/workflows/prepare-release.yml` | Opens a release PR that stamps the version (suggested by `changelog.sh next`) and cuts the changelog. Merging it runs the caller's `release.yml`. |
| `.github/workflows/toolchain-update.yml` | Opens a PR when `./kotlin update` moves the wrappers. |
| `.github/workflows/toolchain-plugins-update.yml` | Opens a PR when meshtastic/toolchain-plugins tags a release. |
| `kmp-library.json` | Renovate preset: `"extends": ["github>meshtastic/.github:kmp-library"]`. |

A caller of `prepare-release.yml`:

```yaml
on:
  workflow_dispatch:
    inputs:
      version:
        description: X.Y.Z, or empty to infer it from changelog.d
        required: false
jobs:
  prepare:
    permissions: { contents: write, pull-requests: write }
    uses: meshtastic/.github/.github/workflows/prepare-release.yml@<sha>
    with:
      version: ${{ inputs.version }}
      set-version: printf '%s\n' "$V" > VERSION
      app-client-id: ${{ vars.RELEASE_APP_CLIENT_ID }}
    secrets:
      APP_PRIVATE_KEY: ${{ secrets.RELEASE_APP_PRIVATE_KEY }}
```

Without the GitHub App, the release PR is opened with the workflow token and its checks do not start until it is closed and reopened.

`changelog.sh` lives in `actions/changelog`; each repo keeps a byte-identical copy at `scripts/changelog.sh`, and a change lands here first, then is synced with the new pin.
