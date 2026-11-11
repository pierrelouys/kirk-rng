add_executable(kirk-trng
  main.cpp
)

target_compile_options(kirk-trng PRIVATE -Os -G0 -Wall -fno-pic)

target_compile_options(kirk-trng PRIVATE 
  $<$<COMPILE_LANGUAGE:CXX>:-std=c++11>
  $<$<COMPILE_LANGUAGE:CXX>:-fno-rtti>
  $<$<COMPILE_LANGUAGE:CXX>:-fno-exceptions>
)

target_link_libraries(kirk-trng
  kirk-kcall-lib pspge pspdisplay pspctrl pspdebug
)

if(BUILD_PSPLINK)
  target_compile_definitions(kirk-trng PRIVATE KIRK_PSPLINK_HOST0=1)
  create_pbp_file(TARGET kirk-trng TITLE "KIRK TRNG" BUILD_PRX)
else()
  target_compile_definitions(kirk-trng PRIVATE KIRK_STANDALONE=1)
  # A normal ELF-backed EBOOT is separate from the unencrypted PSPLink PRX.
  create_pbp_file(TARGET kirk-trng TITLE "KIRK TRNG")
endif()
