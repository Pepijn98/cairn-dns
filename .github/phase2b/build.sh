#!/usr/bin/env bash
set -euo pipefail
version=$1
opt=$2
test "$(zig version)" = "$version"
lib=$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')
test -f "$lib/std/Thread.zig"
copy="$RUNNER_TEMP/zig-lib-$version"
cp -a "$lib" "$copy"
args=("$opt" --dep dns -Mroot=examples/stats.zig "$opt" -Mdns=src/root.zig)
# Keep stock sources pristine for the Phase 2 instrumenter.
cp -a "$version/examples" "$RUNNER_TEMP/examples-$version"
python3 .github/phase2b/split.py "$version"
(cd "$version" && zig build-exe "${args[@]}" --name stock)
cp -a "$RUNNER_TEMP/examples-$version/." "$version/examples/"
python3 .github/phase2/instrument.py "$version" "$copy"
python3 .github/phase2b/split.py "$version"
(cd "$version" && zig build-exe --zig-lib-dir "$copy" "${args[@]}" --name probe)

for mode in stock probe; do
  echo "ELF $version $mode"
  readelf -Wl "$version/$mode" | grep ' TLS '
done
