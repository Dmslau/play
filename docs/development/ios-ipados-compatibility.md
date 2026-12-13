# iOS / iPadOS 版本与设备差异

[返回开发说明](README.md)

更新：2026-12-12。按当前源码静态梳理，不代表在各系统版本上逐项实测过。最低系统要求 iOS / iPadOS 16.0（`Shared.xcconfig`、`Package.swift`）。开发设备为 iPhone（iOS 26.x）与 iPad（iPadOS 16.6）。

## iPhone 与 iPad

| 项目 | iPhone | iPad |
| --- | --- | --- |
| 主导航 | 底部三个标签：推荐、探索、我的，各自维护导航路径 | `MainWindow` 的侧栏 + 内容列 |
| 横屏浏览页 | 进入 Cover Flow（`PhoneCoverFlow`），底部栏换成横屏控制条 | 同竖屏布局 |
| 支持方向 | 竖屏、左右横屏 | 另含倒置竖屏 |
| 音量 | 恢复上次的应用内音量，默认 0.8 | 应用内音量固定为 1 |

播放器只有一套界面，横竖屏与设备尺寸只做响应式排布。

## 系统版本分支

| 系统范围 | iPhone 主导航 | iPad 根视图 | 全屏播放器呈现 |
| --- | --- | --- | --- |
| 16–17 | 自定义底栏（`customTabInterface`） | `LegacyIPadRoot`：单一全窗口画布，键盘避让与安全区自行处理 | UIKit 全屏覆盖（`coverNowPlayingRoot`），从迷你播放条放大，拖动手柄关闭 |
| 18 至 26 以下 | 同上 | 同上 | `fullScreenCover` + 系统 zoom 转场 |
| 26 及以上 | 系统 `TabView` 与标签栏底部附件（需 Swift 6.2 及以上编译器，否则回退自定义底栏） | `NativeIPadRoot`：系统侧栏外观 | 同 18 |

其他按版本分支的行为：

| 条件 | 行为 |
| --- | --- |
| 低于 17 | `ScenePreservingScrollView` 横向滚动把命中区域上下撑大 44pt，上方可点击视图需 `.aboveHorizontalScroller()`，见 [AGENTS.md](../../AGENTS.md) |
| 低于 18 | 歌词手动滚动靠拖动手势与偏移判断（18 起用 `onScrollPhaseChange`） |
| 低于 26 | `compatGlass` 用 `LegacyGlassBackground`（不参与命中测试），图标按钮需加 `contentShape`，见 [AGENTS.md](../../AGENTS.md) |
| 17 及以上 | 歌词 `geometryGroup`、部分控件动画改用 `.smooth` |

模拟器用鼠标点击，无法复现手指接触半径相关的问题，这类改动需在 iPadOS 16 真机用手指确认。

## 版本号

应用版本在 `Sources/iOS&iPadOS/Config/Shared.xcconfig`（iOS）与 `Scripts/build-app.sh`（Mac）中设置，发布流水线按标签覆盖。判断设备上装的是哪个版本，以安装包的 Info.plist 为准。
