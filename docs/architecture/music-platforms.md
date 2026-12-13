# 音乐平台与账号

[返回架构说明](README.md)

更新：2026-12-12。Coda 不内置任何音乐平台。平台由插件提供（[插件系统方案](plugin-system.md)、[开发说明书](../../PluginSDK/GUIDE.md)），界面只认识统一的呈现模型，不判断具体平台。

## 分层

| 位置 | 内容 |
| --- | --- |
| `Core/Plugins/` | 插件运行时、安装管理；`ScriptPlatform` 把插件注册的能力映射成平台 |
| `Core/API/Shared/Platform/` | 平台协议、平台描述、能力协议、注册表、呈现模型，以及按能力分发的统一入口 `MusicLibrary` |
| `Core/API/Shared/` | 能力契约、聚合搜索、歌词来源、目录缓存 |

插件没注册的能力不进平台描述的 `endpoints`，界面按 `MusicProvider.supports(_:)` 隐藏对应功能，不会转给别的平台。能力清单见 `Core/API/Shared/MusicServiceCatalog.swift` 的 `MusicServiceFeature`，插件侧能力见开发说明书第 7 节。

## 账号

- 账号管理决定哪些平台启用及其顺序；首页、音乐库只聚合启用的平台（已登录或游客），搜索包含全部平台。每个平台同时使用一个账号。
- 登录方式由插件提供（扫码、网页登录等），凭证经 `MusicAccountManager` 存在钥匙串。开启「同步账号」后随 iCloud 同步，见 [icloud-sync](icloud-sync/icloud-sync.md)。
- 未安装对应插件时，已保存的歌单、历史与离线歌曲保留；装上声明 `legacy` 的插件并确认后，可继续使用旧版本保存的登录。
- 账号管理页显示会员身份，由插件在登录状态中返回；查询失败不等同于非会员。

## 歌曲标识

非网易云平台的歌曲、歌单使用「平台 + 对象类型 + 平台原始句柄」生成稳定负数 ID，网易云沿用正数 ID。平台私有字段随歌曲保存，可从播放检查点或缓存恢复。账号切换后的旧请求不能更新新会话。

移除内置平台前的能力矩阵、接口清单与实测记录见[历史记录](../archive/native-platforms/README.md)。
