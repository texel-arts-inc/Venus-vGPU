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

set(venus_vulkan_loader_source "${CMAKE_CURRENT_BINARY_DIR}/vulkan-loader-src")
ExternalProject_Add(venus-vulkan-loader EXCLUDE_FROM_ALL TRUE
    GIT_REPOSITORY https://github.com/KhronosGroup/Vulkan-Loader.git
    GIT_TAG bdeb6dc40fe4330a7dda0aa630a5b80c65c5f8f3
    SOURCE_DIR "${venus_vulkan_loader_source}"
    DEPENDS venus-vulkan-headers
    UPDATE_DISCONNECTED TRUE
    CMAKE_GENERATOR Ninja
    CMAKE_ARGS ${venus_vulkan_build_args}
        "-DVulkanHeaders_DIR=${venus_vulkan_prefix}/share/cmake/VulkanHeaders"
        -DBUILD_TESTS=OFF -DUPDATE_DEPS=OFF)
