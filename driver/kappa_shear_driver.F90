! This file is part of MOM6, the Modular Ocean Model version 6.
! See the LICENSE file for licensing information.
! SPDX-License-Identifier: Apache-2.0

!> A driver that times the shear-driven mixing calculation (MOM_kappa_shear) in the form in which
!! ACCESS-OM3 calls it, without the rest of the model.
!!
!! The grid, vertical grid, equation of state and kappa-shear parameters are set up from MOM_input, as
!! in initialize_MOM, and the ocean state is read from a MOM6 restart file.  Each call then does what
!! set_diffusivity does inside its "(Ocean kappa_shear)" clock when VERTEX_SHEAR is true: it calls
!! full_convection to get T and S with the static instabilities removed, calls calc_kappa_shear_vertex,
!! and copies the results that the host needs back from the device.  The calls all start from the same
!! state, so they do identical work and give bitwise identical results, which are checked.
!!
!! When VERTEX_SHEAR is false the T-point routine calculate_kappa_shear is called instead, under the same
!! "(KS vertex)" clock and without full_convection, as in set_diffusivity.  The velocities are averaged to
!! tracer points without thickness weighting, which is enough for timing, and each call starts from a zero
!! diffusivity so that the calls still do identical work.  tke_io and kv_io are then at tracer points.
!!
!! Two clocks are reported by the MOM6 clock summary at the end of the run:
!!   "(Ocean kappa_shear)" - the whole of the sequence above, as in set_diffusivity;
!!   "(KS vertex)"        - only the call to calc_kappa_shear_vertex.
!! In nvfortran builds, each of these two clocks also marks an NVTX range with its name, for profilers.
!! A checksum of each output is also written, for comparing the answers of two versions of the code.
!!
!! The driver reads these parameters, in addition to the ones read by the modules that it calls:
!!   KS_DRIVER_RESTART_FILE   the restart file (with u, v, h, Temp, Salt, p_surf_EOS and Kv_shear_Bu),
!!   KS_DRIVER_NUM_CALLS      the number of timed calls,
!!   KS_DRIVER_NUM_WARMUP     the number of calls that are not timed, before the timed ones.
program kappa_shear_driver

use MOM_checksums,            only : hchksum, Bchksum
use MOM_coms,                 only : sum_across_PEs, min_across_PEs, max_across_PEs
use MOM_cpu_clock,            only : cpu_clock_id, cpu_clock_begin, cpu_clock_end
use MOM_cpu_clock,            only : CLOCK_COMPONENT, CLOCK_MODULE, CLOCK_ROUTINE
use MOM_diag_mediator,        only : diag_ctrl, diag_mediator_infrastructure_init, diag_mediator_init
use MOM_diag_mediator,        only : diag_masks_set, diag_set_state_ptrs, set_axes_info, diag_mediator_end
use MOM_diag_mediator,        only : diag_mediator_close_registration
use MOM_debugging,            only : MOM_debugging_init
use MOM_domains,              only : MOM_infra_init, MOM_infra_end, MOM_domains_init, clone_MOM_domain, num_PEs
use MOM_domains,              only : pass_var, pass_vector, CORNER, EAST_FACE, NORTH_FACE
use MOM_dyn_horgrid,          only : dyn_horgrid_type, create_dyn_horgrid, destroy_dyn_horgrid
use MOM_EOS,                  only : EOS_init
use MOM_error_handler,        only : MOM_error, MOM_mesg, FATAL, is_root_pe
use MOM_file_parser,          only : get_param, log_version, param_file_type, close_param_file
use MOM_fixed_initialization, only : MOM_initialize_fixed
use MOM_full_convection,      only : full_convection, full_convection_init, full_convection_CS
use MOM_get_input,            only : get_MOM_input, directories
use MOM_grid,                 only : ocean_grid_type, MOM_grid_init
use MOM_hor_index,            only : hor_index_type, hor_index_init
use MOM_io,                   only : io_infra_init, io_infra_end, MOM_io_init, MOM_read_data
use MOM_kappa_shear,          only : kappa_shear_init, calc_kappa_shear_vertex, Kappa_shear_CS
use MOM_kappa_shear,          only : calculate_kappa_shear, kappa_shear_at_vertex
use MOM_open_boundary,        only : ocean_OBC_type
use MOM_time_manager,         only : time_type, set_time, set_calendar_type, NO_CALENDAR
use MOM_transcribe_grid,      only : copy_dyngrid_to_MOM_grid
use MOM_unit_scaling,         only : unit_scale_type, unit_scaling_init
use MOM_variables,            only : thermo_var_ptrs
use MOM_verticalGrid,         only : verticalGrid_type, verticalGridInit
#ifdef __NVCOMPILER
use nvtx,                     only : nvtxStartRange, nvtxEndRange
#endif

