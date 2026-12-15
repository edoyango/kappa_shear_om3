#!/bin/bash
# Usage: test.sh <intel|nvhpc> [<label> [<MOM6 source dir>]]
# Loads the modules, builds the driver with make (only what changed is recompiled; the first build also
# configures), runs the case and prints the kappa shear timers and the checksums of the results.
#   nvhpc: one rank on the GPU, which must be visible (nvidia-smi -L);  intel: 8 ranks on the CPU.
# Environment: NPROCS (ranks), RUNDIR (default run-<toolchain>-<label> here; it is replaced on every run),
#   EXTRA_OVERRIDE (lines for MOM_override, e.g. 'KS_DRIVER_NUM_CALLS = 50'), PROF=nsys, TAIL (lines of make output).
# Run it alone on the node when the timers matter.
set -euo pipefail
TC=${1:?"usage: test.sh <intel|nvhpc> [<label> [<MOM6 source dir>]]"}
LABEL=${2:-main}
D=$(dirname "$(readlink -f "$0")")

if [ "$TC" = nvhpc ]; then
  nvidia-smi -L | grep -q GPU || { echo "test.sh: no GPU is visible; run this on a GPU node" >&2 ; exit 3 ; }
  export NPROCS=${NPROCS:-1}
else
  export NPROCS=${NPROCS:-8}
fi
export TOOLCHAIN=$TC
RUNDIR=${RUNDIR:-$D/run-$TC-$LABEL}

"$D/build.sh" "$TC" "$LABEL" ${3:+"$3"}

echo "--- running with $NPROCS rank(s) in $RUNDIR"
rc=0
"$D/run.sh" "$D/build-$TC-$LABEL/kappa_shear_driver" "$RUNDIR" || rc=$?
if [ $rc -ne 0 ]; then
  echo "test.sh: the run failed (exit $rc); the end of $RUNDIR/run.err:" >&2
  tail -20 "$RUNDIR/run.err" >&2
  exit $rc
fi

echo "--- results"
grep -E "^kappa_shear_driver:" "$RUNDIR/run.out"
grep -E "^\((Ocean kappa_shear|KS vertex)\)" "$RUNDIR/run.out"
grep -E "kappa_shear_driver (kappa_io|tke_io|kv_io)$" "$RUNDIR/run.err" | grep "c="
