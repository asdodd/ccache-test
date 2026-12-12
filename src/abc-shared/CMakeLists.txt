cmake_minimum_required(VERSION 3.21)
project(abc-shared VERSION 1.0.0 LANGUAGES CXX)

include(cmake/AbcBuildDefaults.cmake)

add_library(abc_shared INTERFACE)
add_library(abc::shared ALIAS abc_shared)
set_target_properties(abc_shared PROPERTIES EXPORT_NAME shared)
target_include_directories(abc_shared INTERFACE
  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
  $<INSTALL_INTERFACE:include>)
target_compile_features(abc_shared INTERFACE cxx_std_17)

include(GNUInstallDirs)
install(DIRECTORY include/ DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
# config/ is deliberately NOT installed: it is excluded from this package's cache key
# (KEY_EXCLUDE in abc-superbuild/build.sh), so consumers read configs from the checkout.
install(FILES cmake/AbcBuildDefaults.cmake DESTINATION ${CMAKE_INSTALL_LIBDIR}/cmake/abc-shared)

abc_install_package(
  NAME abc-shared
  TARGETS abc_shared
  CONFIG_EXTRA "include(\"\${CMAKE_CURRENT_LIST_DIR}/AbcBuildDefaults.cmake\")")