implicit none

#include <MOM_memory.h>
#ifdef STATIC_MEMORY_
#error "The kappa_shear_driver does not support static memory."
#endif
#include "version_variable.h"

character(len=40) :: mdl = "kappa_shear_driver" !< This program's name.

type(param_file_type)    :: param_file !< A structure to parse for run-time parameters.
type(directories)        :: dirs       !< The directories for input and output.
type(time_type)          :: Time       !< The model time, which is not used for anything but registering diagnostics.
type(hor_index_type)     :: HI         !< The horizontal index ranges of the grid.
type(thermo_var_ptrs), target :: tv    !< The thermodynamic variables, here the temperature, salinity and EOS.
type(diag_ctrl),       pointer :: diag => NULL() !< The diagnostics control structure, which is not used for output.
type(full_convection_CS) :: full_conv_CS !< The control structure of the full convection calculation.
type(ocean_grid_type),    pointer :: G => NULL()   !< The ocean's grid structure.
type(dyn_horgrid_type),   pointer :: dG => NULL()  !< The dynamic horizontal grid that the grid is set up from.
type(verticalGrid_type),  pointer :: GV => NULL()  !< The ocean's vertical grid structure.
type(unit_scale_type),    pointer :: US => NULL()  !< A dimensional unit scaling type.
type(ocean_OBC_type),     pointer :: OBC => NULL() !< The open boundary conditions, which are not used.
type(Kappa_shear_CS),     pointer :: KS_CSp => NULL() !< The control structure of the kappa-shear calculation.

! The state of the ocean, as read from the restart file.
real, allocatable, target :: &
  h(:,:,:), &        ! Layer thicknesses [H ~> m or kg m-2]
  u(:,:,:), &        ! Zonal velocity [L T-1 ~> m s-1]
  v(:,:,:), &        ! Meridional velocity [L T-1 ~> m s-1]
  T_f(:,:,:), &      ! Temperature with the static instabilities removed [C ~> degC]
  S_f(:,:,:)         ! Salinity with the static instabilities removed [S ~> ppt]
real, pointer :: p_surf(:,:) => NULL() ! The pressure at the ocean surface [R L2 T-2 ~> Pa]

! The fields that the shear-driven mixing calculation sets, and their values from the first call.
real, allocatable :: &
  kappa_io(:,:,:), &  ! The shear-driven diffusivity at tracer points [H Z T-1 ~> m2 s-1 or Pa s]
  tke_io(:,:,:), &    ! The shear-driven TKE at vertices [Z2 T-2 ~> m2 s-2]
  kv_io(:,:,:), &     ! The shear-driven viscosity at vertices [H Z T-1 ~> m2 s-1 or Pa s]
  kv_start(:,:,:), &  ! The viscosity at vertices from the restart file, which is set before each call
                      ! [H Z T-1 ~> m2 s-1 or Pa s]
  kappa_ref(:,:,:), & ! The first call's kappa_io [H Z T-1 ~> m2 s-1 or Pa s]
  tke_ref(:,:,:), &   ! The first call's tke_io [Z2 T-2 ~> m2 s-2]
  kv_ref(:,:,:)       ! The first call's kv_io [H Z T-1 ~> m2 s-1 or Pa s]
