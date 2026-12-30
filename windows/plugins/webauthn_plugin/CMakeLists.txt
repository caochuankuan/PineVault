# =============================================================================
# PineVault WebAuthn third-party authenticator plugin — standalone CMake project
# =============================================================================
#
# 本 CMakeLists.txt 只构建 WebAuthn 插件 DLL（pinevault_webauthn_plugin.dll）。
# 它是一个**独立**的 CMake 工程，不被 windows/runner/CMakeLists.txt 纳入；
# runner 顶层 CMake 与打包配置不在本文件改动范围内。
#
# 目标平台：Windows 11 24H2（build 26100，minor >= 6725）/ 25H2（build 26200，
# minor >= 6725），Windows SDK >= 10.0.26100.7175。依据：
#   https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/passkeymanager/
#   https://learn.microsoft.com/en-us/windows/security/identity-protection/hello-for-business/webauthn-apis
#
# 注意：本工程当前在 macOS 环境编写，**未在 Windows MSVC 环境下实际编译/链接**；
# 本机无 MSVC / Windows SDK，下方配置仅经过静态 CMake 语法审查。在 Windows 上
# 若出现缺库或缺头文件的链接/编译错误，以 Win11 24H2 + 对应 SDK 的实际报错为准。
# =============================================================================

cmake_minimum_required(VERSION 3.20)
project(pinevault_webauthn_plugin LANGUAGES CXX)

# ---- 语言标准 ----------------------------------------------------------------
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# 仅在 Windows 上构建插件 DLL；非 Windows 平台保留工程可配置，但不生成二进制目标。
if(NOT WIN32)
    message(STATUS "[pinevault_webauthn_plugin] 非 Windows 平台：跳过插件 DLL 目标（仅用于宿主侧纯逻辑测试）。")
endif()

