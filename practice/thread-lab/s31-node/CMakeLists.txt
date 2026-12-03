# ESP32-S31 Thread node of the thread-lab (an S31-Korvo-1 without Wi-Fi)
cmake_minimum_required(VERSION 3.22)

include($ENV{IDF_PATH}/tools/cmake/project.cmake)
# "Trim" the build. Include the minimal set of components, main, and anything it depends on.
idf_build_set_property(MINIMAL_BUILD ON)
# One 32 KB UDP datagram end to end (`lab send`): OpenThread's IPv6 fragmentation.
include(${CMAKE_CURRENT_LIST_DIR}/../common/cmake/ipv6_fragmentation.cmake)
project(s31_thread_node)