real, allocatable :: &
  u_h(:,:,:), &       ! The zonal velocity at tracer points, for the T-point calculation [L T-1 ~> m s-1]
  v_h(:,:,:)          ! The meridional velocity at tracer points, for the T-point calculation [L T-1 ~> m s-1]

character(len=240) :: restart_file ! The restart file to read the state from.
real    :: dt            ! The time step of the diabatic processes, as used by set_diffusivity [T ~> s]
real    :: dt_slow       ! The time step of the dynamics, which is the default for dt [T ~> s]
real    :: Kd_smooth     ! A diffusivity used to fill massless layers [H Z T-1 ~> m2 s-1 or kg m-1 s-1]
real    :: kappa_dt_fill ! Kd_smooth times dt [H Z ~> m2 or kg m-1]
real    :: t_call        ! The wall-clock time of one call [s]
real    :: t_min         ! The shortest wall-clock time of a call [s]
real    :: t_max         ! The longest wall-clock time of a call [s]
real    :: t_sum         ! The total wall-clock time of the timed calls [s]
logical :: use_conT_absS ! If true, T and S are conservative temperature and absolute salinity.
logical :: symmetric     ! If true, the grid uses symmetric memory.
logical :: KS_vertex     ! If true, kappa shear is calculated at vertices, otherwise at tracer points.
integer :: n_calls       ! The number of timed calls.
integer :: n_warmup      ! The number of calls before the timed ones.
integer :: n_wet         ! The number of vertices with ocean around them on this PE.
integer :: n_diff        ! The number of values that differ from those of the first call.
integer :: n_diff_tot    ! The number of values that differ from those of the first call in all calls.
integer :: isd, ied, jsd, jed, nz, i, j, K, n
integer :: n_loc         ! The number of wet columns of the kernel's grid on this PE.
integer :: n_wet_min     ! The smallest number of wet columns on a PE.
integer :: n_wet_max     ! The largest number of wet columns on a PE.
integer :: n_wet_tot     ! The number of wet columns on all PEs.
integer :: n_mix3        ! The number of wet columns on all PEs where the largest Kv exceeds 1e-3 m2 s-1.
integer :: n_mix2        ! The number of wet columns on all PEs where the largest Kv exceeds 1e-2 m2 s-1.
real    :: kv_col_max    ! The largest viscosity in a column [m2 s-1]
logical :: wet           ! True if a column is wet.
integer :: isdk, iedk, jsdk, jedk ! The data domain of the arrays of tke_io and kv_io (vertices or tracer points)
integer :: isk, iek, jsk, jek     ! The computational domain of the arrays of tke_io and kv_io
integer(kind=8) :: count_0, count_1, count_rate ! Values of the system clock.
integer :: id_clock_ocean, id_clock_kappaShear, id_clock_vertex

call MOM_infra_init() ; call io_infra_init()
id_clock_ocean = cpu_clock_id('Ocean', grain=CLOCK_COMPONENT)
call cpu_clock_begin(id_clock_ocean)

call get_MOM_input(param_file, dirs)
call set_calendar_type(NO_CALENDAR)
Time = set_time(0, 0)

call unit_scaling_init(param_file, US)

! Set up the grid in the way that initialize_MOM does, with the same parameters.
symmetric = .false.
#ifdef SYMMETRIC_MEMORY_
symmetric = .true.
#endif
allocate(G)
call MOM_domains_init(G%Domain, param_file, symmetric=symmetric, domain_name="MOM_in", US=US)
call MOM_debugging_init(param_file)
call diag_mediator_infrastructure_init()
call MOM_io_init(param_file)
call hor_index_init(G%Domain, HI, param_file, local_indexing=.true.)
call create_dyn_horgrid(dG, HI)
call clone_MOM_domain(G%Domain, dG%Domain)
call MOM_grid_init(G, param_file, US, HI)
call MOM_initialize_fixed(dG, US, OBC, param_file)
call copy_dyngrid_to_MOM_grid(dG, G, US)
call destroy_dyn_horgrid(dG)

