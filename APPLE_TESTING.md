# Mac / iPad 接续开发与验收

本目录可独立开发，无需启动旅派 Java、小程序或数据库。共用 Flutter 3.50.0 / Dart 3.14.0，
保留 pubspec.lock。源码包不包含 SDK、缓存、账号或 Windows 编译结果。
本手册覆盖 Mac 源码开发和 iPad 真机验收。工作台收图使用拍摄点授权和 COS 直传，签名、打包和发布步骤见 [RELEASING.md](RELEASING.md)。

## Mac 准备

安装完整 Xcode 并打开一次接受许可，完成命令行工具设置，安装同版本 Flutter。
具体 Xcode/系统兼容要求以此版本 `flutter doctor -v` 的输出为准，不直接升级项目依赖。
可使用 FVM：项目已有 .fvmrc；运行 fvm install 后把下文 flutter 换成 fvm flutter。

在含 `pubspec.yaml` 的工作台源码根目录执行。主仓中的检出目录为 `pc-tool/`。

```sh
flutter --version
flutter doctor -v
export PUB_HOSTED_URL=https://pub.dev
export FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
# 使用本项目独立的 pub 缓存，构建脚本会临时调整 ONNX 插件的 Swift 清单。
export PUB_CACHE="$PWD/.dart_tool/macos-pub-cache"
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
python3 tool/build_macos_ci.py --mode debug --channel test
open build/macos/Build/Products/Debug/lvpai_ftp_client.app
```

收图验收按下文的拍摄点绑定与 COS 直传步骤执行。
当前锁文件记录了 `pub.dev`。构建脚本与 CI 使用相同的固定 ONNX Runtime 提交，SwiftPM 只解析应用实际使用的核心库。签名仍使用 Runner 的本机证书配置。
首次构建会下载苹果端引擎/依赖，若 doctor 提示缺少 Xcode 组件或 CocoaPods，先按提示补齐。
不复制 Windows 的 .dart_tool、build、ephemeral 或本机 SDK 到 Mac。

## Mac 测试

1. 使用测试拍摄点完成工作台绑定，确认拍摄点能在「上传照片」中显示。
2. 通过「导入照片」选择多张 JPG / PNG，确认上传列表显示入库结果，并在运营端核对照片。
3. 通过系统选择器为拍摄点指定本机收图文件夹，点击「开始监听」，复制新照片并确认文件稳定后入队。
4. 测试中文文件名、一次导入 10 张、断网重试及暂停后恢复，确认本地原图保留。
5. 停止监听后退出应用；在收图目录新增照片，重开并开始监听，确认书签授权恢复和离线照片补传。
6. 移动目录后重试，若系统书签无法恢复，应提示失败并重新选择，不能显示虚假成功。
7. 退出并重开工作台，核验拍摄点凭据从登录钥匙串恢复。遇到签名或钥匙串错误时，在 Xcode 核对 Signing & Capabilities。

Debug通过后还须测Release，因为两套沙盒权限分别生效：

```sh
python3 tool/build_macos_ci.py --channel test
open build/macos/Build/Products/Release
```

运行目录中的完整 .app；不要只复制内部可执行文件。不关闭App Sandbox或申请全磁盘访问绕过目录授权。
Mac原生工程入口：macos/Runner.xcworkspace。签名团队与证书由本机配置，不提交个人凭据。

个人跨机（不申请 Developer ID）可用仓库脚本打临时签名包，含打印内核与「打开旅派客户端.command」：

```sh
python3 tool/build_macos_ci.py --channel test
./tool/package_macos_personal.sh
```

产物在 `dist/lvpai-ftp-macos-personal.zip`。其他 Mac 首次需右键打开；正式对外分发仍按 [RELEASING.md](RELEASING.md)。

## Mac 贴纸与 Portrait 4

