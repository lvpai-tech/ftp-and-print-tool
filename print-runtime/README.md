# 桌面打印内核

此目录记录旧版 Node 内核和升级兼容测试。现行工作台只启动 [Dart 打印内核](../README.md#桌面打印工作台)。以下运行和打包说明仅适用于旧版本。

`src/flutter-bridge.cjs` 是 Flutter 的启动入口。它通过标准输入输出接收命令和返回状态，使用 Node 内置模块调用运营打印接口。Windows 6 寸照片和开头片通过工作台 EXE 旁的 `lvpai_print_win32.exe` 枚举队列、读取状态并送打，逐张观察系统作业。Windows x64 安装包要求 Windows 10 或 11。取片卡 PDF 仍使用单独的打印脚本。macOS 通过本机 CUPS 的 IPP 接口读取驱动上报的缺纸、卡纸及作业状态，根据 `lp` 返回的作业 ID 逐张观察。

Windows 默认从 EXE 旁加载 `print-runtime/`，macOS 还会查找 `.app/Contents/Resources/print-runtime/`。打包脚本从本目录读取源码、系统脚本和示例配置，并加入 Node 和许可证。应用在用户应用支持目录的 `printing/config.json` 中保存打印设备档案、共用打印机 `printer` 和分辨率 `printDpi`。同一队列的旧配置自动沿用，使用过多个队列的旧配置需重新选择。独立 CLI 可通过 `PRINT_AGENT_PRINTER` 指定队列。

Windows 从源码联调打印页见[客户端开发说明](../README.md#windows-开发)。

单独运行 Windows 打印内核时，可用 `LVPAI_WIN_PRINT_HELPER` 指向同一次工作台构建生成的原生程序。程序的 `list`、`status`、`capabilities`、`layout` 可用于无出纸核对。`layout` 参数顺序同 `print`，依次为队列、图片路径、作业名称、份数、送打位图 DPI 和高画质请求（`0` 或 `1`）。内置旧模板升级后自动改用 Win32，自定义命令沿用原配置。

macOS 对应的命令为 `export LVPAI_PRINT_RUNTIME="$PWD/print-runtime"` 和 `export LVPAI_PRINT_NODE="$(command -v node)"`，然后运行 `flutter run -d macos`。

使用 Node 22 从仓库根目录运行 `node --test 'print-runtime/test/*.test.cjs'`。测试使用受控本机服务与命令，实体出纸单独验收。打包方式见[发布手册](../RELEASING.md)。
