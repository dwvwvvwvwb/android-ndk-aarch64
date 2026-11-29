cmake_minimum_required(VERSION 3.20)
project(ndk_aarch64_smoke CXX)

add_library(test SHARED hello.cpp)
add_executable(testbin hello.cpp)
