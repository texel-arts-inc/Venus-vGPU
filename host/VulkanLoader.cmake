# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

set(venus_vulkan_prefix "${CMAKE_CURRENT_BINARY_DIR}/vulkan")
set(venus_vulkan_loader_dir "${venus_vulkan_prefix}/lib")
set(venus_vulkan_build_args
    "-DCMAKE_BUILD_TYPE=Release"
    "-DCMAKE_C_COMPILER=${CMAKE_C_COMPILER}"
    "-DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}"
    "-DCMAKE_MAKE_PROGRAM=${VENUS_NINJA}"
    "-DCMAKE_INSTALL_PREFIX=${venus_vulkan_prefix}"
    "-DCMAKE_INSTALL_LIBDIR=lib"
    "-DCMAKE_OSX_ARCHITECTURES=arm64"
    "-DCMAKE_OSX_DEPLOYMENT_TARGET=${VENUS_MACOS_MIN_VERSION}"
    "-DCMAKE_OSX_SYSROOT=${CMAKE_OSX_SYSROOT}")

ExternalProject_Add(venus-vulkan-headers EXCLUDE_FROM_ALL TRUE
    GIT_REPOSITORY https://github.com/KhronosGroup/Vulkan-Headers.git
    GIT_TAG d277a0a3cda9c682708c93279f0c72cd6b0ae3f3
    UPDATE_DISCONNECTED TRUE
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${venus_vulkan_build_args} -DVULKAN_HEADERS_ENABLE_TESTS=OFF)

find_package(Git REQUIRED)
set(venus_vulkan_loader_patch "${PROJECT_SOURCE_DIR}/patches/vulkan-loader/venus-devices.patch")
set(venus_vulkan_loader_source "${CMAKE_CURRENT_BINARY_DIR}/vulkan-loader-src")
ExternalProject_Add(venus-vulkan-loader EXCLUDE_FROM_ALL TRUE
    GIT_REPOSITORY https://github.com/KhronosGroup/Vulkan-Loader.git
    GIT_TAG bdeb6dc40fe4330a7dda0aa630a5b80c65c5f8f3
    SOURCE_DIR "${venus_vulkan_loader_source}"
    DEPENDS venus-vulkan-headers
    UPDATE_DISCONNECTED TRUE
    PATCH_COMMAND "${CMAKE_COMMAND}" "-DSOURCE_DIR=<SOURCE_DIR>" "-DGIT=${GIT_EXECUTABLE}"
        "-DPATCH_FILES=${venus_vulkan_loader_patch}" -P "${PROJECT_SOURCE_DIR}/cmake/ApplyPatches.cmake"
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${venus_vulkan_build_args}
        "-DVulkanHeaders_DIR=${venus_vulkan_prefix}/share/cmake/VulkanHeaders"
        -DBUILD_TESTS=OFF -DUPDATE_DEPS=OFF)

ExternalProject_Add_StepDependencies(venus-vulkan-loader patch "${venus_vulkan_loader_patch}")

set(venus_vulkan_probe "${CMAKE_CURRENT_BINARY_DIR}/vulkan-tools/venus-vulkan-devices")
add_custom_command(OUTPUT "${venus_vulkan_probe}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_CURRENT_BINARY_DIR}/vulkan-tools"
    COMMAND "${CMAKE_C_COMPILER}" -arch arm64 -isysroot "${CMAKE_OSX_SYSROOT}"
        "-mmacosx-version-min=${VENUS_MACOS_MIN_VERSION}" -O2
        -I "${venus_vulkan_prefix}/include" "${CMAKE_CURRENT_SOURCE_DIR}/vulkan/devices.c"
        "${venus_vulkan_loader_dir}/libvulkan.1.dylib"
        "-Wl,-rpath,@loader_path/../Frameworks" -o "${venus_vulkan_probe}"
    DEPENDS venus-vulkan-loader "${CMAKE_CURRENT_SOURCE_DIR}/vulkan/devices.c"
    VERBATIM)
add_custom_target(venus-vulkan-devices DEPENDS "${venus_vulkan_probe}")
