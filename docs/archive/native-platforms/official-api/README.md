# 官方接口说明

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回架构说明](../../../architecture/README.md)

更新：2026-12-08。本文说明 `Sources/Coda/Core/API` 下五个平台的官方接口：每个平台一个文件夹，文件夹里是该平台的网络传输、签名、登录、曲库、歌单与取流实现。界面层能力与接口的对应见 [music-api-mapping.md](../music-api-mapping.md)，播放时如何选音源见 [playback-pipeline.md](../../../architecture/playback-pipeline.md)。

| 平台 | 文档 | 源码目录 |
| --- | --- | --- |
| 网易云音乐 | [netease.md](netease.md) | `Core/API/Netease/` |
| QQ 音乐 | [qqmusic.md](qqmusic.md) | `Core/API/QQMusic/` |
| 酷狗音乐 | [kugou.md](kugou.md) | `Core/API/Kugou/` |
| 汽水音乐 | [qishui.md](qishui.md) | `Core/API/Qishui/` |
| 波点音乐 | [bodian.md](bodian.md) | `Core/API/Bodian/` |
| 跨平台共用 | [shared.md](shared.md) | `Core/API/Shared/` |

## 调用分层

```mermaid
flowchart TD
    UI[界面 / 播放器] --> N[NeteaseAPI 静态入口]
    N -- 当前平台是网易云 --> NC[NeteaseClient<br/>eapi / weapi / api]
    N -- 其他平台 --> P[PlatformMusicAPI<br/>模型转换与路由]
    P --> Q[QQMusicAPI]
    P --> K[KugouMusicAPI]
    P --> S[QishuiMusicAPI]
    P --> B[BodianMusicAPI]
    R[PlaybackSourceResolver] -- 所属平台取流 --> N
    R -- 其他平台取流 --> U[各平台 *AudioSource]
    U --> Q & K & S & NC
```

- **统一入口**：历史原因，界面一律调用 `NeteaseAPI` 的静态方法。方法内部先看 `MusicProviderContext`：当前平台（或歌曲 ID 所属平台）不是网易云时，转给 `PlatformMusicAPI`，由它调用对应平台的 API 并把结果转换成网易云形状的模型（`Track`、`SongURLData` 等）。
- **歌曲 ID**：网易云歌曲用原始正数 ID；其他平台的歌曲用「平台 + 对象类型 + 平台句柄」生成的稳定负数 ID，平台句柄（QQ 的 `songmid`、酷狗的 `hash`、汽水的 `track_id`、波点的 `musicId`）存在 `Track.platformSong` 里，`PlatformMusicAPI.restore(_:)` 可从播放检查点或缓存恢复。
- **能力契约**：`MusicServiceCatalog` 列出每个平台已接入的能力，界面用 `MusicProvider.supports(_:)` 决定是否显示。没有接入的能力抛出 `MusicProviderError.unsupported`，不得退回其他平台。
- **账号**：网易云的 Cookie 存在应用支持目录的 `cookies.json`；其他平台的凭证由 `MusicAccountManager` 存在钥匙串，各平台 API 实例在登录、切换账号时整体替换凭证。旧账号发出的请求在返回时会被丢弃（`MusicProviderContext` 的请求代际，以及各客户端的认证指纹）。

## 官方取流

官方取流有两种入口，都由 `PlaybackSourceResolver` 在「自动」「官方」模式下调用：

| 入口 | 用途 | 实现 |
| --- | --- | --- |
| 所属平台 | 歌曲来自哪个平台，就先问哪个平台 | `NeteaseAPI.preferredSongURL` → 网易云直接请求；其他平台经 `PlatformMusicAPI.songURLs` 调用 QQ、酷狗、汽水、波点各自的取流方法，结果统一为 `SongURLData` |
| 其他平台 | 用别的平台播放同一首歌 | `AudioSourceResolver.platformCandidates` 里的 `NeteaseAudioSource`、`QQAudioSource`、`KugouAudioSource`（同时查询），`QishuiAudioSource`（其他都失败后才问）。先按歌名、歌手、时长、专辑在该平台搜索匹配（`AudioSourceTrackMatcher`，与歌词共用 `RecordingMatcher` 的同录音判定，结果缓存 10 分钟），再取流 |

波点没有作为「其他平台」的取流实现，只在播放波点自己的歌曲时使用。

