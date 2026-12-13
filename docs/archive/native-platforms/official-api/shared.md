# 跨平台公共层

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

`Core/API/Shared/` 放不属于某一个平台的代码：把各平台的数据转成统一模型、跨平台搜索、音质判断和第三方歌词。

| 文件 | 内容 |
| --- | --- |
| `PlatformMusicAPI.swift` | 非网易云平台的路由与模型转换 |
| `ProviderModels.swift` | 平台通用模型：`ProviderSong`、`ProviderPlaylist`、`ProviderAlbum`、`ProviderArtist`、`ProviderAudioQuality` 等 |
| `ProviderRequestError.swift` | 平台请求的通用错误 |
| `MusicServiceCatalog.swift` | 功能与各平台接口的对照表，以及 `supports(_:)` |
| `AggregateSearch.swift` | 多平台聚合搜索 |
| `SearchKeywords.swift` | 搜索联想词与热词 |
| `AudioQualityCheck.swift` | 按格式、码率和文件头判断真实音质 |
| `AlternativeLyricsAPI.swift` | 多来源歌词与自动优选 |
| `AMLLLyricsAPI.swift` | AMLL TTML 逐字歌词库 |
| `SongCommentsAPI.swift` | 网易云歌曲评论（见 [网易云文档](netease.md#评论songcommentsapi)） |

## PlatformMusicAPI

`NeteaseAPI` 的静态方法在当前平台不是网易云时转到 `PlatformMusicAPI.shared`（见 [README](README.md#调用分层)）。它负责：

- **ID 映射**：其他平台的歌曲、歌单、专辑、歌手分配稳定的负数 ID，平台自己的标识（QQ `mid`、酷狗 `hash`、汽水 `trackID`、波点 `musicID` 等）存在 `catalog` 中，保存于应用支持目录的 `platform-catalog.json`。`provider(ofID:)` 由 ID 反查平台：正数为网易云。
- **模型转换**：`register(_:)` 把 `ProviderSong` 转为 `Track`，`playlist(_:)` 等转为界面使用的摘要模型。`restore(_:)` 在应用重启后由 `Track` 恢复平台标识。
- **取流**：`songURLs(ids:level:)` 按平台分派，统一返回 `SongURLData`：

  | 平台 | 调用 |
  | --- | --- |
  | 汽水 | `QishuiMusicAPI.playback(trackID:quality:)` |
  | 波点 | `BodianMusicAPI.playback(_:quality:)` |
  | QQ | `QQMusicAPI.playback(songmid:mediaMid:quality:)` |
  | 酷狗 | 云盘歌曲 `userCloudURL(song:)`，其他 `playback(song:quality:)` |

  只请求一首时，拒绝原因直接抛出；批量请求时没有地址的歌返回 `code` 404，其余照常返回。

- **账号切换保护**：每次请求前取 `MusicProviderContext.shared.ticket`，返回后 `check(ticket)`，切换平台或账号后丢弃旧结果。

## ProviderAudioQuality

各平台共用的音质档位，原始值与 `AudioQuality` 相同：`standard`、`higher`、`exhigh`、`lossless`、`hires`、`sky`、`jymaster`。`sky` 与 `jymaster` 是扩展档（`isExtended`），只有部分平台提供，只在明确选择时请求。各平台的具体参数见 [README 的音质对照](README.md)。

## AudioQualityCheck

平台标注的音质不一定可靠，取流后用它核对：

- `lossyTier(bitrate:)`：按码率区分标准、较高、极高。
- `losslessTier(sampleRate:bitDepth:)`：48 kHz / 16 bit 以内为无损，更高为 Hi-Res。
- `flacTier(header:)`、`flacChannels(header:)`：读 FLAC 的 STREAMINFO。
- `remoteTier`、`remoteProbe`：用 Range 请求读远程文件头；`localTier`：读本地文件。

## 搜索

- `AggregateSearch`：同时搜索 `AggregateMode.shared.searchProviders` 中的平台。全部返回后显示；超过 2.5 秒时，只要已有平台返回就先显示。把同一首歌、专辑、歌手在各平台的版本合并（`versions`），失败的平台记在 `failedProviders`。
- `SearchKeywords.load(provider:keyword:)`：关键词为空时返回热词，否则返回联想词。

## 歌词

`AlternativeLyricsAPI` 支持的来源（`LyricsSource`）：自动优选、AMLL、网易云、QQ 音乐、酷狗、汽水、波点、LRCLIB。

- 自动优选并发请求所有来源（每个来源最多 12 秒），由 `LyricsMatching` 打分：按歌曲 ID 匹配的最优先，否则按歌名、歌手、专辑、时长打分，再加上歌词质量分（AMLL 的 TTML 额外加分）；同分时按来源顺序取。
- QQ 歌词：`GetPlayLyricInfo`（可取 QRC 逐字歌词），回退 `fcg_query_lyric_new`。
- 酷狗歌词：`lyrics.kugou.com` 搜索后下载 KRC，解密解析（`decodeKRC`）。
- LRCLIB：`https://lrclib.net/api/search`。
- AMLL（`AMLLLyricsAPI`）：按网易云、QQ、Apple Music、Spotify 的歌曲 ID 在 amll-ttml-db 中查 TTML。文件依次从 `amlldb.bikonoo.com`、jsDelivr、GitHub Raw 获取；索引缓存在 `AMLLLyricsIndex`。

用户为某首歌手动选择的来源保存在 `UserDefaults`（`LyricsSource.saved(for:)`）。

## ProviderRequestError

| 情况 | 说明 |
| --- | --- |
| `network` | 网络连接失败 |
| `httpStatus(code, snippet)` | HTTP 状态异常，附响应片段 |
| `decoding` | 响应格式异常 |
| `unknown(message)` | 其他，直接显示消息 |