call verticalGridInit(param_file, GV, US)
if (.not.GV%Boussinesq) call MOM_error(FATAL, "kappa_shear_driver: Only Boussinesq configurations are supported.")

call log_version(param_file, mdl, version, "")
call get_param(param_file, mdl, "KS_DRIVER_RESTART_FILE", restart_file, &
               "The restart file that the temperature, salinity, thickness, velocities, surface "//&
               "pressure and viscosity at vertices are read from.", default="INPUT/MOM.res.nc")
call get_param(param_file, mdl, "KS_DRIVER_NUM_CALLS", n_calls, &
               "The number of timed calls to the shear-driven mixing calculation.", default=20)
call get_param(param_file, mdl, "KS_DRIVER_NUM_WARMUP", n_warmup, &
               "The number of calls to the shear-driven mixing calculation before the timed ones, "//&
               "which include the one-time costs of the first call.", default=1)
call get_param(param_file, "MOM", "DT", dt_slow, "The (baroclinic) dynamics time step.", &
               units="s", scale=US%s_to_T, fail_if_missing=.true.)
call get_param(param_file, "MOM", "DT_THERM", dt, "The thermodynamic and tracer advection time step.", &
               units="s", default=US%T_to_s*dt_slow, scale=US%s_to_T)
call get_param(param_file, "MOM", "USE_CONTEMP_ABSSAL", use_conT_absS, &
               "If true, the prognostics T & S are conservative temperature and absolute salinity.", &
               default=.false.)
call get_param(param_file, "MOM_set_diffusivity", "KD_SMOOTH", Kd_smooth, &
               "A diapycnal diffusivity that is used to interpolate more sensible values of T & S "//&
               "into thin layers.", units="m2 s-1", default=1.0e-6, scale=GV%m2_s_to_HZ_T)
kappa_dt_fill = Kd_smooth * dt

! Set up the thermodynamics and read the state.
isd = G%isd ; ied = G%ied ; jsd = G%jsd ; jed = G%jed ; nz = GV%ke
KS_vertex = kappa_shear_at_vertex(param_file)
isdk = G%IsdB ; iedk = G%IedB ; jsdk = G%JsdB ; jedk = G%JedB
isk = G%IscB ; iek = G%IecB ; jsk = G%JscB ; jek = G%JecB
if (.not.KS_vertex) then
  isdk = isd ; iedk = ied ; jsdk = jsd ; jedk = jed
  isk = G%isc ; iek = G%iec ; jsk = G%jsc ; jek = G%jec
endif
allocate(tv%eqn_of_state)
call EOS_init(param_file, tv%eqn_of_state, US, use_conT_absS)
tv%T_is_conT = use_conT_absS ; tv%S_is_absS = use_conT_absS
allocate(tv%T(isd:ied,jsd:jed,nz), source=0.0)
allocate(tv%S(isd:ied,jsd:jed,nz), source=0.0)
allocate(h(isd:ied,jsd:jed,nz), source=0.0)
allocate(u(G%IsdB:G%IedB,jsd:jed,nz), source=0.0)
allocate(v(isd:ied,G%JsdB:G%JedB,nz), source=0.0)
allocate(p_surf(isd:ied,jsd:jed), source=0.0)
allocate(T_f(isd:ied,jsd:jed,nz), source=0.0)
allocate(S_f(isd:ied,jsd:jed,nz), source=0.0)
allocate(kappa_io(isd:ied,jsd:jed,nz+1), source=0.0)
allocate(tke_io(isdk:iedk,jsdk:jedk,nz+1), source=0.0)
allocate(kv_io(isdk:iedk,jsdk:jedk,nz+1), source=0.0)
allocate(kv_start(isdk:iedk,jsdk:jedk,nz+1), source=0.0)
allocate(kappa_ref(isd:ied,jsd:jed,nz+1), source=0.0)
allocate(tke_ref(isdk:iedk,jsdk:jedk,nz+1), source=0.0)
allocate(kv_ref(isdk:iedk,jsdk:jedk,nz+1), source=0.0)

