# `kappa_shear_om3`

A standalone driver and test case for benchmarking and validating MOM6's shear-driven mixing parameterization (`MOM_kappa_shear`) in the configuration used by ACCESS-OM3 100 km (`360 × 324 × 75` grid, `VERTEX_SHEAR = True`), without running the rest of the ocean model.

Each timed call runs the same sequence performed inside `set_diffusivity`'s `(Ocean kappa_shear)` clock:
1. `full_convection` (removes static instabilities from `T` and `S`)
2. `calc_kappa_shear_vertex` (computes shear-driven diffusivity and TKE)
3. Host copy-back of the outputs needed on the CPU (on GPU builds)

All calls start from the same restart state so they do identical work, verify bitwise reproducibility across calls, and print timing clocks and output checksums.

## Prerequisites

- **Git** and **Git LFS** (required to fetch the NetCDF input files in `case/INPUT/`, ~485 MB total)
- **Build tools**: `autoconf`, `aclocal`, `make`, `python3` (available as `python`)
- **Compiler, MPI, and NetCDF (C + Fortran) stack**:
  - **GPU (`nvhpc`)**: NVIDIA HPC SDK (`nvfortran`, `nvc`), OpenMPI, NetCDF-C, NetCDF-Fortran, and an NVIDIA GPU (`nvidia-smi -L`). Optional: Nsight Systems (`nsys`) for profiling.
  - **CPU (`intel` / `oneapi`)**: Intel oneAPI (`ifx`, `icx`), OpenMPI, NetCDF-C, NetCDF-Fortran.

## Cloning and Embedding in `MOM6-examples`

The scripts assume this repository lives inside `MOM6-examples/ocean_only/kappa_shear_om3` so that `../..` resolves to the `MOM6-examples` root (using `../../src/MOM6` for the MOM6 source and `../../shared/fms` for pre-built FMS libraries).

### 1. Clone `MOM6-examples` (if you do not already have it)

```bash
git clone https://github.com/mom6-gpu/MOM6-examples.git
cd MOM6-examples
git submodule update --init src/MOM6 src/FMS2
```

> If you are testing a specific MOM6 fork or branch, check it out inside `src/MOM6` (or pass any separate MOM6 checkout/worktree path as the 3rd argument to `build.sh` / `test.sh`).

### 2. Clone `kappa_shear_om3` into `ocean_only/`

Ensure Git LFS is enabled so the NetCDF inputs in `case/INPUT/` (`MOM.res.nc`, `ocean_hgrid.nc`, `topog.nc`) are downloaded rather than left as LFS pointer files:

```bash
git lfs install
cd ocean_only
git clone git@github.com:edoyango/kappa_shear_om3.git
cd kappa_shear_om3
```

If you cloned before enabling Git LFS, fetch the input files with:

```bash
git lfs pull
```

You should now have the following layout:

```text
MOM6-examples/
├── src/
│   ├── MOM6/                     # default MOM6 source (../../src/MOM6)
│   └── FMS2/                     # FMS2 source
├── shared/
│   └── fms/
│       ├── build/                # FMS2 build for nvhpc
│       └── build-ifx/            # FMS2 build for intel/oneapi
└── ocean_only/
    └── kappa_shear_om3/          # this repository
        ├── build.sh
        ├── run.sh
        ├── test.sh
        ├── driver/
        │   └── kappa_shear_driver.F90
        └── case/
            ├── MOM_input
            ├── MOM_override
            ├── diag_table
            ├── input.nml
            └── INPUT/
                ├── MOM.res.nc
                ├── ocean_hgrid.nc
                └── topog.nc
```

## Building FMS (`../../shared/fms`)

`build.sh` links against an already-built `libFMS.a` (and its `.mod` files). By default:
- `nvhpc` looks in `../../shared/fms/build`
- `intel` / `oneapi` looks in `../../shared/fms/build-ifx`

You can override this path at build time with `FMS_BUILD=/path/to/fms/build`.

To build `FMS2` inside `MOM6-examples/shared/fms` for each toolchain:

### NVHPC (GPU)

```bash
# Load your NVHPC + OpenMPI + NetCDF environment first, e.g.:
# load_netcdf nvhpc 26.11

cd /path/to/MOM6-examples/shared/fms
make -j 8 BUILD=build CODEBASE=../../src/FMS2 \
  CC=nvc FC=nvfortran \
  FCFLAGS="-mp=gpu -acc=gpu -gpu=mem:separate -O1 -Mnofma -Mnovect"
```

### Intel oneAPI (CPU)

```bash
# Load your Intel oneAPI + OpenMPI + NetCDF environment first, e.g.:
# load_netcdf oneapi 2026

cd /path/to/MOM6-examples/shared/fms
make -j 8 BUILD=build-ifx CODEBASE=../../src/FMS2 \
  CC=icx FC=ifx \
  FCFLAGS="-O3 -march=znver4 -fp-model source"
```

> Adjust `-march=znver4` to match your CPU architecture (for example, `-march=cascadelake`, `-march=sapphirerapids`, or `-march=native`).