1. 登录后从首页进入「贴纸排版与打印」。先断开切割机，检查导入透明 PNG、复制、拖动和触控板缩放。选中轮廓仅供预览。导出的 ZIP 内图案 PDF 和刀线 SVG 分离，不含定位标记。
2. 退出 Silhouette Studio，USB 直连一台 Portrait 4。点「检测切割机」只查询型号、状态和刀具。若没装材料，显示未装载即可。沙盒构建需保留打印、USB 和用户选择文件读写权限。
3. 当次确认打印后，先用同材质单枚小样。开启三点定位，按需勾选红线，选择普通 A4 纵向原尺寸，核对 CUPS 任务及实物。三点中心线间距横向 178.25 mm、纵向 265.25 mm。保留页面，改动排版或离开后须重新打印。
4. 走纸、调刀、扫描和切割须事先取得当次确认。黑方块朝左上，将该任务新纸贴齐 8 × 12 英寸切割垫左上角。核对 AutoBlade、纸张方向和安全空间。确认「切割本页」将执行整页，选中单枚不会缩小范围。默认刀深 2、刀压 6、速度 3、单遍。定位异常时先核对纸面和设备，不自动重试。
5. 检查偏移、揭取和底纸完整性。通过后另印整页，在再次确认后验证整页对位。不要对已切过的纸重复整页切割。

## iOS / iPad

先用模拟器检查界面和编译：

```sh
flutter build ios --simulator
open -a Simulator
flutter devices
```

从 flutter devices 输出选取 iPad 模拟器 ID，执行 `flutter run -d <设备ID>`。
真机连接、解锁、信任 Mac，按系统要求开启开发者模式；在 Xcode 打开：

```sh
open ios/Runner.xcworkspace
```

选 Runner target，在 Signing & Capabilities 中选择自己的 Team，启用自动签名，再选择 iPad 运行。
若默认Bundle ID无法由团队签名，可在首次安装前设定团队自己的唯一ID；之后保持稳定，改ID会创建另一应用/Keychain身份。
项目已关联 Runner/Runner.entitlements 的Keychain配置。无需填写虚假的后台音频/定位权限。
构建真机未签名产物可用 `flutter build ios --release --no-codesign`，该产物不能直接安装，安装仍需签名。

在 iPad 上通过「导入照片」从系统「文件」选取多张 JPG / PNG。相册照片可先通过分享菜单存储到「文件」。
自动收图接入了 HEIF/HEIC、RAW/DNG、TIFF、WebP 和 AVIF 转 JPEG，Apple 构建和实机仍需验证。绑定测试拍摄点后，用目标相机样片确认方向、拍摄时间、COS 入库与归卡结果。

点击「选择收图文件夹」并通过系统选择器授予访问权限。原生层保存目录书签。使用已下载到本机的照片。

先开始一次监听建立基线，再切到「文件」复制新照片。回到工作台，核对是否补扫并上传。
若自选目录在首次监听前已有照片，验收「补扫目录已有照片」选项。
再测锁屏和切后台、重开应用、拒绝目录授权、取消选择器及存储不足时的提示。
切后台会停止新任务，系统可能在当前文件结束前挂起应用；恢复后通过持久队列/远端内容核验处理未完成任务。
若相机 App 只支持自己的私有目录，先将照片导出到工作台已获授权的收图文件夹。
真实WiFi SD卡接收协议、iCloud/File Provider云端同步和跨App持续后台接收尚未适配。

## 上传回归

运行 [工作台上传测试](README.md#测试)。另在真机核对原生选择器、目录书签、上传确认和归卡。

原生实现依据：[Apple目录访问](https://developer.apple.com/documentation/uikit/providing-access-to-directories)、
[安全书签](https://developer.apple.com/documentation/professional-video-applications/enabling-security-scoped-bookmark-and-url-access)、
[局域网权限](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)、
[iOS后台挂起规则](https://developer.apple.com/documentation/uikit/preparing-your-ui-to-run-in-the-background)。
