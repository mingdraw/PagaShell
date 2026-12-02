# Keep the adapter payload alongside the desktop app until the user installs it.
set(VIRTUAL_ADAPTER_DESTINATION "${CMAKE_INSTALL_PREFIX}/virtual_adapter")
if("$ENV{PAGASHELL_BUNDLE_VIRTUAL_ADAPTER}" STREQUAL "0")
  install(CODE "file(REMOVE_RECURSE \"${VIRTUAL_ADAPTER_DESTINATION}\")"
    COMPONENT Runtime)
  return()
endif()

if(WIN32)
  set(VIRTUAL_ADAPTER_PLATFORM windows)
  set(VIRTUAL_ADAPTER_NAME pagashell-tun-helper.exe)
else()
  set(VIRTUAL_ADAPTER_PLATFORM linux)
  set(VIRTUAL_ADAPTER_NAME pagashell-tun-helper)
endif()

if(FLUTTER_TARGET_PLATFORM STREQUAL "${VIRTUAL_ADAPTER_PLATFORM}-x64")
  set(VIRTUAL_ADAPTER_ARCH amd64)
elseif(FLUTTER_TARGET_PLATFORM STREQUAL "${VIRTUAL_ADAPTER_PLATFORM}-arm64")
  set(VIRTUAL_ADAPTER_ARCH arm64)
else()
  message(FATAL_ERROR "Unsupported virtual adapter build target: ${FLUTTER_TARGET_PLATFORM}")
endif()

set(VIRTUAL_ADAPTER_FLUTTER_CONFIG "${CMAKE_SOURCE_DIR}/flutter/ephemeral/generated_config.cmake")
if(EXISTS "${VIRTUAL_ADAPTER_FLUTTER_CONFIG}")
  include("${VIRTUAL_ADAPTER_FLUTTER_CONFIG}")
endif()

find_program(VIRTUAL_ADAPTER_DART
  NAMES dart dart.exe
  HINTS
    "${FLUTTER_ROOT}/bin/cache/dart-sdk/bin"
    "${FLUTTER_ROOT}/bin"
    "$ENV{FLUTTER_ROOT}/bin/cache/dart-sdk/bin"
    "$ENV{FLUTTER_ROOT}/bin")
if(NOT VIRTUAL_ADAPTER_DART)
  message(FATAL_ERROR "Dart SDK (bundled with Flutter) is required to build the PagaShell virtual adapter")
endif()

find_program(VIRTUAL_ADAPTER_CARGO
  NAMES cargo cargo.exe
  HINTS
    "$ENV{CARGO_HOME}/bin"
    "$ENV{HOME}/.cargo/bin"
    "$ENV{USERPROFILE}/.cargo/bin")
if(NOT VIRTUAL_ADAPTER_CARGO)
  message(FATAL_ERROR "Cargo (Rust toolchain) is required to build the PagaShell virtual adapter")
endif()

set(VIRTUAL_ADAPTER_BUILD_DIR "${CMAKE_CURRENT_BINARY_DIR}/virtual_adapter_payload")
set(VIRTUAL_ADAPTER_SCRIPT "${CMAKE_CURRENT_LIST_DIR}/../../scripts/build_tun_helper.dart")
set(VIRTUAL_ADAPTER_EXECUTABLE "${VIRTUAL_ADAPTER_BUILD_DIR}/${VIRTUAL_ADAPTER_NAME}")
set(VIRTUAL_ADAPTER_ASSETS "")
if(WIN32)
  list(APPEND VIRTUAL_ADAPTER_ASSETS
    "${VIRTUAL_ADAPTER_BUILD_DIR}/wintun.dll"
    "${VIRTUAL_ADAPTER_BUILD_DIR}/wintun.LICENSE.txt")
endif()
file(GLOB_RECURSE VIRTUAL_ADAPTER_SOURCES CONFIGURE_DEPENDS
  "${CMAKE_CURRENT_LIST_DIR}/src/*.rs"
  "${CMAKE_CURRENT_LIST_DIR}/../vendor/netstack-smoltcp/src/*.rs")
add_custom_command(
  OUTPUT "${VIRTUAL_ADAPTER_EXECUTABLE}" ${VIRTUAL_ADAPTER_ASSETS}
  COMMAND "${VIRTUAL_ADAPTER_DART}" "${VIRTUAL_ADAPTER_SCRIPT}"
    --platform "${VIRTUAL_ADAPTER_PLATFORM}" --arch "${VIRTUAL_ADAPTER_ARCH}"
    --output-dir "${VIRTUAL_ADAPTER_BUILD_DIR}" --cargo "${VIRTUAL_ADAPTER_CARGO}"
  DEPENDS "${VIRTUAL_ADAPTER_SCRIPT}" ${VIRTUAL_ADAPTER_SOURCES}
    "${CMAKE_CURRENT_LIST_DIR}/Cargo.toml" "${CMAKE_CURRENT_LIST_DIR}/../Cargo.toml"
    "${CMAKE_CURRENT_LIST_DIR}/../Cargo.lock"
  VERBATIM)
add_custom_target(pagashell_virtual_adapter_bundle
  DEPENDS "${VIRTUAL_ADAPTER_EXECUTABLE}" ${VIRTUAL_ADAPTER_ASSETS})
add_dependencies(${BINARY_NAME} pagashell_virtual_adapter_bundle)

install(PROGRAMS "${VIRTUAL_ADAPTER_EXECUTABLE}"
  DESTINATION "${VIRTUAL_ADAPTER_DESTINATION}" COMPONENT Runtime)
if(WIN32)
  install(FILES ${VIRTUAL_ADAPTER_ASSETS}
    DESTINATION "${VIRTUAL_ADAPTER_DESTINATION}" COMPONENT Runtime)
endif()
