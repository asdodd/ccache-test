cmake_minimum_required(VERSION 3.21)
project(abc-apps VERSION 2.1.0 LANGUAGES CXX)

find_package(abc-shared 1 REQUIRED)
abc_enable_cuda()
find_package(sub-a 0 REQUIRED)
find_package(sub-b 0 REQUIRED)
find_package(sub-c 0 REQUIRED)

add_library(abc_apps_core STATIC src/pipeline.cpp src/scale.cpp)
target_include_directories(abc_apps_core PUBLIC include PRIVATE src)
target_link_libraries(abc_apps_core PUBLIC abc::shared abc::sub_a abc::sub_b abc::sub_c)
if(ABC_HAS_CUDA)
  target_sources(abc_apps_core PRIVATE src/scale_cuda.cu)
  target_compile_definitions(abc_apps_core PRIVATE ABC_APPS_WITH_CUDA=1)
  target_link_libraries(abc_apps_core PRIVATE CUDA::cudart)
endif()

# This is "our" big slow repo in the practice setup.
abc_add_synthetic_load(abc_apps_core 30)

add_executable(abc-pipeline src/main.cpp)
target_link_libraries(abc-pipeline PRIVATE abc_apps_core)

enable_testing()
add_executable(test_pipeline tests/test_pipeline.cpp)
target_link_libraries(test_pipeline PRIVATE abc_apps_core)
add_test(NAME pipeline COMMAND test_pipeline)
add_test(NAME pipeline_cli COMMAND abc-pipeline --size 4096)

install(TARGETS abc-pipeline RUNTIME DESTINATION bin)
