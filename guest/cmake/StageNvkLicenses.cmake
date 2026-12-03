# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

file(COPY "${SOURCE_DIR}/licenses/" DESTINATION "${OUTPUT_DIR}")
file(GLOB manifests "${SOURCE_DIR}/subprojects/*/Cargo.toml")
foreach(manifest IN LISTS manifests)
  get_filename_component(crate "${manifest}" DIRECTORY)
  get_filename_component(name "${crate}" NAME)
  file(GLOB notices "${crate}/LICENSE*" "${crate}/COPYING*" "${crate}/NOTICE*"
                    "${crate}/COPYRIGHT*")
  if(NOT notices)
    message(FATAL_ERROR "No license notice found for NVK Rust dependency ${name}")
  endif()
  file(COPY ${notices} DESTINATION "${OUTPUT_DIR}/Rust/${name}")
endforeach()
