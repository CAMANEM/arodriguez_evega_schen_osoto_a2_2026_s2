cmake_minimum_required(VERSION 3.16)
project(dlp_p2 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(DLP_ENABLE_CUDA "Build the CUDA ray-tracing renderer" OFF)
if(DLP_ENABLE_CUDA)
    include(CheckLanguage)
    check_language(CUDA)
    if(NOT CMAKE_CUDA_COMPILER)
        message(FATAL_ERROR "DLP_ENABLE_CUDA is ON, but no CUDA compiler (nvcc) was found")
    endif()
    enable_language(CUDA)
    set(DLP_CUDA_ARCHITECTURE "61" CACHE STRING "CUDA compute capability for the target GPU")
    set(CMAKE_CUDA_ARCHITECTURES "${DLP_CUDA_ARCHITECTURE}")
    message(STATUS "CUDA target architecture: sm_${DLP_CUDA_ARCHITECTURE}")

    find_program(DLP_NVIDIA_SMI_EXECUTABLE nvidia-smi)
    if(DLP_NVIDIA_SMI_EXECUTABLE)
        execute_process(
            COMMAND "${DLP_NVIDIA_SMI_EXECUTABLE}"
                --query-gpu=name,compute_cap,driver_version --format=csv,noheader
            RESULT_VARIABLE DLP_NVIDIA_SMI_RESULT
            OUTPUT_VARIABLE DLP_NVIDIA_GPU_INFO
            OUTPUT_STRIP_TRAILING_WHITESPACE
            ERROR_QUIET
        )
        if(DLP_NVIDIA_SMI_RESULT EQUAL 0 AND NOT DLP_NVIDIA_GPU_INFO STREQUAL "")
            message(STATUS "Detected NVIDIA GPU: ${DLP_NVIDIA_GPU_INFO}")
        else()
            message(WARNING "nvidia-smi could not query a usable GPU; CUDA build remains enabled")
        endif()
    else()
        message(WARNING "nvidia-smi was not found; CUDA hardware will be checked at runtime")
    endif()
endif()

include(CTest)
add_subdirectory(ray_tracing)
add_executable(plot_benchmark scripts/plot_benchmark.cpp)

message(STATUS "dlp_p2 targets: rt_benchmark")
