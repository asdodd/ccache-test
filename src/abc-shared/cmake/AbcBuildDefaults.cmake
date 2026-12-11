# AbcBuildDefaults.cmake — shared build settings for every ABC repo.
#
# Pulled in automatically by find_package(abc-shared). Provides:
#   * compiler cache launcher (ccache by default) for C, C++ and CUDA
#   * path-independent builds so caches hit across different clone folders
#   * abc_enable_cuda()          optional CUDA with CPU fallback (ABC_CUDA=auto|on|off)
#   * abc_install_package(...)   relocatable CMake package install, so prebuilt
#                                packages can be cached and unpacked anywhere
#   * abc_add_synthetic_load()   fake compile load for cache benchmarking
include_guard(GLOBAL)

# ---------------------------------------------------------------------------
# Compiler cache
#   -DABC_COMPILER_LAUNCHER=ccache|sccache|none (or env ABC_COMPILER_LAUNCHER)
#   Default: ccache if installed.
# ---------------------------------------------------------------------------
if(NOT DEFINED ABC_COMPILER_LAUNCHER)
  if(DEFINED ENV{ABC_COMPILER_LAUNCHER})
    set(ABC_COMPILER_LAUNCHER "$ENV{ABC_COMPILER_LAUNCHER}")
  else()
    find_program(ABC_CCACHE_PROGRAM ccache)
    if(ABC_CCACHE_PROGRAM)
      set(ABC_COMPILER_LAUNCHER "${ABC_CCACHE_PROGRAM}")
    else()
      set(ABC_COMPILER_LAUNCHER "none")
    endif()
  endif()
endif()
set(ABC_COMPILER_LAUNCHER "${ABC_COMPILER_LAUNCHER}" CACHE STRING "Compiler cache launcher: ccache, sccache or none")

if(NOT ABC_COMPILER_LAUNCHER STREQUAL "none" AND NOT ABC_COMPILER_LAUNCHER STREQUAL "")
  foreach(_abc_lang C CXX CUDA)
    if(NOT CMAKE_${_abc_lang}_COMPILER_LAUNCHER)
      set(CMAKE_${_abc_lang}_COMPILER_LAUNCHER "${ABC_COMPILER_LAUNCHER}")
    endif()
  endforeach()
endif()

# ---------------------------------------------------------------------------
# Path independence: strip the checkout location out of debug info and
# __FILE__ so object files from /work/clone-1 and /work/clone-2 are identical.
# (ccache's base_dir handles the -I paths; this handles what ends up in the
# object.) ABC_ROOT is exported by the superbuild's build.sh.
# ---------------------------------------------------------------------------
if(DEFINED ENV{ABC_ROOT})
  set(_abc_root "$ENV{ABC_ROOT}")
else()
  set(_abc_root "${CMAKE_SOURCE_DIR}")
endif()
if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
  add_compile_options("$<$<COMPILE_LANGUAGE:C,CXX>:-ffile-prefix-map=${_abc_root}/=>")
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# ---------------------------------------------------------------------------
# CUDA
#   ABC_CUDA=auto  use CUDA if nvcc is found, otherwise build CPU-only
#   ABC_CUDA=on    fail if nvcc is missing
#   ABC_CUDA=off   never build CUDA code
# Sets ABC_HAS_CUDA ON/OFF in the calling scope.
# ---------------------------------------------------------------------------
set(ABC_CUDA "auto" CACHE STRING "Build CUDA code: auto, on or off")
set_property(CACHE ABC_CUDA PROPERTY STRINGS auto on off)

macro(abc_enable_cuda)
  set(ABC_HAS_CUDA OFF)
  string(TOLOWER "${ABC_CUDA}" _abc_cuda_mode)
  if(NOT _abc_cuda_mode STREQUAL "off")
    include(CheckLanguage)
    check_language(CUDA)
    if(CMAKE_CUDA_COMPILER)
      if(NOT DEFINED CMAKE_CUDA_ARCHITECTURES)
        set(CMAKE_CUDA_ARCHITECTURES 75 80 86)
      endif()
      set(CMAKE_CUDA_STANDARD 17)
      set(CMAKE_CUDA_STANDARD_REQUIRED ON)
      enable_language(CUDA)
      find_package(CUDAToolkit REQUIRED)
      set(ABC_HAS_CUDA ON)
      message(STATUS "abc: CUDA enabled (${CMAKE_CUDA_COMPILER}, archs ${CMAKE_CUDA_ARCHITECTURES})")
    elseif(_abc_cuda_mode STREQUAL "on")
      message(FATAL_ERROR "abc: ABC_CUDA=on but no CUDA compiler was found (set CUDACXX or put nvcc on PATH)")
    else()
      message(STATUS "abc: no CUDA compiler found, building CPU-only (ABC_CUDA=auto)")
    endif()
  endif()
