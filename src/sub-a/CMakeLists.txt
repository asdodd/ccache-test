cmake_minimum_required(VERSION 3.21)
project(sub-a VERSION 0.3.0 LANGUAGES CXX)

find_package(abc-shared 1 REQUIRED)   # brings in AbcBuildDefaults (ccache, CUDA, packaging)
abc_enable_cuda()

add_library(sub_a STATIC src/saxpy.cpp src/saxpy_cpu.cpp)
set_target_properties(sub_a PROPERTIES EXPORT_NAME sub_a)
target_include_directories(sub_a PUBLIC
  $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
  $<INSTALL_INTERFACE:include>)
target_link_libraries(sub_a PUBLIC abc::shared)

set(_sub_a_deps "abc-shared 1")
if(ABC_HAS_CUDA)
  target_sources(sub_a PRIVATE src/saxpy_cuda.cu)
  target_compile_definitions(sub_a PRIVATE SUB_A_WITH_CUDA=1)
  target_link_libraries(sub_a PRIVATE CUDA::cudart)
  list(APPEND _sub_a_deps "CUDAToolkit")
endif()

abc_add_synthetic_load(sub_a 12)

install(DIRECTORY include/ DESTINATION include)
abc_install_package(NAME sub-a TARGETS sub_a DEPENDENCIES ${_sub_a_deps}
  CONFIG_EXTRA "set(SUB_A_WITH_CUDA ${ABC_HAS_CUDA})")