### 音质对照

App 内统一使用 `AudioQuality`（网易云的 level 名）。各平台请求时换算如下：

| `AudioQuality` | 网易云 `level` | QQ 文件前缀 | 酷狗 `quality` | 汽水 | 波点 `format` / `br` |
| --- | --- | --- | --- | --- | --- |
| `standard` 标准 | `standard` | `M500`（无则 `C400`） | `128` | 标准 | `mp3` / `128kmp3` |
| `higher` 较高 | `higher` | `M800` | `320` | 较高 | `mp3` / `128kmp3` |
| `exhigh` 极高 | `exhigh` | `M800` | `320` | 极高 | `mp3` / `320kmp3` |
| `lossless` 无损 | `lossless` | `F000` | `flac` | 无损 | `flac` / `2000kflac` |
| `hires` Hi-Res | `hires` | `RS01` | `high` | Hi-Res | `flac` / `2000kflac` |
| `jyeffect` 高清臻音 | `jyeffect` | `RS01` | `high` | Hi-Res | 同上 |
| `sky` 沉浸环绕声 | `sky`（附 `immerseType=c51`） | `RS01` | `viper_atmos`（蝰蛇全景声） | Hi-Res | 同上 |
| `jymaster` 超清母带 | `jymaster` | `RS01` | `viper_clear`（蝰蛇超清） | Hi-Res | 同上 |

作为「其他平台」取流时，网易云自己的 `jymaster` 照原样请求，其余网易云专属档位一律按 Hi-Res 请求（`AudioSourceTiers.basic`）。服务器标称的音质不一定可信：网易云、QQ 的无损与 Hi-Res 会读文件头核对（`AudioQualityCheck`），汽水按文件头里的编码配置判断。

### 拒绝与错误

每个平台把「不给播放地址」的原因转换成用户能看懂的文字，最终汇总在 `PlaybackFailure` 里逐条显示：

| 平台 | 错误类型 | 典型原因 |
| --- | --- | --- |
| 网易云 | `NeteaseRefusal`（按 `code` 与 `fee`） | VIP 专属、付费专辑、无版权、需要登录 |
| QQ 音乐 | `QQPlaybackError` | 登录失效或未被识别、需要登录或会员、音频节点上没有文件、请求被拒绝 |
| 酷狗 | `KugouPlaybackError` | 登录失效（20018）、安全验证（20028）、需要会员或购买、无版权、缺少文件哈希 |
| 汽水 | `QishuiError` | 登录失效、仅试听、没有完整音频、加密文件无法读取、签名失败 |
| 波点 | `BodianError` | 需要登录、仅试听、地区限制、无播放权限 |

「没有找到同一首歌」记 10 分钟，「账号无权播放」记 1 分钟（`AudioSourceFailureMemory`），切歌来回时不重复搜索；自定义音源不记。

## 安全与隐私

- 网易云 weapi / eapi 与酷狗、波点的签名都在本地完成，只发往平台自己的服务器。
- **汽水 PC 接口的签名依赖第三方服务**：`QishuiMusicAPI.signedPCRequest` 会把待请求的完整 URL、请求体与请求头（登录后包括账号 Cookie）以明文 HTTP 发给 SodaM 项目公开的签名服务器（`QishuiPlayback.swift` 的 `signerURL`），拿回 `x-helios`、`x-medusa`、`msToken`、`a_bogus` 后再请求汽水。登录后的取流、歌单编辑、听歌场景都走这条路径，匿名搜索也走。见 [qishui.md](qishui.md#签名请求signedpcrequest)。
- 运行日志与诊断日志不记录 Cookie、令牌与搜索词。

## 新增接口的约定

1. 代码放进对应平台的文件夹；只有多个平台共用的才放 `Shared/`。
2. 在 `MusicServiceCatalog` 登记能力和适配入口，在 [music-api-mapping.md](../music-api-mapping.md) 补一行。
3. 请求开始前取 `MusicProviderContext.shared.ticket`，返回后 `check(ticket)`；账号相关的请求还要核对认证指纹，避免旧账号的结果写进新会话。
4. 平台拒绝时抛出该平台的错误类型，并给出可读原因；不要把拒绝当作「没找到」吞掉。
5. 补充对应平台的单元测试（URLProtocol 夹具），需要真实网络的测试放在 `*LiveTests`，由环境变量开启。
