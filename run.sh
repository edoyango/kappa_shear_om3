#!/bin/bash
# Usage: run.sh <exe> <rundir>
# Copies case/ to <rundir> (replacing it) and runs <exe> there with NPROCS ranks (default 1; use 8 for the CPU build).
# EXTRA_OVERRIDE lines (printf %b) are appended to MOM_override, e.g.
#   EXTRA_OVERRIDE='KS_DRIVER_NUM_CALLS = 50' ./run.sh build-nvhpc-main/kappa_shear_driver /scratch/.../run
# PROF=nsys runs the exe under nsys (cuda,nvtx trace) -> <rundir>/prof.nsys-rep.
# TOOLCHAIN=intel loads the ifx modules instead of nvhpc.  Records run.info with the two kappa shear clocks:
#   kappa_clock = "(Ocean kappa_shear)": full_convection + calc_kappa_shear_vertex + the copies back to the host,
#                 as in set_diffusivity, so it is the number to compare with the model's timer;
#   vertex_clock = calc_kappa_shear_vertex alone.
set -u
if [ "${TOOLCHAIN:-nvhpc}" = intel ]; then
  module load intel-compiler-llvm/2025.3.2 openmpi/5.0.8 netcdf/4.9.2 2>/dev/null
else
  module load nvidia-hpc-sdk/26.9 openmpi/5.0.8 cuda/12.9.0 netcdf/4.9.2 2>/dev/null
fi
EXE=$(readlink -f "$1"); RUN=$2
D=$(dirname "$(readlink -f "$0")")
rm -rf "$RUN"; mkdir -p "$RUN"
cp -a "$D"/case/. "$RUN"/
[ -n "${EXTRA_OVERRIDE:-}" ] && printf '%b\n' "$EXTRA_OVERRIDE" >> "$RUN/MOM_override"
cd "$RUN"
PRE=""
[ "${PROF:-}" = nsys ] && PRE="nsys profile -t cuda,nvtx -s none --cpuctxsw=none -o prof -f true"
start=$(date +%s.%N)
CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES:-0} mpiexec -n ${NPROCS:-1} $PRE "$EXE" > run.out 2> run.err
rc=$?
end=$(date +%s.%N)
{ echo "exe=$EXE"; echo "toolchain=${TOOLCHAIN:-nvhpc}"; echo "exit=$rc"; echo "nprocs=${NPROCS:-1}"; echo "prof=${PROF:-}"
  echo "wall=$(awk -v a=$start -v b=$end 'BEGIN{printf "%.2f", b-a}')"
  echo "kappa_clock=$(grep -E '^\(Ocean kappa_shear\)' run.out | awk '{print $4}')"
  echo "vertex_clock=$(grep -E '^\(KS vertex\)' run.out | awk '{print $4}')"; } > run.info
cat run.info
exit $rc
