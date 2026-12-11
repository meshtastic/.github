# Meshtastic

<!--Project specific badges here-->
[![CLA assistant](https://cla-assistant.io/readme/badge/meshtastic/meshtastic)](https://cla-assistant.io/meshtastic/repo)
[![Fiscal Contributors](https://opencollective.com/meshtastic/tiers/badge.svg?label=Fiscal%20Contributors&color=deeppink)](https://opencollective.com/meshtastic/)
[![Vercel](https://img.shields.io/static/v1?label=Powered%20by&message=Vercel&style=flat&logo=vercel&color=000000)](https://vercel.com?utm_source=meshtastic&utm_campaign=oss)

This repository holds the defaults GitHub applies across the Meshtastic organization, and a shared Renovate preset.

| Path | What it does |
| --- | --- |
| `kmp-library.json` | The Renovate preset for the Kotlin Multiplatform libraries |
| `profile/README.md` | The organization's [GitHub profile page](https://github.com/meshtastic) |
| `SECURITY.md` | The security policy for any Meshtastic repository that doesn't define its own |

## Renovate preset

A repository opts in to the `kmp-library` preset with:

```json
{
  "extends": ["local>meshtastic/.github:kmp-library"]
}
```

The preset's `description` fields explain each policy it sets. It's named rather than `default.json`, because Renovate
applies a default preset in this repository to every repository in the organization.

## Shared CI for the Kotlin libraries

The CI actions, reusable workflows, and `changelog.sh` the Kotlin libraries share live in
[meshtastic/kmp-toolchain](https://github.com/meshtastic/kmp-toolchain#shared-ci). Pins to earlier commits of this
repository keep resolving.
