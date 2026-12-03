# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
if(NOT CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux"
    OR NOT CMAKE_HOST_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$"
    OR CMAKE_CROSSCOMPILING)
  message(FATAL_ERROR "Build the guest in a native aarch64 Fedora Linux builder. See guest/README.md.")
endif()

set(VENUS_GUEST_GPU "none" CACHE STRING "Guest GPU profile (none, nvidia, amd, intel, multi, multi-open, nouveau)")
set_property(CACHE VENUS_GUEST_GPU PROPERTY STRINGS none nvidia amd intel multi multi-open nouveau)
set(VENUS_GUEST_MESA_PREFIX "/usr" CACHE PATH "Linux prefix for the RADV and ANV ICD libraries and manifests")
set(VENUS_GUEST_NVK_ARCHIVE "" CACHE FILEPATH "Local Mesa 26.2.6 release archive for NVK (optional)")
set(VENUS_GUEST_LINUX_SOURCE "" CACHE PATH "Local clean Linux Git checkout at v7.3.7 (optional)")
set(VENUS_GUEST_LINUX_ARCHIVE "" CACHE FILEPATH "Local kernel.org Linux 7.3.7 .tar.xz (optional)")
set(VENUS_GUEST_MODULE_KEY "" CACHE FILEPATH "Private RSA signing key and certificate in a combined PEM")
set(VENUS_GUEST_NVIDIA_INSTALLER "" CACHE FILEPATH "Local NVIDIA-Linux-aarch64-620.85.02.run")
set(VENUS_GUEST_NVIDIA_OPEN_ARCHIVE "" CACHE FILEPATH "Local source archive of NVIDIA open kernel modules 620.85.02")
set(VENUS_GUEST_NVIDIA_SHA256 "877d18c040c4a02246ef0a58df343dc606a3593adb9fc342bc49e6fd36f8bdf2")
option(VENUS_GUEST_EXTERNAL_NVIDIA "Build the guest for first-launch NVIDIA driver provisioning" OFF)
if(VENUS_GUEST_EXTERNAL_NVIDIA AND NOT VENUS_GUEST_GPU MATCHES "^(nvidia|multi)$")
  message(FATAL_ERROR "VENUS_GUEST_EXTERNAL_NVIDIA requires the nvidia or multi guest profile.")
endif()
option(VENUS_GUEST_DOWNLOAD_NVIDIA "Download the pinned NVIDIA installer" OFF)
set(VENUS_GUEST_SOURCE_DATE_EPOCH "1793966400" CACHE STRING "Unix timestamp used for guest builds")
set(VENUS_GUEST_VRAM_SIZE_MIB "24576" CACHE STRING "VRAM scratch capacity in MiB")
include(ProcessorCount)
ProcessorCount(guest_processors)
if(NOT guest_processors)
  set(guest_processors 1)
endif()
set(VENUS_GUEST_JOBS "${guest_processors}" CACHE STRING "Parallel Linux kernel build jobs")

if(NOT VENUS_GUEST_GPU MATCHES "^(none|nvidia|amd|intel|multi|multi-open|nouveau)$")
  message(FATAL_ERROR "VENUS_GUEST_GPU must be none, nvidia, amd, intel, multi, multi-open or nouveau.")
endif()
foreach(value VENUS_GUEST_JOBS VENUS_GUEST_SOURCE_DATE_EPOCH VENUS_GUEST_VRAM_SIZE_MIB)
  if(NOT "${${value}}" MATCHES "^[1-9][0-9]*$")
    message(FATAL_ERROR "${value} must be a positive integer")
  endif()
endforeach()
foreach(path VENUS_GUEST_LINUX_SOURCE VENUS_GUEST_LINUX_ARCHIVE VENUS_GUEST_MODULE_KEY VENUS_GUEST_NVIDIA_INSTALLER VENUS_GUEST_NVIDIA_OPEN_ARCHIVE)
  if(${path} AND NOT EXISTS "${${path}}")
    message(FATAL_ERROR "${path} does not exist: ${${path}}")
  endif()
endforeach()

