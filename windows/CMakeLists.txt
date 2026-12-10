cmake_minimum_required(VERSION 3.20)
project(CleanQuitWindows VERSION 2.5.1 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

if(MSVC)
    add_compile_options(/utf-8 /W3 /EHsc /DUNICODE /D_UNICODE /DNOMINMAX /DWIN32_LEAN_AND_MEAN)
endif()

add_library(cleanquit_core STATIC
    src/core.cpp
    src/media.cpp
)

target_include_directories(cleanquit_core PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(cleanquit_core PUBLIC
    user32
    gdi32
    gdiplus
    shell32
    ole32
    oleaut32
    comctl32
    psapi
    shlwapi
    dwmapi
    mmdevapi
    mfplat
    mfreadwrite
    mfuuid
    wmcodecdspuuid
    advapi32
)

add_executable(CleanQuit WIN32
    src/app_ui.cpp
    resources/CleanQuit.rc
    resources/CleanQuit.manifest
)
target_link_libraries(CleanQuit PRIVATE cleanquit_core)

enable_testing()
add_executable(CleanQuitWinTests
    tests/test_main.cpp
)
target_link_libraries(CleanQuitWinTests PRIVATE cleanquit_core)
add_test(NAME CleanQuitWinTests COMMAND CleanQuitWinTests)
