# 首页（推荐）

[返回架构说明](README.md)

更新：2026-12-12。首页聚合所有已启用平台的推荐（`Features/Home/AggregateHomeView.swift`、`AggregateHomeModel.swift`），内容全部来自平台插件。没有启用任何平台时显示「无内容」。

## 页面顺序

1. 精选卡片行：各平台的每日推荐、雷达等合成一行。
2. 汽水听歌模式等场景卡片。
3. 歌曲分区：根据喜爱歌曲的相似推荐，以及平台声明为歌曲版式的栏位。
4. 歌单分区（已出现在精选卡片里的歌单不重复）。
5. 新碟。
6. 歌手。

同一类分区按账号管理中的平台顺序排列。

## 平台如何声明内容

平台描述（`PlatformDescriptor`）给出首页模块顺序 `homeModules` 与栏位 `homeFeed`（标题、版式 `songs` / `playlists`、是否需要登录、缺失是否视为空）；插件经 `coda.home@1` 提供数据，界面按版式渲染，不判断具体平台。类型定义见 `Core/API/Shared/Platform/Models/HomeSection.swift`，插件侧写法见[开发说明书](../../PluginSDK/GUIDE.md#codahome1-首页)。

## 加载与隔离

每个平台一个 `AggregateProviderHome`，各模块并行加载、互不阻塞；请求在该平台的作用域内发出（`MusicProviderContext.scope`），账号切换后的旧结果丢弃。刷新失败保留上次内容。

原网易云首页的接口与版块规则见[历史记录](../archive/native-platforms/home-discovery-modules.md)。
