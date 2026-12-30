# Auto-Type module integration snippet.
#
# Paste these statements into windows/runner/CMakeLists.txt (or include this
# file from it). The runner executable target is named ${BINARY_NAME}.
# This file is NOT referenced by the top-level build on its own; the
# integration agent wires it into the runner CMakeLists.

# --- Sources ----------------------------------------------------------------
target_sources(${BINARY_NAME} PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/auto_type/auto_type.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/auto_type/auto_type_template.cpp"
)

# --- Linked system libraries -------------------------------------------------
# RegisterHotKey / WM_HOTKEY, SendInput, GetForegroundWindow, clipboard APIs.
target_link_libraries(${BINARY_NAME} PRIVATE user32)

# ole32 is reserved for a future UI Automation (UIA) target-field resolver.
# Link it only when that feature is enabled; it is unused today.
# target_link_libraries(${BINARY_NAME} PRIVATE ole32)

# The headers are included from the same directory as the sources, so no
# extra target_include_directories() entry is required.