if(VENUS_GUEST_GPU MATCHES "^(nvidia|multi)$")
  if(VENUS_GUEST_NVIDIA_INSTALLER AND VENUS_GUEST_DOWNLOAD_NVIDIA)
    message(FATAL_ERROR "Choose a local NVIDIA installer or enable VENUS_GUEST_DOWNLOAD_NVIDIA.")
  endif()
  if(NOT VENUS_GUEST_NVIDIA_INSTALLER AND NOT VENUS_GUEST_DOWNLOAD_NVIDIA)
    message(FATAL_ERROR "Set VENUS_GUEST_NVIDIA_INSTALLER or enable VENUS_GUEST_DOWNLOAD_NVIDIA.")
  endif()
elseif(VENUS_GUEST_NVIDIA_INSTALLER OR VENUS_GUEST_DOWNLOAD_NVIDIA OR VENUS_GUEST_NVIDIA_OPEN_ARCHIVE)
  message(FATAL_ERROR "NVIDIA installer inputs require the nvidia or multi guest profile.")
endif()

find_package(Threads REQUIRED)
find_executable(BASH_PROGRAM NAMES bash REQUIRED)
find_executable(GNU_MAKE NAMES make REQUIRED)
find_executable(GUEST_GCC NAMES gcc REQUIRED)
find_executable(GUEST_MESON NAMES meson REQUIRED)
find_executable(GUEST_NINJA NAMES ninja REQUIRED)
find_executable(GUEST_QEMU_IMG NAMES qemu-img REQUIRED)
find_executable(GUEST_RPM NAMES rpm REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
foreach(tool semodule mke2fs debugfs e2fsck openssl modinfo modprobe depmod zstd cpio)
  string(TOUPPER "${tool}" tool_variable)
  find_executable(GUEST_${tool_variable} NAMES "${tool}" REQUIRED)
endforeach()

set(guest_dir "${CMAKE_CURRENT_SOURCE_DIR}")
set(guest_build "${CMAKE_CURRENT_BINARY_DIR}")
set(guest_artifacts "${guest_build}/artifacts")
set(guest_runtime "${guest_dir}/runtime")
set(virgl_source "${VENUS_VIRGL_SOURCE_DIR}")
set(virgl_build "${guest_build}/virglrenderer")
set(virgl_lib "${virgl_build}/src/libvirglrenderer.so.1.11.0")
set(virgl_server "${virgl_build}/server/virgl_render_server")

configure_file(cmake/guest-inputs.in guest-inputs @ONLY)
add_custom_command(
  OUTPUT "${virgl_lib}" "${virgl_server}"
  COMMAND "${BASH_PROGRAM}" "${guest_dir}/cmake/build-virgl.sh"
          "${GUEST_MESON}" "${GUEST_NINJA}" "${GUEST_GCC}" "${virgl_source}" "${virgl_build}"
  DEPENDS venus-virgl-source "${guest_dir}/cmake/build-virgl.sh" "${PROJECT_SOURCE_DIR}/patches/virglrenderer/venus-guest.patch"
  USES_TERMINAL VERBATIM)
add_custom_target(venus-guest-virgl DEPENDS "${virgl_lib}" "${virgl_server}")

add_executable(venus-guest-renderer EXCLUDE_FROM_ALL
  renderer/guest.c renderer/rv_control.c renderer/renderer-pm.c renderer/venus-pm-wire.c)
set_target_properties(venus-guest-renderer PROPERTIES OUTPUT_NAME rv-renderer
  BUILD_RPATH_USE_ORIGIN ON BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH "")
target_include_directories(venus-guest-renderer PRIVATE "${virgl_source}/src" "${virgl_build}/src" kernel/modules)
target_compile_definitions(venus-guest-renderer PRIVATE VIRGL_RENDERER_UNSTABLE_APIS=1)
target_link_libraries(venus-guest-renderer PRIVATE "${virgl_lib}" Threads::Threads)
add_dependencies(venus-guest-renderer venus-guest-virgl)

add_executable(venus-guest-bridge EXCLUDE_FROM_ALL runtime/venus-pm-bridge.c renderer/venus-pm-wire.c)
target_include_directories(venus-guest-bridge PRIVATE renderer)
add_executable(venus-guest-power EXCLUDE_FROM_ALL runtime/venus-gpu-power.c)
add_executable(venus-guest-bootstrap EXCLUDE_FROM_ALL runtime/microvm-bootstrap.c)
add_executable(venus-guest-poweroff EXCLUDE_FROM_ALL runtime/poweroff.c)
foreach(target venus-guest-renderer venus-guest-bridge venus-guest-power venus-guest-bootstrap venus-guest-poweroff)
  target_compile_options(${target} PRIVATE -O2 -Wall -Wextra)
endforeach()

include(ExternalProject)
find_package(Git REQUIRED)

if(VENUS_GUEST_GPU MATCHES "^(nouveau|multi|multi-open)$")
  set(nvk_archive "https://archive.mesa3d.org/mesa-26.2.6.tar.xz")
  if(VENUS_GUEST_NVK_ARCHIVE)
    set(nvk_archive "${VENUS_GUEST_NVK_ARCHIVE}")
  endif()
  set(nvk_patch "${PROJECT_SOURCE_DIR}/patches/mesa/nvk-bar1-clears.patch")
  set(nvk_dma_buf_patch "${PROJECT_SOURCE_DIR}/patches/mesa/nvk-dmabuf-properties.patch")
  set(nvk_host_writes_patch "${PROJECT_SOURCE_DIR}/patches/mesa/nvk-venus-host-writes.patch")
  string(JOIN "|" nvk_patch_argument "${nvk_patch}" "${nvk_dma_buf_patch}" "${nvk_host_writes_patch}")
  set(nvk_stage "${guest_build}/nvk-stage")
  set(nvk_prefix "${nvk_stage}/usr")
  ExternalProject_Add(venus-guest-nvk
    URL "${nvk_archive}"
    URL_HASH SHA256=b9436b3e1a8be76fbd4823dc884f90596ab7c6ac5e1867a305e66ffccfb31a92
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    LIST_SEPARATOR "|"
    PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
      "-DPATCH_FILES=${nvk_patch_argument}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
    CONFIGURE_COMMAND "${GUEST_MESON}" setup <BINARY_DIR> <SOURCE_DIR>
      --prefix=/usr --libdir=lib64 --buildtype=release
      -Dplatforms= -Dgallium-drivers= -Dvulkan-drivers=nouveau
      -Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled
      -Dopengl=false -Dvideo-codecs= -Dbuild-tests=false -Dstrip=true
    BUILD_COMMAND "${GUEST_NINJA}" -C <BINARY_DIR> -j "${VENUS_GUEST_JOBS}"
    INSTALL_COMMAND "${CMAKE_COMMAND}" -E env "DESTDIR=${nvk_stage}"
      "${GUEST_NINJA}" -C <BINARY_DIR> install
      COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>"
        "-DOUTPUT_DIR=${nvk_prefix}/share/licenses/mesa" -P "${guest_dir}/cmake/StageNvkLicenses.cmake"
    USES_TERMINAL_BUILD TRUE EXCLUDE_FROM_ALL TRUE)
  ExternalProject_Add_StepDependencies(venus-guest-nvk patch "${nvk_patch}" "${nvk_dma_buf_patch}"
    "${nvk_host_writes_patch}" "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake")
  ExternalProject_Add_StepDependencies(venus-guest-nvk install "${guest_dir}/cmake/StageNvkLicenses.cmake")
  ExternalProject_Get_Property(venus-guest-nvk stamp_dir)
  set(nvk_dependency venus-guest-nvk "${stamp_dir}/venus-guest-nvk-install")
endif()
set(kernel_commit "c75c928bb4af01748aa107d9fb254e7ac79c49a9")
set(kernel_sha256 "c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d")
set(linux_source "${guest_build}/linux-source")
if(VENUS_GUEST_LINUX_SOURCE AND VENUS_GUEST_LINUX_ARCHIVE)
  message(FATAL_ERROR "Choose either VENUS_GUEST_LINUX_SOURCE or VENUS_GUEST_LINUX_ARCHIVE.")
elseif(VENUS_GUEST_LINUX_SOURCE)
  set(linux_download
    DOWNLOAD_COMMAND "${CMAKE_COMMAND}" "-DGIT=${GIT_EXECUTABLE}"
      "-DLOCAL_SOURCE=${VENUS_GUEST_LINUX_SOURCE}" "-DDESTINATION=${linux_source}"
      "-DCOMMIT=${kernel_commit}" -P "${guest_dir}/cmake/LocalLinux.cmake"
    UPDATE_COMMAND "")
elseif(VENUS_GUEST_LINUX_ARCHIVE)
  set(linux_download URL "${VENUS_GUEST_LINUX_ARCHIVE}"
    URL_HASH "SHA256=${kernel_sha256}" DOWNLOAD_EXTRACT_TIMESTAMP FALSE)
else()
  set(linux_download GIT_REPOSITORY "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
    GIT_TAG "${kernel_commit}" GIT_PROGRESS TRUE UPDATE_DISCONNECTED TRUE)
endif()
set(linux_pm_patch "${PROJECT_SOURCE_DIR}/patches/linux/venus-drm-pm.patch")
set(linux_nouveau_pm_patch "${PROJECT_SOURCE_DIR}/patches/linux/venus-nouveau-pm.patch")
set(linux_nouveau_cache_patch "${PROJECT_SOURCE_DIR}/patches/linux/venus-nouveau-cacheable-pool.patch")
set(linux_gsp_cleanup_patch "${PROJECT_SOURCE_DIR}/patches/linux/venus-gsp-dma-cleanup.patch")
set(linux_page_reporting_patch "${PROJECT_SOURCE_DIR}/patches/linux/venus-page-reporting.patch")
ExternalProject_Add(venus-linux-source
  ${linux_download}
  LIST_SEPARATOR "|"
  SOURCE_DIR "${linux_source}"
  PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
    "-DPATCH_FILES=${linux_pm_patch}|${linux_page_reporting_patch}|${linux_nouveau_pm_patch}|${linux_gsp_cleanup_patch}|${linux_nouveau_cache_patch}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
  CONFIGURE_COMMAND "" BUILD_COMMAND "" INSTALL_COMMAND "" EXCLUDE_FROM_ALL TRUE)
set(linux_stamp "${guest_build}/venus-linux-source-prefix/src/venus-linux-source-stamp/venus-linux-source-patch")
ExternalProject_Add_StepDependencies(venus-linux-source patch "${linux_pm_patch}" "${linux_page_reporting_patch}" "${linux_nouveau_pm_patch}" "${linux_gsp_cleanup_patch}" "${linux_nouveau_cache_patch}"
  "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake")

set(nvidia_archive "")
set(nvidia_open_dir "")
set(nvidia_open_target "")
if(VENUS_GUEST_GPU MATCHES "^(nvidia|multi)$")
  set(nvidia_open_archive "https://codeload.github.com/NVIDIA/open-gpu-kernel-modules/tar.gz/refs/tags/620.85.02")
  if(VENUS_GUEST_NVIDIA_OPEN_ARCHIVE)
    set(nvidia_open_archive "${VENUS_GUEST_NVIDIA_OPEN_ARCHIVE}")
  endif()
  set(nvidia_open_dir "${guest_build}/nvidia-open-source")
  set(nvidia_open_patch "${PROJECT_SOURCE_DIR}/patches/nvidia-open/venus-pool-cache.patch")
  set(nvidia_open_target venus-nvidia-open-source)
  ExternalProject_Add(${nvidia_open_target}
    EXCLUDE_FROM_ALL TRUE
    URL "${nvidia_open_archive}"
    URL_HASH SHA256=afdbd06c129d83834caee49d9764ac8fe0afb2dd07e6030db776ef18befaad58
    DOWNLOAD_EXTRACT_TIMESTAMP FALSE
    SOURCE_DIR "${nvidia_open_dir}"
    PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
      "-DPATCH_FILES=${nvidia_open_patch}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
    CONFIGURE_COMMAND "" BUILD_COMMAND "" INSTALL_COMMAND "")

  set(nvidia_base_url "https://download.nvidia.com/XFree86/Linux-aarch64/620.85.02")
  set(nvidia_license_sha256 "c692fb14ad4f499c6aee1b9e144e6905148c420e6225b17cb2937366c1e507ad")
  set(nvidia_license "${guest_build}/NVIDIA-620.85.02-license.txt")
  set(nvidia_receipt "${guest_build}/NVIDIA-620.85.02-license.accepted")
  set(nvidia_archive "${guest_build}/NVIDIA-Linux-aarch64-620.85.02.run")
  add_custom_command(
    OUTPUT "${nvidia_license}"
    COMMAND "${CMAKE_COMMAND}" "-DDESTINATION=${nvidia_license}"
            "-DURL=${nvidia_base_url}/license.txt"
            "-DSHA256=${nvidia_license_sha256}" -P "${guest_dir}/cmake/Acquire.cmake"
    DEPENDS "${guest_dir}/cmake/Acquire.cmake"
    VERBATIM)
  add_custom_command(
    OUTPUT "${nvidia_receipt}"
    COMMAND "${Python3_EXECUTABLE}" "${guest_dir}/cmake/accept-driver-license.py"
            "${nvidia_license}" "${nvidia_license_sha256}" "${nvidia_receipt}"
    DEPENDS "${nvidia_license}" "${guest_dir}/cmake/accept-driver-license.py"
    USES_TERMINAL VERBATIM)
  add_custom_target(venus-nvidia-license DEPENDS "${nvidia_receipt}")
  add_custom_command(
    OUTPUT "${nvidia_archive}"
    COMMAND "${CMAKE_COMMAND}" "-DLOCAL_FILE=${VENUS_GUEST_NVIDIA_INSTALLER}"
            "-DDESTINATION=${nvidia_archive}"
            "-DURL=${nvidia_base_url}/NVIDIA-Linux-aarch64-620.85.02.run"
            "-DSHA256=${VENUS_GUEST_NVIDIA_SHA256}" -P "${guest_dir}/cmake/Acquire.cmake"
    DEPENDS "${nvidia_receipt}" "${guest_build}/guest-inputs" "${guest_dir}/cmake/Acquire.cmake"
            ${VENUS_GUEST_NVIDIA_INSTALLER}
    USES_TERMINAL VERBATIM)
endif()

file(GLOB_RECURSE kernel_module_inputs CONFIGURE_DEPENDS LIST_DIRECTORIES false "${guest_dir}/kernel/modules/*")
set(guest_kernel_stamp "${guest_build}/kernel-ready")
add_custom_command(
  OUTPUT "${guest_kernel_stamp}"
  COMMAND "${CMAKE_COMMAND}" -E env "SOURCE_DATE_EPOCH=${VENUS_GUEST_SOURCE_DATE_EPOCH}"
          "${BASH_PROGRAM}" "${guest_dir}/cmake/build-kernel.sh"
          "${guest_dir}" "${guest_build}" "${GNU_MAKE}" "${GUEST_GCC}" "${VENUS_GUEST_JOBS}"
          "${VENUS_GUEST_GPU}" "${linux_source}"
          "${VENUS_GUEST_MODULE_KEY}" "${nvidia_archive}" "${VENUS_GUEST_NVIDIA_SHA256}" "${nvidia_open_dir}"
  DEPENDS venus-linux-source "${linux_stamp}" ${nvidia_archive} ${nvidia_open_target}
          ${nvidia_open_patch} "${guest_build}/guest-inputs"
          "${guest_dir}/kernel/linux-7.3.3.config" "${guest_dir}/cmake/build-kernel.sh"
          "${guest_dir}/cmake/gpu-profiles.sh"
          ${kernel_module_inputs} ${VENUS_GUEST_MODULE_KEY}
  USES_TERMINAL VERBATIM)
add_custom_target(venus-guest-kernel DEPENDS "${guest_kernel_stamp}")

set(driver_manifest)
if(VENUS_GUEST_EXTERNAL_NVIDIA)
  set(driver_manifest "${guest_artifacts}/nvidia-driver.json" "${guest_artifacts}/nvidia-driver-license.txt")
endif()
set(guest_files "${guest_artifacts}/Image" "${guest_artifacts}/guest.initrd"
                "${guest_artifacts}/venus-root.qcow2" "${guest_artifacts}/vram.qcow2"
                "${guest_artifacts}/gpu-profiles" "${guest_artifacts}/SHA256SUMS" "${guest_artifacts}/builder-rpms.txt"
                "${guest_artifacts}/guest-fedora-notices/Components.tsv" ${driver_manifest})
if(VENUS_GUEST_GPU MATCHES "^(amd|intel|multi|multi-open|nouveau)$")
  set(gpu_notices "${guest_artifacts}/guest-gpu-notices")
  if(VENUS_GUEST_GPU MATCHES "^(nouveau|multi|multi-open)$")
    list(APPEND guest_files "${guest_artifacts}/nouveau-swap.qcow2"
                          "${gpu_notices}/nvidia-gpu-firmware/LICENCE.nvidia")
  endif()
  list(APPEND guest_files "${gpu_notices}/linux-firmware-whence/WHENCE"
                         "${gpu_notices}/linux-firmware-whence/LICENSE")
  if(VENUS_GUEST_GPU MATCHES "^(amd|multi|multi-open)$")
    list(APPEND guest_files "${gpu_notices}/amd-gpu-firmware/LICENSE.amdgpu")
  endif()
  if(VENUS_GUEST_GPU MATCHES "^(intel|multi|multi-open)$")
    list(APPEND guest_files "${gpu_notices}/intel-gpu-firmware/LICENSE.xe"
                           "${gpu_notices}/intel-gpu-firmware/LICENSE.i915")
  endif()
endif()
file(GLOB guest_runtime_inputs CONFIGURE_DEPENDS LIST_DIRECTORIES false "${guest_runtime}/*")
file(GLOB_RECURSE fedora_notice_inputs CONFIGURE_DEPENDS LIST_DIRECTORIES false "${guest_dir}/licenses/fedora/*")
add_custom_command(
  OUTPUT ${guest_files}
  COMMAND "${CMAKE_COMMAND}" -E env "SOURCE_DATE_EPOCH=${VENUS_GUEST_SOURCE_DATE_EPOCH}"
          "${BASH_PROGRAM}" "${guest_dir}/cmake/build-images.sh"
          "${guest_dir}" "${guest_build}" "${guest_artifacts}" "${VENUS_GUEST_GPU}"
          "${VENUS_GUEST_VRAM_SIZE_MIB}" "${GUEST_QEMU_IMG}" "${Python3_EXECUTABLE}"
          "$<TARGET_FILE:venus-guest-renderer>" "${virgl_lib}" "${virgl_server}"
          "$<TARGET_FILE:venus-guest-bridge>" "$<TARGET_FILE:venus-guest-power>"
          "$<TARGET_FILE:venus-guest-bootstrap>" "$<TARGET_FILE:venus-guest-poweroff>"
          "${VENUS_GUEST_EXTERNAL_NVIDIA}" "${VENUS_GUEST_MESA_PREFIX}" "${nvk_prefix}"
  DEPENDS "${guest_kernel_stamp}" ${nvk_dependency} "${virgl_lib}" "${virgl_server}" "${guest_build}/guest-inputs"
          venus-guest-renderer venus-guest-bridge venus-guest-power venus-guest-bootstrap venus-guest-poweroff
          "${guest_dir}/cmake/build-images.sh" "${guest_dir}/cmake/gpu-profiles.sh" "${guest_dir}/cmake/label-ext4.py" "${guest_dir}/cmake/fedora-notices.py" ${guest_runtime_inputs} ${fedora_notice_inputs}
  USES_TERMINAL VERBATIM)
add_custom_target(venus-guest ALL DEPENDS ${guest_files})
