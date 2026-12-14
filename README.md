# 帧集快拍客户端

独立 Flutter 应用，共用 Windows / macOS / iOS 的 Dart 上传队列；苹果端包含原生目录授权代码，待 Mac 编译及真机验收。

公开仓可用 GitHub Actions 打 **macOS 个人跨机包**：仓库 Actions 页手动运行 `Build macOS`，下载 Artifact `lvpai-ftp-macos-personal`。解压后双击「打开旅派客户端.command」；其他 Mac 首次需右键打开或「仍要打开」。包内含临时签名的 `.app`与说明。正式对外分发仍须按 [RELEASING.md](RELEASING.md) 签名与公证，不能把本个人包当公证安装包。

同一工作流生成 Apple 芯片个人 DMG，挂载后将应用拖入「应用程序」。需要 CDN 下载链接时，按发布手册将已有产物分块上传到 COS。 [macOS 内测 DMG 的 COS 存档](RELEASING.md#macos-内测-dmg-的-cos-存档)

Windows 和 macOS 的 Dart 打印内核随工作台启动。Windows 在工作台进程内调用 Win32 打印库，macOS 连接系统 CUPS。

拷到 Mac 后的完整运行、签名和测试步骤见 [APPLE_TESTING.md](APPLE_TESTING.md)。

## 设计与维护

Windows 和 macOS 工作台首页提供「上传照片」与「打印照片」。上传默认连接 `https://hilvpai.com`。「上传照片」打开本机机位列表，可逐个申请和绑定机位。运营审核后，由申请电脑自动领取并激活该机位的上传凭据。持有机位 ID 和机位密钥时也可手动绑定。

源码边界：

| 文件 | 职责 |
| --- | --- |
| `lib/main.dart` | 启动入口 |
| `lib/app.dart` | 应用主题及页面入口 |
| `lib/ui/transfer_page.dart` | 机位列表、申请及上传详情入口 |
| `lib/profile_store.dart` | 系统安全存储，界面不处理存储格式 |
| `lib/auto_upload/station_upload.dart` | 单机位收图目录、启停、导入与旧目录切换 |
| `lib/auto_upload/cos_upload.dart` | 申请上传会话、直传 COS、确认上传及查询归集状态 |
| `lib/ui/auto_upload_panel.dart` | 自动模式设置、状态与任务列表 |
| `lib/auto_upload/folder_uploader.dart` | 稳定检测、扫描补偿、任务调度与重试 |
| `lib/auto_upload/journal.dart` | 队列追加日志、恢复与独占锁 |
| `lib/auto_upload/folder_access.dart` | 平台目录授权通道，苹果端使用原生安全书签 |
| `lib/release/update_service.dart` | 平台与通道清单校验、下载及完整性核验 |
| `lib/ui/update_button.dart` | 手动检查更新、下载进度与打开安装包 |
| `site/`、`tool/package_release.py` | 独立静态下载页与本地打包工具 |
| `windows/`、`macos/`、`ios/` | 各平台原生工程与权限 |

工作台通过运营 API 获取机位专属上传授权，将原片直传 COS，再查询服务端入库与归卡状态。生产已停用 FTP 收图，旧版 FTP 传输和手动批次源码仍保留，相关测试已移除。

在上传队列打开某张照片，框选卡面六位号码并点击「识别尾号」。成功识别后，工作台将候选上报到同一张照片的上传记录，已入库的照片也可补报。运营可在机位收图详情查看「工作台 OCR 候选」。上报未获确认时，可以重新识别来重试。独立选图识别仅显示本地候选。人工尾号不触发自动归集，人工归集使用照片批次的「确认归集」。

桌面自动收图先尝试解码一维条码。解码失败后，随包的 YOLOX-Nano 检测太阳码和一维条码图案。任一类别的物体置信度与类别分数乘积达到 `0.30`，就标为「取片卡照片」。标记保存在本机上传任务，并随同一上传会话送达运营后端。后端支持时，工作台照片批次、打印查看批次和运营照片管理都显示该标记。结束照确认与卡归属沿用后端验卡流程。

自动 OCR 保留条纹附近的号码定位。对已检测到的取片卡照片，还会寻找横排或竖排的深色印刷字符，横排尝试 0° 和 180°，竖排尝试 90° 和 270°。即使条形码被遮挡，只要卡面仍能检出、印刷行清晰，就有机会读出号码。至少两个选区一致读出前缀和六位数字才记录候选，结果冲突记为 `AMBIGUOUS`。新上传的取片卡照片随首次会话提交完整印刷号（1 至 10 位大写字母、横杠和六位数字）。服务端优先验条码，读不到时按景区、唯一尾号、制卡批次印刷前缀、卡状态和机位核验，核验通过作为结束照进入原归批流程。已完成扫描的上传记录不会因升级而重新扫描。

图案检测和 OCR 分别记录失败并按 30、120、300 秒退避，成功后恢复正常。退避期间可以继续条码检查与原片上传。

桌面端「上传照片 → 照片批次」中，所有非空批次均可「重新识别」，批量选片时暂时隐藏。单张卡照会直接打开，多张候选或无法确定卡照时先选照片。工作台读取批次大图，先扫条形码，再尝试四向 OCR，失败或冲突时可框选六位数字。读取和识别不会重新上传或补报号码。已归批、待复核或只读时仅供核对，已有卡号会在弹窗中显示。

有操作权限且有可处理游客照的未归批批次（缺少结束照、结束照未匹配、结束照后收图）可继续「核对归集」或手填号码。识别来源若可修改，默认按卡片照保存，已标记的结束照仅供核对。多张卡照或超过单次处理上限时，先手选对应的游客照。点击「确认归集」后才提交。打印页的原有单张识别操作保持不变。


体积基线（Windows x64 release 0.3.0+3，2026-11-18）：ZIP为12,285,224字节，约11.7 MiB。
完整包包含EXE、Flutter引擎、插件DLL和data；SDK、编译器、源码、测试与业务照片不打进发布包。
这是该版本构建实测，并非后续版本的体积保证。

### 工作台时间

打印工单、生成进度、打印机读数、打印记录、机位入库和照片收图均按北京时间显示。业务日期筛选也按北京时间选取，接口边界带 `+08:00`。新增界面从 ISO 时间点或 Unix 时间戳取值时，统一使用 [workstation_time.dart](lib/workstation_time.dart) 转显示字段。持久化、排序、签名过期判断和机器诊断文件使用原始时间点。

照片批次接口以无偏移的 `shotAt` 返回拍摄钟点，切分预览按原钟点展示。收图时间 `receivedAt` 按它的时区偏移换算到北京时间。

## 桌面打印工作台

打印照片页点「自动打印」旁的「打印队列」，左右滑动或用箭头切换设备，列内上下查看系统作业。队列只读，每 5 秒刷新。作业离开队列后仍需核对出纸。点「故障详情」查看事件、技术信息或复制诊断。自动打印开启时，重检恢复就绪后可能继续接单。

在打印页「景区密钥档案 → 添加景区」输入从旅派运营后台获取的工作台打印密钥，再激活对应档案。每个档案只拉取该密钥授权的景区任务，各景区共用「打印设置」中选定的 6 寸照片打印机。打印中或自动打印开启时无法切换景区。

打印运行、设备配置和逐张恢复由 [Dart 内核](lib/printing/native/print_runtime.dart)管理，打包见[发布手册](RELEASING.md)。景区档案名称应取自该档案密钥的服务端鉴权结果，验证两把景区密钥时分别检查显示名称与待打印列表。

「打印照片 → 生成中」的单张重试需要服务端返回 `retryVersion`。当前源码点击后直接调用 `regenerate`，可能再次计费。0.4.5+37 没有此入口。

「打印本单」和「重新打印」的选片在领单并保存本机恢复记录后关闭弹窗。工单行显示准备、送打及回写进度，打印期间可查单、刷新及切换自动打印。「取消本单」停止后续送打并尝试取消该单在途作业，出纸不确定时保留待核对。

### 打印开发与排障

| 改动 | 入口 |
| --- | --- |
| 页面、工作台启停与只读状态 | [print_bridge.dart](lib/printing/print_bridge.dart) |
| 选片受理、后台送打、单单取消、逐张恢复和结果回写 | [print_execution.dart](lib/printing/native/print_execution.dart) |
| Windows 队列、驱动列表、作业状态和取消 | [windows_spooler.dart](lib/printing/native/windows_spooler.dart) 直接调用系统 Winspool |
| Windows 纸型、驱动首选项、照片及取片卡送打 | [windows_printing.dart](lib/printing/native/windows_printing.dart) 调用同进程原生库 |
| macOS 队列、纸型、送打、状态和取消 | [cups.dart](lib/printing/native/cups.dart) 连接本机 CUPS |
| 配置、恢复文件和本机打印租约 | [print_store.dart](lib/printing/native/print_store.dart) |

先写入待核对记录，再调用系统送打。系统返回作业编号后更新记录，用原作业编号和文档名核对状态。遇到已送打但结果未知的作业，保留记录走核对流程。平台差异集中在设备适配器，通过系统打印 API 扩展功能。

macOS 的「打印设置」显示 CUPS 报告的队列默认分辨率及支持档位。6 寸照片和开头片按队列驱动选定的分辨率送打。需调整相纸、画质或队列时，可从工作台打开系统「打印机与扫描仪」。

Windows 在「打印设置」的队列齿轮中提供「打印机参数」。相纸、画质和驱动输出分辨率按队列保存，只有通过当前驱动校验的选项才可应用。选择「跟随驱动」清除该项的覆盖。现有队列的参数和自动派单逐项保存，打印机位置备注在点「完成」时保存。新队列点「添加此打印机」确认。双向打印及 Epson 高级调节仍在「打开系统打印首选项」中设置。照片使用 4 × 6 英寸，送打位图按作业画布生成。取片卡沿用单独的队列和纸型。

Windows Release 构建后，可从此目录运行 `python -X utf8 tool/windows_photo_print_smoke.py "EPSON L8050 Series" --media 325 --quality HighQuality`，查询驱动、验证已选配置并输出横竖样张的布局读数。在装有 4 × 6 相纸的测试队列上添加 `--print`，送打一张合成样张并尝试按作业 ID 读取队列参数。

Windows 本地验收已核对 L8050 样张作业的纸型、介质和分辨率，Windows 队列记录已打印一页。纸样尺寸、边距和画质的目视验收待确认。

试印遇到队列离线、暂停或拒收时，可以重新检测原队列，或选择已就绪的备用照片队列。确认后，工作台将它设为手动及试印默认队列。关闭提示后回到预览手动重新试印。

修改打印后运行 `flutter analyze --no-pub`、`flutter test --no-pub` 和 `dart --packages=.dart_tool/package_config.json tool/print_lease_smoke.dart`。前两项走常规 Flutter 检查，租约冒烟覆盖同进程热重启模型和受控强退。涉及 Win32 或 CUPS 纸型、出纸状态时，在对应平台用真实队列补验。托盘窗口单实例可在隔离 Windows 会话运行 [single-instance-smoke.ps1](tool/single-instance-smoke.ps1)。

在首页「更多操作 → 打印取片码 → 排版设置」可自定义纸张宽与长，默认 80 × 120 mm。画布支持拖动太阳码、条形码和编号，也可输入坐标和尺寸，或对选中的元素点击「左右居中」。预览的太阳码来自[微信官方小程序示例](https://github.com/wechat-miniprogram/miniprogram-demo)。工作台生成的新 PDF 和试打样张只打印太阳码、条形码和编号。旧批次沿用各自纸型及卡面。排版按本机的服务地址、人员及景区保存。「试打一张」使用当前草稿，无需生成取片码批次。

在 Windows 点击「应用排版」时，工作台会为已保存的取片卡队列配置纸型。首次使用时自动识别唯一的 Zenpert 4T530 队列。需要人工选择时，在「配置取片卡打印机」选好并保存即可。工作台复用可用的现有规格，或验证驱动能使用自定义尺寸后登记 Windows 纸型。驱动能使用自定义尺寸时可直接试打，登记权限由 Windows 队列决定。纸型配置失败时排版仍会保存，界面会显示需检查的队列和尺寸。确认送打时按样卡草稿或批次 PDF 的纸型复检。照片打印队列在「打印设置」配置。

macOS 取片卡确认窗检查队列公布的固定纸型和自定义尺寸范围。送打前逐页核对 PDF 尺寸，按匹配的纸型原尺寸输出。

「打印取片码」把生成数量与「生成 PDF」放在同一区域，「打印配置」显示当前纸型及已保存的打印机。桌面端「最近导出」按批次与规格、状态、操作三列显示，窄窗改为逐行堆叠。单个文件可直接选择保存位置，多卷可选单卷或整批 ZIP。打印单卷直接确认打印机，多卷先选择所需的 PDF 分卷。已有 Excel 批次可继续下载。

切换到「A4 批量打印」后，默认 63.5 × 90 mm 单卡每页排 3 列 × 3 行，已有单卡排版按所设纸型计算初始行列数。新批次生成一页，数量由列数乘以行数得出。裁切后的单卡尺寸和码位来自当前景区的「单张排版设置」。新拼版从 210 × 297 mm 纸张的左上角开始排列，页边距为 0 mm。整组超出纸面时提示当前单卡最多可排的行列数，并停用生成和试打。预览显示码位及裁切线，试打用样码。历史批次使用原快照，待确认的提交重试时沿用原数量、卡面和请求编号。A4 打印队列单独配置，送打前核对系统队列是否支持 A4，再按原尺寸、纵向、单面送打。

## 两台电脑接续开发

CI 和 `.fvmrc` 固定 Flutter **3.50.0 / Dart 3.14.0**。复现该版本时先运行 `fvm install`，再将下述 `flutter` 替换成 `fvm flutter`。Windows 本地开发已用用户级 Flutter 3.50.1 验证。
`pubspec.lock`和三个原生工程均需进Git；`.dart_tool`、SDK和build目录在每台机器重新生成。
不要把Windows的build、缓存或本机SDK复制到Mac。可复制整个源码目录（排除缓存），或使用本轮提供的独立源码包。

Mac需要安装Xcode及命令行工具，并按`flutter doctor -v`补齐当前依赖要求。
Mac 依赖、原生构建和签名按 [Apple 测试手册](APPLE_TESTING.md) 执行。以下为锁定依赖和常规回归入口。

```sh
flutter --version
flutter doctor -v
export PUB_HOSTED_URL=https://pub.dev
export FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
flutter pub get --enforce-lockfile
flutter analyze
flutter test
```

已为macOS Debug/Profile及Release补充外连网络、用户选择文件只读、安全书签及Keychain配置。
Mac首次运行仍需核验签名、Keychain保存后重启恢复、中文文件名和多图上传；Windows不能代替这些验收。
签名团队、证书和账号由各机器配置，不提交个人签名凭据，不关闭App Sandbox来绕过权限问题。
不要变更Bundle ID来解决签名，否则可能无法读取原应用的Keychain配置。

iPad沿用`ios/`工程，已增加Keychain权限、局域网用途说明、系统目录选择和本机CameraInbox目录、
书签恢复及前后台监听停止逻辑；仍需在Mac上配置签名，编译并完成真机验收。

## 自动监听

新机位绑定后，在详情点击「选择收图文件夹」，把所选路径设为相机软件的导出目标，再点击「开始监听」。手动补片可使用「导入照片」或在桌面端把照片拖入机位详情。多台摄影电脑可由现场管理员将各机位的收图目录单独设为局域网共享，并授权对应账号投递。

- 已配置的托管目录继续使用。自选目录包含子文件夹，同一目录及其上、下级目录由同一机位独占。暂停和从本机移除后的自选目录仍为原机位保留，重新绑定同一机位时可恢复。
- 文件大小和修改时间连续稳定 3 秒后，复制到应用私有待传区。能标准化时使用处理后的副本，解析或转码失败时使用原字节，按实际待传内容计算 SHA-256 后入队。
- 文件事件加每 2 秒补扫。照片首次被发现时保存队列位置，文件写完后进入上传准备。若补扫发现多张照片且无法确定顺序，上传页会请你选择下一张。
- 上传任务使用服务端签发的 COS PUT 地址。机位之间并发，每个机位前一张确认已入库后才上传下一张。全机最多 3 个 COS 上传会话同时传输。队首原片还在写入、被移走或传输失败时，机位详情会标出该文件。将原片放回，或按提示重试后继续。
- 网络失败最多自动尝试 3 次，之后保留失败任务供手动重试；停止会等待当前文件结束，原照片不删除。
- 来源和目标对应的任务日志在系统应用支持目录 `auto-upload/`，每次状态变化刷盘；
  重启后自动恢复已启用的监听和未完成任务。存量机位可点击「恢复旧目录监听」，沿用原日志和待传副本。需要补传目录已有照片时，可在启动前选择「补扫目录已有照片」。换目录请在两个拍摄批次之间停止投递，待原目录队列处理完后点击「更换收图文件夹」，更改相机导出位置并手动开始监听。
  日志不含机位密钥，但包含本地文件路径；待传副本占用磁盘，成功后清理。
- 桌面端可在托盘继续监听，退出前须停止监听及活动任务。iOS 回到前台时恢复启用的监听。

Windows 已在蓝月谷 A99 用合成照片复验 COS 直传和后台归卡。现场实拍、移动端和 macOS 真机仍待验收。
macOS 和 iPad 为每个自选目录保存独立安全书签。已有机位可沿用旧书签恢复旧目录，授权失败时可在对应机位重新选择同一目录。iPad 仅支持前台监听，云盘照片请先下载到本机。

## Windows 开发

使用 PowerShell 7、Flutter 和 Visual Studio 的 Desktop development with C++ 工作负载。先从系统托盘退出已运行的工作台，再在本目录启动源码调试。

```powershell
.\run-windows.ps1
```

脚本从 `PATH` 或 `%USERPROFILE%\develop\flutter` 查找 Flutter，也可用 `-Flutter` 指定 `flutter.bat`。保存 Dart 修改后，在运行终端按 `r` 热重载，修改入口或初始化逻辑后按 `R` 热重启。修改 Windows 原生代码、或依赖后，按 `q` 退出并重跑命令。

启动前在终端显示 Epson L8050 专用驱动和打印队列状态。加 `-WhatIf` 可检查状态而无需启动 Flutter。驱动安装入口在工作台 `Setup.exe`。爱普生的「软件更新」弹窗可在其窗口内选择自动检查方式。

在使用 Zenpert 4T530 打印取片码的电脑上，打开 `Setup.exe`，如出现「安装取片码打印驱动」选项，勾选后按提示下载安装。向导会打开 [Seagull 官方驱动页](https://www.bartendersoftware.com/cn/resources/printer-drivers/zenpert/zenpert-4t530)，装完后点击「确定」检查 Windows 驱动登记。驱动已登记的电脑跳过此选项，静默更新跳过安装引导。连好打印机并在 Windows 添加队列后，在工作台「取片卡」送打时选择对应队列。工作台使用已生成的卡面 PDF 和系统打印队列，无需购买 BarTender。

上传使用系统安全存储中的机位档案。联调其他环境时，通过 Flutter 的 `--dart-define=LVPAI_WORKSTATION_API_BASE=<HTTPS 网关地址>` 指定该环境的 HTTPS 网关根地址，再用对应环境签发的机位凭据配置。旧档案的网关地址与当前网关一致时可直接使用，切换网关后需填写当前网关的机位凭据。打印运营 API 默认是 `https://hilvpai.com/api/operation`，可在启动前用 `PRINT_AGENT_BASE` 显式选择；打印页需激活对应景区密钥档案。

Windows 本地 Debug 构建已通过用户级 Flutter 3.50.1 验证。需要复现 CI 时使用上文的 FVM 配置。严格校验依赖锁文件时运行 `flutter pub get --enforce-lockfile`；下载工具链和依赖的镜像配置见上文的接续开发步骤。
2026-11-18 已通过管理员命令补齐 **C++ CMake tools for Windows**、
**Desktop development with C++** 工作负载及 **C++ ATL**（安全存储插件编译所需）。
Windows release 构建通过，EXE 为 `build/windows/x64/runner/Release/lvpai_ftp_client.exe`。
0.3.0 测试通道便携包为 `build/releases/test/windows-x64/lvpai-ftp-0.3.0-3-windows-x64.zip`，解压后运行 EXE。
发布需打包整个 `build/windows/x64/runner/Release/`，不能只复制 exe。
macOS / iPad 的构建、签名及真机验证需在 Mac 上完成；当前未验证苹果端。

## 表单组件

上传与打印工作台的表单弹窗使用 [WorkstationFormDialog](lib/ui/workstation_form_dialog.dart)。标题和关闭按钮位于顶部，次要操作和主操作在底部靠右。短窗口滚动正文，标题和操作区保持可用。保存期间需要阻止退出时，同时关闭标题栏按钮并沿用路由的退出保护。

上传与打印工作台的单选字段统一使用 [DropdownField](lib/ui/dropdown_field.dart)。打印机、工作景区和申请景区选择启用搜索。带翻月控件的收图日期复用 [AnchoredDropdown](lib/ui/anchored_dropdown.dart) 的浮层定位。照片和工单的动作使用操作菜单。

改动下拉选择时，在默认和窄窗口下验证以下行为。

- 表单下拉与触发框同宽。顶栏景区下拉右对齐，可加宽以容纳搜索框和景区名。浮层优先从下方展开，空间不足时向上展开或限高滚动，始终与触发框留出间距。
- 展开和收起时，弹窗尺寸、输入框和提交按钮的位置保持稳定。长列表能滚到最后一项并选中。
- 选择、按 Esc 或点击浮层外部时收起列表。外部点击仍交给原控件处理，已填写的内容保留。

可复制的只读文案统一使用 [WorkstationSelectableText](lib/ui/workstation_selectable_text.dart)，尤其是会刷新的状态、错误和日志。该组件用 `SelectionArea` 包住普通文本，避开 Flutter 3.50 macOS 无障碍桥的编辑节点崩溃。组件测试覆盖语义更新，并检查业务源码里的直接调用。修改 Mac 界面后，在启用 VoiceOver 或其他 AX 客户端的真机复验状态刷新与输入焦点切换。

回归用例见[公共浮层](test/dropdown_field_test.dart)、[打印权限申请](test/printing_workstation_test.dart)、[机位申请](test/workstation_enrollment_test.dart)、[照片归集与筛选](test/photo_batch_page_test.dart)和[打印机设置](test/workstation_shell_test.dart)。

## Git 边界

保留 lib、test、pubspec.yaml、pubspec.lock、analysis_options.yaml 及原生 runner 工程。
忽略 SDK、依赖缓存、生成代码、构建输出、临时图片、本地配置和凭据；不忽略锁文件。
业务照片和 FTP 账号不得写进代码、测试报告或仓库。

## 测试

依赖就绪后运行 `flutter analyze --no-pub` 和 `flutter test --no-pub`。上传回归可单独运行 `flutter test --no-pub test/cos_upload_test.dart`，使用回环 HTTP 服务验证上传授权、原片传输、重试、确认和队列恢复。实际 COS 入库、结束照归卡及目录授权仍需对应环境验收。

历史记录（2026-11-18，0.3.0+3） `flutter analyze` 无问题，配置隔离FTP后全部17项测试通过。
覆盖375/768/1280布局、日志恢复/损坏拒绝/独占锁、真实FTP传输、慢写与重启补扫、冲突保护、
有限重试与中断恢复、受控苹果目录授权通道，以及更新清单/下载校验和失败清理。
证据为父仓 `.local/ftp-release-{analyze,all-tests}.log`，不入Git。
苹果目录通道测试不代替原生Swift编译、系统选择器/Keychain和真机验收；真实相机/WiFiSD也尚未验收。

## 发布与更新（0.3.0）

复用现有安卓版本管理的 COS/CDN 上传和管理权限，新增 Windows、Mac 两种架构及 iPad/iOS 产品。
桌面端提供「检查更新」，下载后验证大小和 SHA-256，再由用户打开安装包；iOS 仅打开正式 Apple 安装入口。
下载页是 `site/` 内的纯静态文件，无浏览器运行时或服务端随客户端打包。
发布操作、Mac 签名和版本路径见 [RELEASING.md](RELEASING.md)，苹果测试见 [APPLE_TESTING.md](APPLE_TESTING.md)。

Windows 0.3.0+3 测试 ZIP 为 12,285,224 字节（约 11.7 MiB），尚未签署 Windows 代码签名。
新增更新功能后静态检查通过，17 项客户端测试通过（含回环 FTP 真实传输）；
管理发布/清单 5 项受控测试和下载页桌面/手机浏览器测试通过。
上述记录是 2026-11-18 的本地构建结果。发布渠道与签名要求见[发布手册](RELEASING.md)。


## 上传前照片标准化

自动监听和手动导入共用待传队列。文件写入稳定后，工作台尝试标准化及识别结束照。解析或转换失败时继续上传原始副本，服务端按实际内容返回入库结果。

- 普通 JPEG、PNG 保留原字节。
- JPEG 的 EXIF 方向值为 0 时，取片码预览可按原像素方向处理。部分微信照片在 JPEG 结束标记后带 24 字节校验尾部，匹配固定前缀且 MD5 校验通过时，只从待传副本去除尾部。
- MPO 和内部包含 MPF 索引的 JPG，按索引取代表图。没有代表图标记时使用唯一的基线主图。缩略图不入队。上传副本移除主图内的 MPF 索引，保留 JPEG 压缩像素、EXIF 和 ICC。
- `.heic`、`.heif` 和 `.hif` 通过系统解码器转为 JPEG。方向应用到输出画面，已有的 EXIF 拍摄时间、时区偏移和亚秒字段随副本上传。Windows 转换依赖可用的 HEIF/HEVC 系统解码器。
- `.cr3`、`.cr2`、`.arw`、`.nef`、`.raf`、`.rw2`、`.orf`、`.pef` 和 `.dng` 由随包 LibRaw 显影为 JPEG，保留相机记录的拍摄时间到秒。同目录、同文件名主体且原始拍摄时间相同的 RAW 和 JPEG，在 COS 队列保留先入队的一份。
- 单页 TIFF（`.tif`、`.tiff`）、静态 WebP 和静态 AVIF 转为 8 位 JPEG。转换会应用方向，现有 EXIF 拍摄时间、时区偏移和亚秒字段随副本上传，透明区域铺白。
- 相机源文件保留。转换后再计算待传文件的摘要和大小。队列重试使用已生成的副本，历史归卡照片保留已有结果。

RAW 兼容性按相机型号和压缩模式验证。随包 LibRaw 的部分有损、浮点 HDR DNG 变体可能无法显影。服务端收图按 JPEG/PNG 校验，无法入库的文件在工作台显示服务端失败结果。目标相机、HEIF HDR 与苹果设备待实机验收。[RawKit 格式与构建说明](https://pub.dev/packages/rawkit)