endmacro()

# ---------------------------------------------------------------------------
# abc_install_package(NAME <pkg> TARGETS <t>... [DEPENDENCIES "<pkg> [ver]"...]
#                     [CONFIG_EXTRA <cmake code>])
# Installs targets plus a relocatable <pkg>Config.cmake. Relocatable matters:
# the superbuild packs the install folder into the artifact cache and unpacks
# it somewhere else later.
# ---------------------------------------------------------------------------
function(abc_install_package)
  cmake_parse_arguments(A "" "NAME;CONFIG_EXTRA" "TARGETS;DEPENDENCIES" ${ARGN})
  include(GNUInstallDirs)
  include(CMakePackageConfigHelpers)
  set(_dest "${CMAKE_INSTALL_LIBDIR}/cmake/${A_NAME}")

  install(TARGETS ${A_TARGETS} EXPORT ${A_NAME}Targets
    ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}
    LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
    INCLUDES DESTINATION ${CMAKE_INSTALL_INCLUDEDIR})
  install(EXPORT ${A_NAME}Targets NAMESPACE abc:: DESTINATION ${_dest})

  set(_deps "")
  foreach(_d IN LISTS A_DEPENDENCIES)
    string(APPEND _deps "find_dependency(${_d})\n")
  endforeach()
  file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}Config.cmake.in"
    "@PACKAGE_INIT@\n"
    "include(CMakeFindDependencyMacro)\n"
    "${_deps}"
    "${A_CONFIG_EXTRA}\n"
    "include(\"\${CMAKE_CURRENT_LIST_DIR}/${A_NAME}Targets.cmake\")\n")
  configure_package_config_file(
    "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}Config.cmake.in"
    "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}Config.cmake"
    INSTALL_DESTINATION ${_dest})
  write_basic_package_version_file(
    "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}ConfigVersion.cmake"
    VERSION ${PROJECT_VERSION} COMPATIBILITY SameMajorVersion)
  install(FILES
    "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}Config.cmake"
    "${CMAKE_CURRENT_BINARY_DIR}/${A_NAME}ConfigVersion.cmake"
    DESTINATION ${_dest})
endfunction()

# ---------------------------------------------------------------------------
# abc_add_synthetic_load(<target> <default-count>)
# PRACTICE ONLY: adds <count> deliberately slow-to-compile .cpp files so the
# cache speedup is visible. -DABC_SYNTHETIC_UNITS=<n> overrides the count for
# every repo; 0 turns it off. Delete this in real repos.
# ---------------------------------------------------------------------------
set(_ABC_SYNTH_TEMPLATE [=[
// Generated by abc_add_synthetic_load(): fake compile load for cache practice.
#include <algorithm>
#include <map>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

namespace @NS@ {
template <int N> struct Fib { static constexpr long long value = Fib<N - 1>::value + Fib<N - 2>::value; };
template <> struct Fib<0> { static constexpr long long value = 0; };
template <> struct Fib<1> { static constexpr long long value = 1; };
}  // namespace @NS@

long long @NS@_work(const std::string& text) {
  std::regex word_re("([a-z]+)_(\\d+)");
  std::map<std::string, std::vector<int>> groups;
  for (std::sregex_iterator it(text.begin(), text.end(), word_re), end; it != end; ++it) {
    groups[(*it)[1].str()].push_back(std::stoi((*it)[2].str()));
  }
  std::ostringstream out;
  long long total = @NS@::Fib<@I@ % 40 + 20>::value;
  for (auto& [name, values] : groups) {
    std::sort(values.begin(), values.end());
    out << name << values.size();
    total += static_cast<long long>(values.size());
  }
  return total + static_cast<long long>(out.str().size());
}
]=])

function(abc_add_synthetic_load target default_count)
  set(_count ${default_count})
  if(DEFINED ABC_SYNTHETIC_UNITS)
    set(_count ${ABC_SYNTHETIC_UNITS})
  endif()
  if(_count LESS_EQUAL 0)
    return()
  endif()
  string(MAKE_C_IDENTIFIER "${target}" _id)
  set(_srcs "")
  foreach(I RANGE 1 ${_count})
    set(NS "abc_synth_${_id}_${I}")
    set(_file "${CMAKE_CURRENT_BINARY_DIR}/synthetic/${_id}_${I}.cpp")
    # file(CONFIGURE) only rewrites when content changes, so timestamps stay stable.
    file(CONFIGURE OUTPUT "${_file}" CONTENT "${_ABC_SYNTH_TEMPLATE}" @ONLY)
    list(APPEND _srcs "${_file}")
  endforeach()
  target_sources(${target} PRIVATE ${_srcs})
endfunction()