call MOM_read_data(restart_file, "Temp", tv%T(:,:,:), G%Domain, timelevel=1, scale=US%degC_to_C)
call MOM_read_data(restart_file, "Salt", tv%S(:,:,:), G%Domain, timelevel=1, scale=US%ppt_to_S)
call MOM_read_data(restart_file, "h", h(:,:,:), G%Domain, timelevel=1, scale=GV%m_to_H)
call MOM_read_data(restart_file, "u", u(:,:,:), G%Domain, timelevel=1, position=EAST_FACE, scale=US%m_s_to_L_T)
call MOM_read_data(restart_file, "v", v(:,:,:), G%Domain, timelevel=1, position=NORTH_FACE, scale=US%m_s_to_L_T)
call MOM_read_data(restart_file, "p_surf_EOS", p_surf(:,:), G%Domain, timelevel=1, scale=US%Pa_to_RL2_T2)
if (KS_vertex) call MOM_read_data(restart_file, "Kv_shear_Bu", kv_start(:,:,:), G%Domain, timelevel=1, &
                                  position=CORNER, scale=GV%m2_s_to_HZ_T)
call pass_var(tv%T, G%Domain) ; call pass_var(tv%S, G%Domain) ; call pass_var(h, G%Domain)
call pass_var(p_surf, G%Domain) ; call pass_vector(u, v, G%Domain)
if (KS_vertex) call pass_var(kv_start, G%Domain, position=CORNER)

if (.not.KS_vertex) then
  allocate(u_h(isd:ied,jsd:jed,nz), source=0.0)
  allocate(v_h(isd:ied,jsd:jed,nz), source=0.0)
  do K=1,nz ; do j=G%jsc,G%jec ; do i=G%isc,G%iec
    u_h(i,j,K) = 0.5*(u(i-1,j,K) + u(i,j,K))
    v_h(i,j,K) = 0.5*(v(i,j-1,K) + v(i,j,K))
  enddo ; enddo ; enddo
endif

! Set up the diagnostics infrastructure that kappa_shear_init needs to register its diagnostics.  None of
! them are requested in the diag_table, so they are not calculated.
allocate(diag)
call diag_mediator_init(G, GV, US, nz, param_file, diag, doc_file_dir=dirs%output_directory)
call diag_masks_set(G, nz, diag)
call diag_set_state_ptrs(h, tv, diag)
call set_axes_info(G, GV, US, param_file, diag)

if (.not.kappa_shear_init(Time, G, GV, US, param_file, diag, KS_CSp)) &
  call MOM_error(FATAL, "kappa_shear_driver: USE_JACKSON_PARAM must be true.")
call full_convection_init(param_file, full_conv_CS)
call diag_mediator_close_registration(diag)
call close_param_file(param_file)

! Put the fields that the calculation uses on the device, as they are in the model.
!$omp target enter data map(to: G)
!$omp target enter data map(to: G%mask2dT, G%mask2dCu, G%mask2dCv, G%mask2dBu, G%Coriolis2Bu, G%bathyT)
!$omp target enter data map(to: GV, GV%Rlay, GV%g_prime)
!$omp target enter data map(to: US)
!$omp target enter data map(to: tv, tv%T, tv%S, tv%eqn_of_state)
!$omp target enter data map(to: h, u, v, p_surf, kv_io)
!$omp target enter data map(to: u_h, v_h) if (.not.KS_vertex)
!$omp target enter data map(alloc: T_f, S_f, kappa_io, tke_io)

n_wet = 0
do j=G%jsc,G%jec ; do i=G%isc,G%iec
  if (G%mask2dT(i,j) > 0.0) n_wet = n_wet + 1