# ---- 源码收集 ----------------------------------------------------------------
# 核心 COM/C++ 源码（src/、src/core/ 等）由并行代理 WinWebAuthnCore 编写。
# 显式列出两级目录的通配：src/*.cpp（宿主桥接层）与 src/core/*.cpp（纯逻辑核心）。
# 不用 GLOB_RECURSE，避免 tests/ 等同级目录被意外纳入；新增 .cpp 后重新
# 配置（cmake -B build）即可被 CONFIGURE_DEPENDS 感知。若源码结构稳定，
# 可改为显式源文件列表。
file(GLOB PV_PLUGIN_SOURCES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/core/*.cpp"
)

# ---- 可选：插件自测 -----------------------------------------------------------
# PV_BUILD_PLUGIN_TESTS 仅在 Windows 上生成 tests/core_test.cpp 可执行文件；
# 非 Windows / MinGW 环境下仅给出说明，不强行编译（COM 入口、WebAuthn 头文件
# 在这些平台不存在）。
option(PV_BUILD_PLUGIN_TESTS "Build the plugin core self-test executable (Windows only)" OFF)
option(PV_COM_DEF_EXPORT "Generate a .def exporting the COM entry points when sources do not use __declspec(dllexport)" ON)
# 当 src/ 侧已导出 EXE server 工厂的 extern C 契约（pv_webauthn_plugin_get_clsid /
# pv_webauthn_plugin_create_class_factory，见 src/plugin_exports.cpp）时打开；
# 默认 ON：EXE server 直接复用 src/ 提供的 COM 类工厂。若契约暂不可用，
# 传 -DPV_PLUGIN_CORE_FACTORY=OFF 回退到 host_main.cpp 内置的 HostFallbackFactory 骨架。
option(PV_PLUGIN_CORE_FACTORY "Link the EXE server against the core-provided COM class factory (extern C contract)" ON)

if(PV_BUILD_PLUGIN_TESTS)
    if(WIN32)
        set(PV_TEST_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/tests/core_test.cpp")
        if(EXISTS "${PV_TEST_SOURCE}")
            message(STATUS "[pinevault_webauthn_plugin] 启用插件自测：${PV_TEST_SOURCE}")
        else()
            message(STATUS "[pinevault_webauthn_plugin] PV_BUILD_PLUGIN_TESTS=ON，但 tests/core_test.cpp 尚不存在，跳过自测目标。")
            set(PV_TEST_SOURCE "")
        endif()
    else()
        message(STATUS "[pinevault_webauthn_plugin] PV_BUILD_PLUGIN_TESTS 在非 Windows 平台不生效：COM/WebAuthn 头文件与入口不可用。")
        set(PV_TEST_SOURCE "")
    endif()
endif()

if(WIN32)
    # ---- 系统 WebAuthn 头文件探测 -------------------------------------------
    # 官方头文件（Learn 索引页）：webauthn.h、webauthnplugin.h、pluginauthenticator.h。
    # 老版本 SDK 可能没有 webauthnplugin.h；探测结果通过编译宏暴露给源码，
    # 源码据此选择系统头或内嵌/本地头。
    include(CheckIncludeFileCXX)
    check_include_file_cxx("webauthnplugin.h" PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H)

    # ---- DLL 目标 ------------------------------------------------------------
    add_library(pinevault_webauthn_plugin SHARED ${PV_PLUGIN_SOURCES})

    set_target_properties(pinevault_webauthn_plugin PROPERTIES
        PREFIX ""
        OUTPUT_NAME "pinevault_webauthn_plugin"
        # Windows 下 SHARED 库默认输出 pinevault_webauthn_plugin.dll；显式固定输出名。
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
        ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
    )

    target_include_directories(pinevault_webauthn_plugin PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/include"
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
    )

    target_compile_features(pinevault_webauthn_plugin PUBLIC cxx_std_17)

    if(PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H)
        target_compile_definitions(pinevault_webauthn_plugin PRIVATE PV_HAS_SYSTEM_WEBAUTHNPLUGIN_H=1)
    endif()

    # ---- MSVC 编译选项 -------------------------------------------------------
    if(MSVC)
        # /W4 警告等级；/utf-8 源文件与执行字符集按 UTF-8；/EHsc 标准 C++ 异常；
        # /permissive- 严格符合标准。
        target_compile_options(pinevault_webauthn_plugin PRIVATE
            /W4 /utf-8 /EHsc /permissive-
        )
    endif()

    # ---- 导出符号决策 ---------------------------------------------------------
    # 检查源码是否已自行使用 __declspec(dllexport)。若已使用，不再生成 .def，
    # 避免同一符号被重复导出。若尚未使用，则生成 exports.def，导出 COM 入口。
    set(PV_SOURCE_USES_DLLEXPORT OFF)
    foreach(_pv_src IN LISTS PV_PLUGIN_SOURCES)
        file(READ "${_pv_src}" _pv_src_text)
        if(_pv_src_text MATCHES "__declspec\\(dllexport\\)")
            set(PV_SOURCE_USES_DLLEXPORT ON)
            break()
        endif()
    endforeach()

    if(PV_COM_DEF_EXPORT AND NOT PV_SOURCE_USES_DLLEXPORT)
        # COM InProc DLL 标准入口（供 DllGetClassObject 激活、自注册/注销调用）。
        # 若核心源码之后改用 __declspec(dllexport) 导出这些入口，
        # 请关闭 PV_COM_DEF_EXPORT，防止重复导出。
        set(PV_DEF_FILE "${CMAKE_CURRENT_BINARY_DIR}/exports.def")
        file(WRITE "${PV_DEF_FILE}"
            "LIBRARY pinevault_webauthn_plugin\n"
            "EXPORTS\n"
            "    DllGetClassObject\n"
            "    DllCanUnloadNow\n"
            "    DllRegisterServer\n"
            "    DllUnregisterServer\n"
        )
        target_link_options(pinevault_webauthn_plugin PRIVATE "/DEF:${PV_DEF_FILE}")
    else()
        message(STATUS "[pinevault_webauthn_plugin] 未生成 .def（源码已自带 dllexport 或 PV_COM_DEF_EXPORT=OFF）。")
    endif()

    # ---- 链接 Windows 系统库 --------------------------------------------------
    # 下列库随 Win11 24H2 SDK 提供；若链接期报缺库，先核对 SDK 版本
    # （>= 10.0.26100.7175）。
    #   webauthn      —— WebAuthn 平台 API（webauthn.h）
    #   bcrypt        —— CNG 加密基元（SHA-256 / 随机数等）
    #   crypt32       —— CryptoAPI / 证书辅助
    #   ole32         —— COM 基础（CoInitialize、CoGetClassObject 等）
    #   oleaut32      —— OLE 自动化
    #   advapi32      —— 注册表、安全描述符
    #   user32        —— 窗口/消息（插件 UI 宿主需要）
    target_link_libraries(pinevault_webauthn_plugin PRIVATE
        webauthn
        bcrypt
        crypt32
        ole32
        oleaut32
        advapi32
        user32
    )
    # Learn 文档标注插件 API（WebAuthNPluginAddAuthenticator 等）来自
    # WebAuthnPlugin.lib / WebAuthnPlugin.dll（webauthnplugin.h）。
    # 若核心源码调用了 WebAuthNPlugin* 系列 API，取消下一行注释链接：
    # target_link_libraries(pinevault_webauthn_plugin PRIVATE WebAuthnPlugin)

    # ---- 自测目标 -------------------------------------------------------------
    if(PV_TEST_SOURCE)
        add_executable(pinevault_webauthn_plugin_test "${PV_TEST_SOURCE}")
        target_include_directories(pinevault_webauthn_plugin_test PRIVATE
            "${CMAKE_CURRENT_SOURCE_DIR}/include"
            "${CMAKE_CURRENT_SOURCE_DIR}/src"
        )
        target_link_libraries(pinevault_webauthn_plugin_test PRIVATE
            pinevault_webauthn_plugin
            bcrypt
        )
        if(MSVC)
            target_compile_options(pinevault_webauthn_plugin_test PRIVATE /W4 /utf-8 /EHsc /permissive-)
        endif()

        # CBOR 自测为独立可执行目标（自带 main），避免与 core_test 合并出现 duplicate main。
        set(PV_CBOR_TEST_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/tests/cbor_test.cpp")
        if(EXISTS "${PV_CBOR_TEST_SOURCE}")
            add_executable(pinevault_webauthn_cbor_test "${PV_CBOR_TEST_SOURCE}")
            target_include_directories(pinevault_webauthn_cbor_test PRIVATE
                "${CMAKE_CURRENT_SOURCE_DIR}/include"
                "${CMAKE_CURRENT_SOURCE_DIR}/src"
            )
            target_link_libraries(pinevault_webauthn_cbor_test PRIVATE
                pinevault_webauthn_plugin
                bcrypt
            )
            if(MSVC)
                target_compile_options(pinevault_webauthn_cbor_test PRIVATE /W4 /utf-8 /EHsc /permissive-)
            endif()
        endif()

        # getAssertion CBOR 通路自测：独立可执行目标（自带 main），与 core_test /
        # cbor_test 分开编译，避免三个测试的 main 符号冲突。
        set(PV_FLOW_TEST_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/tests/get_assertion_cbor_flow_test.cpp")
        if(EXISTS "${PV_FLOW_TEST_SOURCE}")
            add_executable(pinevault_webauthn_assertion_flow_test "${PV_FLOW_TEST_SOURCE}")
            target_include_directories(pinevault_webauthn_assertion_flow_test PRIVATE
                "${CMAKE_CURRENT_SOURCE_DIR}/include"
                "${CMAKE_CURRENT_SOURCE_DIR}/src"
            )
            target_link_libraries(pinevault_webauthn_assertion_flow_test PRIVATE
                pinevault_webauthn_plugin
                bcrypt
            )
            if(MSVC)
                target_compile_options(pinevault_webauthn_assertion_flow_test PRIVATE /W4 /utf-8 /EHsc /permissive-)
            endif()
        endif()

        # makeCredential CBOR 通路自测：独立可执行目标（自带 main），与其余测试
        # 分开编译，避免多个测试的 main 符号冲突。
        set(PV_MC_FLOW_TEST_SOURCE "${CMAKE_CURRENT_SOURCE_DIR}/tests/make_credential_cbor_flow_test.cpp")
        if(EXISTS "${PV_MC_FLOW_TEST_SOURCE}")
            add_executable(pinevault_webauthn_makecredential_flow_test "${PV_MC_FLOW_TEST_SOURCE}")
            target_include_directories(pinevault_webauthn_makecredential_flow_test PRIVATE
                "${CMAKE_CURRENT_SOURCE_DIR}/include"
                "${CMAKE_CURRENT_SOURCE_DIR}/src"
            )
            target_link_libraries(pinevault_webauthn_makecredential_flow_test PRIVATE
                pinevault_webauthn_plugin
                bcrypt
            )
            if(MSVC)
                target_compile_options(pinevault_webauthn_makecredential_flow_test PRIVATE /W4 /utf-8 /EHsc /permissive-)
            endif()
        endif()
    endif()

    # =========================================================================
    # 官方 MSIX COM 进程外服务器（EXE server）目标
    # =========================================================================
    # 对照官方样例 cpp/PasskeyManager.vcxproj 与 App.xaml.cpp：
    #   https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
    # 核心源码编为 OBJECT 库，供本 EXE 与（后续）测试复用；host/host_main.cpp 只做
    # 进程入口与宿主注册命令，不改动 src/、include/、tests/。
    # 注意：核心源码只在本 OBJECT 库编译一次；下面的 EXE 目标通过
    # $<TARGET_OBJECTS:...> 引用这些对象，**不要再把 src/*.cpp / src/core/*.cpp
    # 加进 server 源文件列表**，否则同一翻译单元被编两份会产生 duplicate symbol。
    add_library(pinevault_webauthn_core_obj OBJECT ${PV_PLUGIN_SOURCES})
    target_include_directories(pinevault_webauthn_core_obj PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/include"
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
    )
    target_compile_features(pinevault_webauthn_core_obj PUBLIC cxx_std_17)
    if(MSVC)
        target_compile_options(pinevault_webauthn_core_obj PRIVATE
            /W4 /utf-8 /EHsc /permissive-)
    endif()

    add_executable(pinevault_webauthn_server
        "${CMAKE_CURRENT_SOURCE_DIR}/host/host_main.cpp"
    )
    target_link_libraries(pinevault_webauthn_server PRIVATE
        $<TARGET_OBJECTS:pinevault_webauthn_core_obj>
    )
    set_target_properties(pinevault_webauthn_server PROPERTIES
        OUTPUT_NAME "pinevault_webauthn_server"
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
        ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/$<CONFIG>"
    )
    target_include_directories(pinevault_webauthn_server PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}/include"
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
    )
    target_compile_features(pinevault_webauthn_server PRIVATE cxx_std_17)
    if(MSVC)
        target_compile_options(pinevault_webauthn_server PRIVATE
            /W4 /utf-8 /EHsc /permissive-)
    endif()

    # src/ 导出 extern C 工厂契约后，用 PV_PLUGIN_CORE_FACTORY=ON 打开对接。
    if(PV_PLUGIN_CORE_FACTORY)
        target_compile_definitions(pinevault_webauthn_server PRIVATE
            PV_CORE_FACTORY_AVAILABLE=1)
    endif()

    # 链接系统库。官方样例 vcxproj 仅显式链接 shell32.lib，插件 API 在样例中由
    # webauthn.dll 运行时延迟加载；这里按 Win11 24H2 SDK 常规依赖补齐：
    #   webauthn   —— WebAuthn 平台 API（webauthn.h）
    #   ole32      —— COM（CoRegisterClassObject / CoInitializeSecurity 等）
    #   oleaut32   —— OLE 自动化
    #   advapi32   —— 注册表 / 安全描述符
    #   bcrypt     —— CNG 加密基元
    #   crypt32    —— CryptoAPI 辅助
    #   user32     —— 窗口消息（EXE server 消息循环 / 宿主 UI）
    # 插件管理 API（WebAuthNPluginAddAuthenticator 等）在 host_main.cpp 中按名
    # 运行时解析；若 SDK 提供 WebAuthnPlugin.Lib 且希望静态链接，可取消注释：
    #   target_link_libraries(pinevault_webauthn_server PRIVATE WebAuthnPlugin)
    target_link_libraries(pinevault_webauthn_server PRIVATE
        webauthn
        ole32
        oleaut32
        advapi32
        bcrypt
        crypt32
        user32
    )
endif()
