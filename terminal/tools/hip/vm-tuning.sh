#!/usr/bin/env bash
# Paging the model in is where proactive compaction can move pages the engine is using and stall the GPU.
# Warn only: /proc/sys needs root, and the values are the host owner's choice.
# STRATA_VM_PROC points the check at another directory, which is how its mismatch branch is tested.
vm_dir="${STRATA_VM_PROC:-/proc/sys/vm}"
if [ ! -d "$vm_dir" ]; then
  exit 0 # no /proc/sys, e.g. a macOS build host: nothing to check
fi

stale=""
for pair in "compaction_proactiveness=0" "watermark_boost_factor=0" "watermark_scale_factor=30"; do
  name="${pair%%=*}"
  want="${pair##*=}"
  have="$(cat "$vm_dir/$name" 2>/dev/null || true)"
  [ "$have" = "$want" ] || stale="$stale vm.$pair"
done

if [ -n "$stale" ]; then
  echo "strata: this host is not tuned for paging; run: sudo sysctl -w$stale" >&2
fi
