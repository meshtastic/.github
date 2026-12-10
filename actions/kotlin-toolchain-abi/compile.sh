#!/usr/bin/env bash
# Compiles what `./kotlin check abi` reads and nothing more: the JVM and Android jars and the klib of every target, for
# the modules named. `./kotlin build` makes the same files, and also links every native test binary and framework,
# which the check never opens.
#
#   compile.sh <module>...        from the directory holding ./kotlin, on macOS so the Apple targets compile
#
# The task names are the ones whose outputs the abi plugin of meshtastic/toolchain-plugins reads from build/tasks.
set -euo pipefail

[ "$#" -gt 0 ] || { echo "::error::name at least one module" >&2; exit 1; }

names=$(IFS='|'; echo "$*")
all=$(./kotlin show tasks)
tasks=()
while IFS= read -r task; do
  tasks+=("$task")
done < <(grep -oE "^task :($names):(jarJvm|jarAndroidDebug|compile(Js|WasmJs|WasmWasi|(Ios|Macos|Tvos|Watchos|Linux|Mingw|AndroidNative)[A-Za-z0-9]*Debug)) " <<<"$all" |
  sed -e 's/^task //' -e 's/ $//' | grep -v 'TestDebug$' | sort -u)

list=$(printf '%s\n' "${tasks[@]:-}")
for module in "$@"; do
  grep -q "^:$module:" <<<"$list" || { echo "::error::no compile task found for $module" >&2; exit 1; }
done

echo "compiling ${#tasks[@]} tasks for $# modules"
./kotlin task "${tasks[@]}"
