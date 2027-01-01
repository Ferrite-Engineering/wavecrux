cmake_minimum_required(VERSION 3.13)
project(test_v13_slot C)

set(CMAKE_C_STANDARD 11)

# The header is two levels above this fixture directory, alongside
# wavecrux_decoder.h's home in the open-core repo.
add_library(test_v13_slot SHARED test_plugin.c)
target_include_directories(test_v13_slot PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../../include)

# Prefix-stripped naming so the produced file is libtest_v13_slot.so /
# .dylib / test_v13_slot.dll, matching what the loader scans for.
set_target_properties(test_v13_slot PROPERTIES PREFIX "lib")
if(WIN32)
    set_target_properties(test_v13_slot PROPERTIES PREFIX "")
endif()
