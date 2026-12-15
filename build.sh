#!/bin/bash
# Usage: build.sh <intel|oneapi|nvhpc> [<label> [<MOM6 source dir>]]
# Builds driver/kappa_shear_driver.F90 with the MOM6 source in <MOM6 source dir> (default: the
# src/MOM6 that this directory belongs to) into build-<toolchain>-<label>/kappa_shear_driver.
# The flags are those of the benchmark_ALE-kappa builds: ifx -O3 (default -march=znver4), and nvfortran -O4 with
# OpenMP offload (-mp=gpu -stdpar=gpu) for the GPU.  Only the modules that the driver uses, directly or
# through other modules (about 150 of the 320 source files), are compiled.  Running this script again after
# editing the source only recompiles the files that changed and what depends on them.
# The driver source is not in the MOM6 tree, so the same driver builds with any worktree whose public
# kappa_shear interfaces it matches.
set -euo pipefail
MARCH=${MARCH:-znver4}        # The ifx -march target.
GPU_CC=${GPU_CC:-}            # Optional nvfortran GPU target(s), e.g. cc89; empty auto-targets the local GPU.
TC=${1:?"usage: build.sh <intel|oneapi|nvhpc> [<label> [<MOM6 source dir>]]"}
LABEL=${2:-main}
D=$(dirname "$(readlink -f "$0")")
SRC=$(readlink -f "${3:-$D/../../src/MOM6}")
FMS=$(readlink -f "$D/../../shared/fms")
B=$D/build-$TC-$LABEL

load_env() {
  local rc=0
  set +eu
  if ! declare -F spack >/dev/null 2>&1; then
    . "${SPACK_ROOT:-$HOME/spack}/share/spack/setup-env.sh"
  fi
  if ! declare -F load_netcdf >/dev/null 2>&1; then
    eval "$(bash -ic 'declare -f load_netcdf' 2>/dev/null)"
  fi
  if ! declare -F load_netcdf >/dev/null 2>&1; then
    echo "build.sh: could not load load_netcdf function from ~/.bashrc" >&2
    set -eu
    return 1
  fi
  spack unload --all 2>/dev/null || true
  [ -z "${LD_LIBRARY_PATH:-}" ] && unset LD_LIBRARY_PATH
  [ -z "${LIBRARY_PATH:-}" ] && unset LIBRARY_PATH
  load_netcdf "$@" || rc=$?
  set -eu
  return $rc
}

case $TC in
  intel|oneapi)
    load_env oneapi 2026
    FMS_BUILD=${FMS_BUILD:-$FMS/build-ifx}
    CONF=(FC=ifx CC=icx "CFLAGS=-g -O2" PYTHON=python
          "FCFLAGS=-g -O3 -march=$MARCH -qno-opt-dynamic-align -fp-model source -I$FMS_BUILD"
          "LDFLAGS=-L$FMS_BUILD") ;;
  nvhpc)
    load_env nvhpc 26.11
    FMS_BUILD=${FMS_BUILD:-$FMS/build}
    GPU_OPT="mem:separate${GPU_CC:+,$GPU_CC}"
    CONF=(FC=nvfortran CC=nvc "CFLAGS=-g -O2" PYTHON=python
          "FCFLAGS=-O4 -Mnovect -Mnofma -acc=gpu -mp=gpu -gpu=$GPU_OPT -Minline=flux_elem,flux_elem_OBC,ratio_max -Minfo=accel,mp -stdpar=gpu -I$FMS_BUILD"
          "LDFLAGS=-cudalib=nvtx -acc=gpu -mp=gpu${GPU_CC:+ -gpu=$GPU_CC} -L$FMS_BUILD") ;;
  *) echo "toolchain must be intel, oneapi, or nvhpc" >&2 ; exit 2 ;;
esac

# The configure script finds the driver relative to <source>/config_src/drivers.
DRV=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$D/driver" "$SRC/config_src/drivers")

mkdir -p "$B" ; cd "$B"
if [ ! -f Makefile ]; then
  # Generate the configure script from a copy of the source's ac/ directory, to leave the source tree alone.
  rm -rf ac-copy ; cp -a "$SRC/ac" ac-copy
  ( cd ac-copy && aclocal && autoconf -o "$B/configure" ) > autoconf.log 2>&1 || { tail -30 autoconf.log ; exit 1 ; }
  ./configure --config-cache --srcdir="$SRC" --with-driver="$DRV" "${CONF[@]}" > configure.log 2>&1 \
    || { tail -30 configure.log ; exit 1 ; }
fi
make -j "${NJOBS:-${PBS_NCPUS:-8}}" kappa_shear_driver 2>&1 | tee -a make.log | grep -v "^ *$" | tail -${TAIL:-5}
ls -la "$B/kappa_shear_driver"