enddo ; enddo
if (is_root_pe()) then
  write(*,'(/,"kappa_shear_driver: ",i0," x ",i0," x ",i0," grid on ",i0," PE(s); ",i0," wet columns on the root")') &
        G%HI%niglobal, G%HI%njglobal, nz, num_PEs(), n_wet
  write(*,'("kappa_shear_driver: ",i0," warm-up and ",i0," timed calls, dt = ",es12.5," s")') &
        n_warmup, n_calls, US%T_to_s*dt
endif

id_clock_kappaShear = cpu_clock_id('(Ocean kappa_shear)', grain=CLOCK_MODULE)
id_clock_vertex = cpu_clock_id('(KS vertex)', grain=CLOCK_ROUTINE)

t_min = huge(t_min) ; t_max = 0.0 ; t_sum = 0.0 ; n_diff_tot = 0
call system_clock(count_rate=count_rate)
do n=1,n_warmup+n_calls
  ! Start each call from the same viscosities at vertices.
  kv_io(:,:,:) = kv_start(:,:,:)
  !$omp target update to(kv_io)
  if (.not.KS_vertex) kappa_io(:,:,:) = 0.0
  !$omp target update to(kappa_io) if (.not.KS_vertex)

  call system_clock(count_0)
  if (n > n_warmup) call clock_begin(id_clock_kappaShear, '(Ocean kappa_shear)')
  if (KS_vertex) call full_convection(G, GV, US, h, tv, T_f, S_f, p_surf, kappa_dt_fill, full_conv_CS, halo=1)
  if (n > n_warmup) call clock_begin(id_clock_vertex, '(KS vertex)')
  if (KS_vertex) then
    call calc_kappa_shear_vertex(u, v, h, T_f, S_f, tv, p_surf, kappa_io, tke_io, kv_io, dt, G, GV, US, KS_CSp)
  else
    call calculate_kappa_shear(u_h, v_h, h, tv, p_surf, kappa_io, tke_io, kv_io, dt, G, GV, US, KS_CSp)
  endif
  if (n > n_warmup) call clock_end(id_clock_vertex)
  !$omp target update from(kv_io)
  !$omp target update from(kappa_io, tke_io)
  if (n > n_warmup) call clock_end(id_clock_kappaShear)
  call system_clock(count_1)

  if (n == 1) then
    kappa_ref(:,:,:) = kappa_io(:,:,:) ; tke_ref(:,:,:) = tke_io(:,:,:) ; kv_ref(:,:,:) = kv_io(:,:,:)
  else
    n_diff = 0
    do K=1,nz+1
      do j=G%jsc,G%jec ; do i=G%isc,G%iec
        if (kappa_io(i,j,K) /= kappa_ref(i,j,K)) n_diff = n_diff + 1
      enddo ; enddo
      do j=jsk,jek ; do i=isk,iek
        if (tke_io(i,j,K) /= tke_ref(i,j,K)) n_diff = n_diff + 1
        if (kv_io(i,j,K) /= kv_ref(i,j,K)) n_diff = n_diff + 1
      enddo ; enddo
    enddo
    n_diff_tot = n_diff_tot + n_diff
  endif

  if (n > n_warmup) then
    t_call = real(count_1 - count_0) / real(count_rate)
    t_min = min(t_min, t_call) ; t_max = max(t_max, t_call) ; t_sum = t_sum + t_call
  endif
enddo

if (is_root_pe()) then
  write(*,'("kappa_shear_driver: wall-clock time per call [s]: min ",f10.6,", mean ",f10.6,", max ",f10.6)') &
        t_min, t_sum / real(max(n_calls, 1)), t_max
  if (n_diff_tot == 0) then
    write(*,'("kappa_shear_driver: all ",i0," calls gave results identical to those of the first call")') &
          n_warmup + n_calls
  else
    write(*,'("kappa_shear_driver: WARNING, ",i0," values differ from those of the first call")') n_diff_tot
  endif
