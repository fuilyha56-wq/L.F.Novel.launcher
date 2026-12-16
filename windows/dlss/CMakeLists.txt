cmake_minimum_required(VERSION 3.15)
project(lfn_dlss_probe LANGUAGES CXX)

add_executable(lfn_dlss_probe dlss_probe.cpp)
target_compile_features(lfn_dlss_probe PRIVATE cxx_std_17)
target_compile_definitions(lfn_dlss_probe PRIVATE UNICODE _UNICODE)
target_compile_options(lfn_dlss_probe PRIVATE /W4 /WX /EHsc /utf-8)
target_link_libraries(lfn_dlss_probe PRIVATE dxgi d3d12)
set_property(TARGET lfn_dlss_probe PROPERTY
  MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

include(ngx_sdk.cmake)
add_library(lfn_nr_bridge SHARED bridge/bridge.cpp)
# Feature 18 resolves its caller module; keep the documented NGX module name.
set_target_properties(lfn_nr_bridge PROPERTIES OUTPUT_NAME "lfn_nvngx")
target_include_directories(lfn_nr_bridge PRIVATE "${LFN_NGX_SDK}/include")
target_compile_options(lfn_nr_bridge PRIVATE /W4 /EHsc /Ob0 /utf-8)
target_compile_definitions(lfn_nr_bridge PRIVATE UNICODE _UNICODE)
set_property(TARGET lfn_nr_bridge PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")

add_executable(lfn_dlss_worker dlss_worker.cpp dlss_gpu.cpp dlss_ngx.cpp)
target_compile_features(lfn_dlss_worker PRIVATE cxx_std_17)
target_include_directories(lfn_dlss_worker PRIVATE "${LFN_NGX_SDK}/include")
target_compile_definitions(lfn_dlss_worker PRIVATE UNICODE _UNICODE)
target_compile_options(lfn_dlss_worker PRIVATE /W4 /WX /EHsc /U_DEBUG /utf-8)
target_link_libraries(lfn_dlss_worker PRIVATE lfn_nr_bridge
  "${LFN_NGX_SDK}/lib/nvsdk_ngx_khr_s.lib" d3d12 dxgi advapi32 user32)
set_property(TARGET lfn_dlss_worker PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded")
