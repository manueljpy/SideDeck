cmake_minimum_required(VERSION 3.10)
project(libebur128 LANGUAGES C)

add_library(ebur128 STATIC ebur128.c)
set_target_properties(ebur128 PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(ebur128
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/queue"
)
target_compile_definitions(ebur128 PRIVATE _USE_MATH_DEFINES)

find_library(EBUR128_MATH_LIBRARY m)
if(EBUR128_MATH_LIBRARY)
  target_link_libraries(ebur128 PUBLIC ${EBUR128_MATH_LIBRARY})
endif()
