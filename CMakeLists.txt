execute_process(
  COMMAND psp-gcc --version
  OUTPUT_VARIABLE PSP_GCC_VERSION_OUTPUT
  OUTPUT_STRIP_TRAILING_WHITESPACE
)
string(REGEX MATCH "([0-9]+\\.[0-9]+\\.[0-9]+)" PSP_GCC_VERSION "${PSP_GCC_VERSION_OUTPUT}")
string(REGEX MATCH "^[^\n]*" PSP_GCC_VERSION_LINE "${PSP_GCC_VERSION_OUTPUT}")
string(REGEX MATCH "[0-9]{8}" PSP_GCC_DATE "${PSP_GCC_VERSION_OUTPUT}")
if(NOT PSP_GCC_VERSION STREQUAL "15.2.0" OR NOT PSP_GCC_DATE STREQUAL "")
  message(WARNING "This project has been tested and developed with a GCC version that may differ from yours.\n    Reference version: psp-gcc (GCC) 15.2.0\n    Your version:      ${PSP_GCC_VERSION_LINE}")
endif()

cmake_minimum_required(VERSION 3.10)
set(CMAKE_TOOLCHAIN_FILE "$ENV{PSPDEV}/psp/share/pspdev.cmake" CACHE PATH "toolchain file")
project(kirk-trng C CXX ASM)

add_subdirectory(kernel)

add_custom_command(
  OUTPUT kcall.S
  COMMAND psp-build-exports -s ${CMAKE_SOURCE_DIR}/kernel/exports.exp > kcall.S
  DEPENDS kcall_prx
  WORKING_DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}
  COMMENT "Generating kcall imports"
)

add_custom_command(
  OUTPUT ${CMAKE_CURRENT_BINARY_DIR}/embedded.c
  COMMAND xxd -i ${CMAKE_CURRENT_BINARY_DIR}/kernel/kcall.prx > ${CMAKE_CURRENT_BINARY_DIR}/embedded.c
  COMMAND sed -i 's/unsigned char [^[]*/unsigned char embedded_kcall/' ${CMAKE_CURRENT_BINARY_DIR}/embedded.c
  COMMAND sed -i 's/unsigned int [^ ]*_len/unsigned int embedded_kcall_len/' ${CMAKE_CURRENT_BINARY_DIR}/embedded.c
  DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/kernel/kcall.prx
  DEPENDS kcall_prx
  COMMENT "Embedding kcall.prx into C file"
)

add_custom_target(kcall_files DEPENDS kcall.S)

# Loader (writes + starts the embedded kernel helper), logger, generated
# embedded PRX bytes and the generated user-side import stubs for kirk_trng_once.
add_library(kirk-kcall-lib STATIC
  kcall-loader.c
  psp-log.c
  ${CMAKE_CURRENT_BINARY_DIR}/embedded.c
  ${CMAKE_CURRENT_BINARY_DIR}/kcall.S
)

add_dependencies(kirk-kcall-lib kcall_prx kcall_files)

target_compile_options(kirk-kcall-lib PRIVATE -Os -G0 -Wall -fno-pic)
target_include_directories(kirk-kcall-lib PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})

# Build the app either as a PSPLink PRX (host0: paths) or as a standalone
# ELF-backed EBOOT.PBP (paths relative to the EBOOT folder).
option(BUILD_PSPLINK "Build the app as a PSPLink PRX" OFF)
option(BUILD_STANDALONE "Build the app as an ELF-backed EBOOT.PBP" OFF)

if(BUILD_PSPLINK AND BUILD_STANDALONE)
  message(FATAL_ERROR "Choose either BUILD_PSPLINK or BUILD_STANDALONE, not both")
endif()

if(BUILD_PSPLINK OR BUILD_STANDALONE)
  if(BUILD_PSPLINK)
    target_compile_definitions(kirk-kcall-lib PRIVATE KIRK_PSPLINK_HOST0=1)
  else()
    target_compile_definitions(kirk-kcall-lib PRIVATE KIRK_STANDALONE=1)
  endif()

  add_subdirectory(app)
endif()
