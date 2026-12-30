cmake_minimum_required(VERSION 3.13)
project(test_stream C)

set(CMAKE_C_STANDARD 11)

# The header is two levels above this fixture directory, alongside
# wavecrux_decoder.h's home in the open-core repo.
add_library(test_stream SHARED test_plugin.c)
target_include_directories(test_stream PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../../../../include)

# Prefix-stripped naming so the produced file is libtest_stream.so /
# .dylib / test_stream.dll, matching what the loader scans for.
set_target_properties(test_stream PROPERTIES PREFIX "lib")
if(WIN32)
    set_target_properties(test_stream PROPERTIES PREFIX "")
endif()