## Adapting the Scripts to Your Own Machine

As currently configured, `build.sh` and `run.sh` set up the compiler/MPI/NetCDF environment by sourcing Spack (`~/spack/share/spack/setup-env.sh`) and calling a `load_netcdf` shell function defined in `~/.bashrc`:
- `nvhpc` calls `load_netcdf nvhpc 26.11`
- `intel` / `oneapi` calls `load_netcdf oneapi 2026`

To run on a different machine:

1. **Environment setup**: Edit the `load_env` function and the `case` block in `build.sh` and `run.sh` to match how compilers, MPI, and NetCDF are loaded on your system (e.g., `module load ...` on an HPC cluster, `source /opt/intel/oneapi/setvars.sh`, or a different Spack spec/version).
   - Ensure `mpifort`, `mpicc`, `mpiexec`, `nf-config`, and `nc-config` are on `PATH`, and that NetCDF/compiler shared libraries are on `LD_LIBRARY_PATH`.
2. **Architecture & GPU flags** (no script edits needed—can be set via environment variables):
   - `MARCH`: `ifx` `-march` target (default: `znver4`).
   - `GPU_CC`: `nvfortran` GPU compute capability, e.g. `cc80`, `cc89`, `cc90`, or `cc70,cc80,cc90` (default: empty, which auto-targets the local GPU).
   - `FMS_BUILD`: Path to the directory containing `libFMS.a` and FMS `.mod` files (defaults: `../../shared/fms/build` for `nvhpc`, `../../shared/fms/build-ifx` for `intel`/`oneapi`).
   - `NJOBS`: Parallel `make` jobs (default: `${PBS_NCPUS:-8}`).
   - `NPROCS`: MPI ranks for `run.sh` / `test.sh` (defaults in `test.sh`: `1` for `nvhpc`, `8` for `intel`/`oneapi`).

## Usage

### Build and run in one step (`test.sh`)

```bash
# GPU build + 1-rank run
./test.sh nvhpc

# CPU build + 8-rank run (intel and oneapi are equivalent)
./test.sh intel
# or: ./test.sh oneapi
```

Only the ~150 MOM6 modules used by the driver are compiled. Subsequent runs recompile only modified files and their dependents.

#### Common options

```bash
# Quick smoke test with 2 timed calls instead of the default 20
EXTRA_OVERRIDE='#override KS_DRIVER_NUM_CALLS = 2' ./test.sh nvhpc

# Test against a separate MOM6 git worktree with a distinct label
./test.sh nvhpc my-opt /path/to/MOM6-worktree

# Profile the GPU run with Nsight Systems (writes <RUNDIR>/prof.nsys-rep)
PROF=nsys ./test.sh nvhpc

# Override CPU architecture, GPU target, rank count, or run directory
MARCH=sapphirerapids NPROCS=16 RUNDIR=/tmp/ks-run ./test.sh intel
GPU_CC=cc90 ./test.sh nvhpc
```

> Note: Parameters already defined in `case/MOM_input` (such as `KS_DRIVER_NUM_CALLS`, `KS_DRIVER_NUM_WARMUP`, `VERTEX_SHEAR`, `MAX_RINO_IT`) require `#override ` in `EXTRA_OVERRIDE`.

### Build only (`build.sh`)

```bash
./build.sh <intel|oneapi|nvhpc> [<label> [<MOM6 source dir>]]
```

Produces `build-<toolchain>-<label>/kappa_shear_driver` (default label: `main`).

To force a clean reconfigure (for example after changing `MARCH`, `GPU_CC`, or `FMS_BUILD`), remove the build directory first:

```bash
rm -rf build-nvhpc-main
./build.sh nvhpc
```

### Run only (`run.sh`)

```bash
# GPU run (default TOOLCHAIN=nvhpc, NPROCS=1)
./run.sh build-nvhpc-main/kappa_shear_driver run-nvhpc-main

# CPU run
TOOLCHAIN=intel NPROCS=8 ./run.sh build-intel-main/kappa_shear_driver run-intel-main
```

`run.sh` replaces `<rundir>` with a fresh copy of `case/`, appends `EXTRA_OVERRIDE` (if set) to `MOM_override`, executes the binary via `mpiexec`, and writes `run.out`, `run.err`, and `run.info` inside `<rundir>`.

## Reading the Output

`test.sh` prints a summary from `run.info`, `run.out`, and `run.err`:

- **`(Ocean kappa_shear)` (`kappa_clock`)**: Total time across timed calls for `full_convection` + `calc_kappa_shear_vertex` + host copy-back (directly comparable to MOM6's `(Ocean kappa_shear)` timer).
- **`(KS vertex)` (`vertex_clock`)**: Time spent in `calc_kappa_shear_vertex` alone.
- **Checksums (`kappa_io`, `tke_io`, `kv_io`)**: Bitwise checksums of the final outputs for comparing two code versions. Note that `nvhpc` (1 PE) and `intel` (8 PEs) may differ slightly in floating-point rounding or domain decomposition; compare checksums between builds using the same toolchain and rank count when verifying bitwise invariance.
