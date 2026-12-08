add_library(lvpai_print_win32 SHARED print_win32.cpp)
target_compile_features(lvpai_print_win32 PRIVATE cxx_std_17)
target_compile_definitions(lvpai_print_win32 PRIVATE UNICODE _UNICODE NOMINMAX)
target_compile_options(lvpai_print_win32 PRIVATE /W4 /WX /EHsc /utf-8)
target_link_libraries(lvpai_print_win32 PRIVATE winspool gdi32 gdiplus shlwapi windowsapp prntvpt ole32)
set_target_properties(lvpai_print_win32 PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/runner")
