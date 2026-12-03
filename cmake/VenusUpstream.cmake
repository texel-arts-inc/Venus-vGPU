# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

include(ExternalProject)
find_package(Git REQUIRED)
set(VENUS_VIRGL_SOURCE_DIR "${CMAKE_BINARY_DIR}/upstream/virglrenderer")
set(VENUS_GUEST_VIRGL_REPOSITORY "https://github.com/utmapp/virglrenderer.git"
    CACHE STRING "Git repository or local bundle containing the pinned virglrenderer commit")
set(_virgl_patch "${PROJECT_SOURCE_DIR}/patches/virglrenderer/venus-guest.patch")
ExternalProject_Add(venus-virgl-source
    EXCLUDE_FROM_ALL TRUE
    GIT_REPOSITORY "${VENUS_GUEST_VIRGL_REPOSITORY}"
    GIT_TAG dd0652b13e589c4c124ea79123a3adcd85173f4f
    UPDATE_DISCONNECTED TRUE
    GIT_SUBMODULES ""
    SOURCE_DIR "${VENUS_VIRGL_SOURCE_DIR}"
    PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
        "-DPATCH_FILES=${_virgl_patch}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
    CONFIGURE_COMMAND ""
    BUILD_COMMAND ""
    INSTALL_COMMAND ""
)