endif
! Count the columns that the calculation works on, and how many of them have strong mixing.
n_loc = 0 ; n_mix3 = 0 ; n_mix2 = 0
do j=jsk,jek ; do i=isk,iek
  if (KS_vertex) then ; wet = (G%mask2dBu(i,j) > 0.0) ; else ; wet = (G%mask2dT(i,j) > 0.0) ; endif
  if (wet) then
    n_loc = n_loc + 1
    kv_col_max = 0.0
    do K=1,nz+1 ; kv_col_max = max(kv_col_max, kv_io(i,j,K)) ; enddo
    kv_col_max = kv_col_max * GV%HZ_T_to_m2_s
    if (kv_col_max > 1.0e-3) n_mix3 = n_mix3 + 1
    if (kv_col_max > 1.0e-2) n_mix2 = n_mix2 + 1
  endif
enddo ; enddo
n_wet_tot = n_loc ; n_wet_min = n_loc ; n_wet_max = n_loc
call sum_across_PEs(n_wet_tot) ; call sum_across_PEs(n_mix3) ; call sum_across_PEs(n_mix2)
call min_across_PEs(n_wet_min) ; call max_across_PEs(n_wet_max)
if (is_root_pe()) then
  write(*,'("kappa_shear_driver: columns ",i0," wet, ",i0," per PE at least and ",i0," at most; ",i0,'//&
          '" with Kv above 1e-3 and ",i0," above 1e-2 m2 s-1")') n_wet_tot, n_wet_min, n_wet_max, n_mix3, n_mix2
endif
call hchksum(kappa_io, "kappa_shear_driver kappa_io", G%HI, unscale=GV%HZ_T_to_m2_s)
if (KS_vertex) then
  call Bchksum(tke_io, "kappa_shear_driver tke_io", G%HI, unscale=US%Z_to_m**2*US%s_to_T**2)
  call Bchksum(kv_io, "kappa_shear_driver kv_io", G%HI, unscale=GV%HZ_T_to_m2_s)
else
  call hchksum(tke_io, "kappa_shear_driver tke_io", G%HI, unscale=US%Z_to_m**2*US%s_to_T**2)
  call hchksum(kv_io, "kappa_shear_driver kv_io", G%HI, unscale=GV%HZ_T_to_m2_s)
endif

!$omp target exit data map(release: T_f, S_f, kappa_io, tke_io)
!$omp target exit data map(release: u_h, v_h) if (.not.KS_vertex)
!$omp target exit data map(release: h, u, v, p_surf, kv_io)
!$omp target exit data map(release: tv%eqn_of_state, tv%S, tv%T, tv)
!$omp target exit data map(release: US)
!$omp target exit data map(release: GV%g_prime, GV%Rlay, GV)
!$omp target exit data map(release: G%bathyT, G%Coriolis2Bu, G%mask2dBu, G%mask2dCv, G%mask2dCu, G%mask2dT)
!$omp target exit data map(release: G)

call cpu_clock_end(id_clock_ocean)
call diag_mediator_end(Time, diag, end_diag_manager=.true.)
call MOM_infra_end() ; call io_infra_end()

contains

!> Start a CPU clock and, in nvfortran builds, an NVTX range with the clock's name.
subroutine clock_begin(id, name)
  integer,          intent(in) :: id   !< The handle of the clock
  character(len=*), intent(in) :: name !< The name of the clock, used for the NVTX range

  call cpu_clock_begin(id)
#ifdef __NVCOMPILER
  call nvtxStartRange(name)
#endif
end subroutine clock_begin

!> End the NVTX range that clock_begin started, in nvfortran builds, and the CPU clock.
subroutine clock_end(id)
  integer, intent(in) :: id !< The handle of the clock

#ifdef __NVCOMPILER
  call nvtxEndRange()
#endif
  call cpu_clock_end(id)
end subroutine clock_end

end program kappa_shear_driver
