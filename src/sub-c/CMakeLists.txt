cmake_minimum_required(VERSION 3.21)
project(sub-c VERSION 0.2.0 LANGUAGES CXX)

find_package(abc-shared 1 REQUIRED)
find_package(sub-b 0 REQUIRED)   # sub-c is built on top of sub-b

add_library(sub_c STATIC src/report.cpp)
set_target_properties(sub_c PROPERTIES EXPORT_NAME sub_c)
target_include_directories(sub_c PUBLIC
  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
  $<INSTALL_INTERFACE:include>)
target_link_libraries(sub_c PUBLIC abc::shared abc::sub_b)

abc_add_synthetic_load(sub_c 8)

install(DIRECTORY include/ DESTINATION include)
abc_install_package(NAME sub-c TARGETS sub_c DEPENDENCIES "abc-shared 1" "sub-b 0")
