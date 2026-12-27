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
(cd "$version" && zig build-exe "${args[@]}" --name stock)
python3 .github/phase2/instrument.py "$version" "$copy"
(cd "$version" && zig build-exe --zig-lib-dir "$copy" "${args[@]}" --name probe)

for mode in stock probe; do
  echo "ELF $version $mode"
  readelf -Wl "$version/$mode" | grep ' TLS '
  readelf -Ws "$version/$mode" | awk '$4 == "TLS" && $3+0 > 1024 {print}'
done
grep -nE 'signal_stack_size|maybeAttachSignalStack|signal_stack:' "$lib/std/"{Thread,std}.zig || true
grep -nE 'prepareArea|@memset\(area' "$lib/std/os/linux/tls.zig"
