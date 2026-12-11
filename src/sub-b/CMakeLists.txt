cmake_minimum_required(VERSION 3.21)
project(sub-b VERSION 0.5.0 LANGUAGES CXX)

find_package(abc-shared 1 REQUIRED)

add_library(sub_b STATIC src/stats.cpp)
set_target_properties(sub_b PROPERTIES EXPORT_NAME sub_b)
target_include_directories(sub_b PUBLIC
  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
  $<INSTALL_INTERFACE:include>)
target_link_libraries(sub_b PUBLIC abc::shared)

abc_add_synthetic_load(sub_b 12)

install(DIRECTORY include/ DESTINATION include)
abc_install_package(NAME sub-b TARGETS sub_b DEPENDENCIES "abc-shared 1")
