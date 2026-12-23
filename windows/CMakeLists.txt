cmake_minimum_required(VERSION 3.21)
project(udiff-gui LANGUAGES CXX RC)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)

# Directory holding UDiffBridge.dll and its import library, from `swift build --show-bin-path`.
set(UDIFF_SWIFT_BIN "" CACHE PATH "Swift build products directory")
if(NOT EXISTS "${UDIFF_SWIFT_BIN}/UDiffBridge.dll")
  message(FATAL_ERROR "UDIFF_SWIFT_BIN must point at a Swift build containing UDiffBridge.dll (use scripts/build-windows.ps1)")
endif()

find_package(Qt6 6.8 REQUIRED COMPONENTS Widgets Test)

add_library(UDiffBridge SHARED IMPORTED)
set_target_properties(UDiffBridge PROPERTIES
  IMPORTED_LOCATION "${UDIFF_SWIFT_BIN}/UDiffBridge.dll"
  IMPORTED_IMPLIB "${UDIFF_SWIFT_BIN}/UDiffBridge.lib")

add_library(udiff-gui-lib STATIC
  bridge.cpp theme.cpp diffview.cpp commenteditor.cpp sidebar.cpp opendialog.cpp mainwindow.cpp)
target_include_directories(udiff-gui-lib PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(udiff-gui-lib PUBLIC Qt6::Widgets UDiffBridge user32)

qt_add_executable(udiff-gui WIN32 main.cpp udiff-gui.rc)
qt_add_resources(udiff-gui icon PREFIX "/" BASE "${CMAKE_CURRENT_SOURCE_DIR}/../Resources" FILES "../Resources/AppIcon.png")
target_link_libraries(udiff-gui PRIVATE udiff-gui-lib)

enable_testing()
qt_add_executable(gui-test tests/gui_test.cpp)
target_link_libraries(gui-test PRIVATE udiff-gui-lib Qt6::Test)
add_test(NAME gui-test COMMAND gui-test)
