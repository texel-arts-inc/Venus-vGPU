# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

include(ExternalProject)
find_package(Git REQUIRED)
set(VENUS_VIRGL_SOURCE_DIR "${CMAKE_BINARY_DIR}/upstream/virglrenderer")
set(VENUS_GUEST_VIRGL_REPOSITORY "https://github.com/utmapp/virglrenderer.git"
    CACHE STRING "Git repository or local bundle containing the pinned virglrenderer commit")
set(VENUS_GUEST_VIRGL_ARCHIVE "" CACHE FILEPATH
    "Optional source archive of the pinned virglrenderer commit")
if(VENUS_GUEST_VIRGL_ARCHIVE)
    set(_virgl_fetch URL "${VENUS_GUEST_VIRGL_ARCHIVE}"
        URL_HASH SHA256=9019a8461f12c0e2c6d33d83e16cc47da759ea66175bb1e01232e84044b42231
        DOWNLOAD_EXTRACT_TIMESTAMP FALSE)
else()
    set(_virgl_fetch GIT_REPOSITORY "${VENUS_GUEST_VIRGL_REPOSITORY}"
        GIT_TAG dd0652b13e589c4c124ea79123a3adcd85173f4f
        UPDATE_DISCONNECTED TRUE GIT_SUBMODULES "")
endif()
set(_virgl_patch "${PROJECT_SOURCE_DIR}/patches/virglrenderer/venus-guest.patch")
ExternalProject_Add(venus-virgl-source
    EXCLUDE_FROM_ALL TRUE
    ${_virgl_fetch}
    SOURCE_DIR "${VENUS_VIRGL_SOURCE_DIR}"
    PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
        "-DPATCH_FILES=${_virgl_patch}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
    CONFIGURE_COMMAND ""
    BUILD_COMMAND ""
    INSTALL_COMMAND ""
)
