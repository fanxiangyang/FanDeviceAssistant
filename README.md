<img src="FanDeviceAssistant/Assets.xcassets/AppIcon.appiconset/AppIcon_128x128@2x.png" width="88" height="88" align="right" alt="超凡设备助手图标">

# 超凡设备助手 · FanDevice

一款轻量的原生 macOS 工具，用于查看 iPhone 和 iPad 的设备信息、管理应用、浏览获准访问的文件，以及导出崩溃日志。

适用于 **macOS 26 及以上版本**。Xcode 工程、Scheme 和应用包名称均为 `FanDeviceAssistant`。

**下载安装：** [下载超凡设备助手 1.0（macOS 通用版）](https://github.com/fanxiangyang/FanDeviceAssistant/releases/tag/1.0)，支持 Apple 芯片和 Intel 处理器。解压 ZIP 后，将「超凡设备助手」拖入「应用程序」文件夹并打开，无需安装 Xcode。

[![设备概览示意图，展示 USB 连接状态、系统版本、电量和存储空间](assets/posters/01-device-overview.png)](assets/posters/01-device-overview.png)

## 第一次导出应用文件

1. 打开已安装的「超凡设备助手」。如需开发或修改源码，请参阅[构建步骤](#从源码运行)。
2. 用数据线连接并解锁 iPhone 或 iPad，按提示在访达和设备上确认信任。
3. 在侧栏选择设备，按 **⌘2** 进入「应用管理」。在「可浏览」中按应用名或包名搜索，点击「浏览」。
4. 展开目录，选中文件后按 **空格** 预览。将文件从名称列拖到访达，或按 **⌘D** 选择导出目录。两种方式都支持多选，且不会覆盖已有文件。

[![文件导出示意图，在应用目录中多选文件并拖到 Mac](assets/posters/02-file-export.png)](assets/posters/02-file-export.png)

## 常用操作

| 页面 | 快捷键 | 可以做什么 |
| --- | --- | --- |
| 设备概览 | ⌘1 | 查看系统版本、型号、电量和存储空间，按需复制序列号和 UDID |
| 应用管理 | ⌘2 | 搜索、固定应用，浏览沙盒或共享文档，安装 IPA 或卸载应用 |
| 崩溃日志 | ⌘3 | 只读浏览设备已有的崩溃和诊断文件，预览或导出到 Mac |

应用列表和已加载的图标会按设备缓存在内存中，退出助手后释放。如果在手机上安装或删除了应用，回到「应用管理」按 **⌘R** 刷新列表。在文件页按 **⌘R** 则刷新当前目录树。

## 哪些文件可以浏览？

「全部」列出设备返回的用户应用。「可浏览」只显示预计能访问文件的应用，实际范围由设备决定。

| 访问范围 | 能看到的内容 |
| --- | --- |
| 应用沙盒 | 设备允许访问的应用数据容器，例如开发版应用的 `Documents`、`Library` 和 `tmp` |
| 共享文档 | 应用通过文件共享开放的 `Documents` 目录 |
| 受限 | 可查看应用信息、复制包名，无法浏览文件 |

文件夹按需加载，搜索只覆盖已展开的项目。文件夹的大小只表示目录项本身占用的字节数，不含其中的文件。快速查看上限为 32 MiB，更大的文件可先导出到 Mac。

## 安装、卸载与删除

[![安装 IPA 示意图，拖入安装包后核对目标设备和应用版本，再确认安装](assets/posters/03-install-ipa.png)](assets/posters/03-install-ipa.png)

- 要**安装或覆盖应用**，将一个本地 IPA 拖入「应用管理」，或点击「安装 IPA…」。核对设备、包名和版本后确认。助手不重签名，请使用来源可信、签名有效且允许在该设备上安装的 IPA。
- 要**卸载应用**，右键点击应用，选择「卸载应用…」。卸载会删除该应用的本地数据，请先备份。
- 要**删除文件**，选中单个普通文件或空文件夹，按 **⌘⌫**，核对设备和路径后确认。删除不可撤销，助手不会递归删除非空目录。

> 安装、覆盖和卸载流程已用模拟设备验证。以上写入和删除操作仍待真机验证。

## 从源码运行

项目采用 Swift 6、SwiftUI 和 Observation，无需安装第三方依赖。

使用 Xcode 27.3（已验证）或其他支持该工程格式的版本打开 [FanDeviceAssistant.xcodeproj](FanDeviceAssistant.xcodeproj)，选择 `FanDeviceAssistant` Scheme 和 `My Mac`，按 **⌘R** 运行。

也可以在仓库根目录执行以下命令构建并运行测试。

```sh
xcodebuild -project FanDeviceAssistant.xcodeproj -scheme FanDeviceAssistant \
  -destination 'platform=macOS' -configuration Debug build

xcodebuild -project FanDeviceAssistant.xcodeproj -scheme FanDeviceAssistant \
  -destination 'platform=macOS' -configuration Debug -parallel-testing-enabled NO test
```

设备通信依赖 macOS 自带的 MobileDevice 私有框架，系统升级后可能需要适配。连接方式、缓存策略、存储读数和真机验证记录详见[《开发说明》](开发说明.md)。

## 反馈问题

请在 [GitHub Issues](https://github.com/fanxiangyang/FanDeviceAssistant/issues) 中说明复现步骤、macOS 和 iOS 或 iPadOS 版本，以及助手的版本号和构建号。提交前请遮挡设备标识、账号和文件内容。
