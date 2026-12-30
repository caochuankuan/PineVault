cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Keep non-ASCII window titles intact regardless of the Windows system locale.
target_compile_options(${BINARY_NAME} PRIVATE /utf-8)

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# --- PineVault Auto-Type module (auto_type/) -------------------------------
# Explicit source list: test/ subdirectory is excluded by construction; the
# headers include their sibling headers from the same directory, so both the
# subdirectory and the runner root are on the include path.
target_sources(${BINARY_NAME} PRIVATE
  "auto_type/auto_type.cpp"
  "auto_type/auto_type_template.cpp"
  "auto_type/auto_type_picker.cpp"
)

# --- PineVault local named-pipe IPC module (pipe_ipc/) ---------------------
target_sources(${BINARY_NAME} PRIVATE
  "pipe_ipc/pipe_frame.cpp"
  "pipe_ipc/pipe_ipc_server.cpp"
)

target_include_directories(${BINARY_NAME} PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/auto_type"
  "${CMAKE_CURRENT_SOURCE_DIR}/pipe_ipc"
)

# Win32 system libraries required by the modules above:
#   user32   RegisterHotKey/SendInput/clipboard/foreground-window APIs (auto_type)
#   advapi32 token/SID/security-descriptor APIs (pipe_ipc_server ACL)
#   crypt32  DPAPI CryptProtectData/CryptUnprotectData (device_key_store.h)
#   shell32  SHGetFolderPathW app-data resolution (device_key_store.h)
target_link_libraries(${BINARY_NAME} PRIVATE user32 advapi32 crypt32 shell32 comctl32 uiautomationcore oleaut32 ole32)

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
