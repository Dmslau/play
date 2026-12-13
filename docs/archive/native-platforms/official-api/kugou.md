# 酷狗音乐接口

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

## 源码

| 文件 | 内容 |
| --- | --- |
| `Kugou/KugouMusicAPI.swift` | 全部业务接口、请求签名与取流（`KugouMusicAPI`，按账号实例化） |
| `Kugou/KugouMusicAuth.swift` | 登录凭证保存、设备标识（`mid`、`dfid`）、会员信息 |
| `Kugou/KugouPlaybackLog.swift` | 概念版客户端的听歌上报协议（CSCC） |
| `Kugou/KugouPlaybackError.swift` | 取流失败原因 |
| `Kugou/KugouAudioSource.swift` | 作为其他平台歌曲音源的取流 |

上报的调度在 `Core/Player/KugouPlaybackReporter.swift`。协议参考 KuGouMusicApi（MakcRe）与 Beans-Music，见 `ThirdPartyNotices/Beans-Music.md`、`ThirdPartyNotices/KugouPlaylistProtocolReferences.md`。

## 传输

- 主网关：`https://gateway.kugou.com`，用请求头 `x-router` 指定后端服务（如 `login-user.kugou.com`、`trackercdn.kugou.com`、`cloudlist.service.kugou.com`、`complexsearch.kugou.com`、`openapi.kugou.com`、`mcomment.service.kugou.com`、`userservice.kugou.com`）。
- 客户端身份：概念版 `appid=3116`、`clientver=11440`，User-Agent 模拟 Android 客户端；部分接口沿用标准版身份 `appid=1005`。
- 公共参数：`appid`、`clientver`、`mid`、`dfid`、`clienttime`，登录后加 `userid`、`token`。
- 签名：参数按键名排序拼接，前后各加一段客户端密钥，连同请求体一起取 MD5，放在 `signature` 参数。搜索接口与网页接口各有自己的签名规则（`searchSignature`、网页 `signature`）。密钥写在源码中，此处不列出。
- 其他主机：`login-user.kugou.com`、`trackercdn.kugou.com`、`wwwapi.kugou.com`（网页回退）、`m.kugou.com` 与 `www.kugou.com`（网页数据）、`lyrics.kugou.com`、`msearch.kugou.com`、`songsearch.kugou.com`、`mobilecdn.kugou.com`、`openapi.kugou.com`、`kugouvip.kugou.com`、`listenservice`、`mcloudservice`、`bssulbig`（云盘上传）、`d.kugou.com`（设备注册与上报）。

## 接口清单

### 登录与账号

| 方法 | 路径 |
| --- | --- |
| `qrKey` | `/v2/qrcode`（`login-user.kugou.com`） |
| `pollQR` | `/v2/get_userinfo_qrcode` |
| `loginValidity` | `/v1/user_verify` |
| `membershipStatus` | `kugouvip.kugou.com/v1/get_union_vip` |
| `registerDevice` | `/risk/v2/r_register_dev` |

### 歌单

| 方法 | 路径 |
| --- | --- |
| `userPlaylists` | `/v7/get_all_list` |
| `createPlaylist` | `/v5/add_list` |
| `addSongs` | `/v6/add_song` |
| 歌单信息 | `/v3/get_list_info` |
| `unsubscribe` | `/v2/delete_list` |
| `deleteSongs` | `/v4/delete_songs` |
| `renamePlaylist` | `/v1/modify_list` |
| `publicPlaylistSongs` | `/pubsongs/v2/get_other_list_file_nofilt` |
| `cloudPlaylistRows` | `/v4/get_list_all_file` |

### 推荐、搜索与曲库

| 分类 | 路径 |
| --- | --- |
| 推荐 | `/v2/personal_recommend`（私人 FM）、`/everyday_song_recommend`（每日推荐）、`cardSongs`、`newsong_publish`（新歌）、`/v2/special_recommend`（推荐歌单） |
| 搜索 | `song_search_v2`（`songsearch`）、`/v2/search/song`、`complexsearch/v3/search/mixed`、`/v1/search/author`、`/v1/search/special`（歌单）、`/v2/getSearchTip`（联想）、`/api/v3/search/hot_tab`（热词） |
| 歌手 | `/openapi/kmr/v2/audio_group/author`、`mobilecdn` 的 singer/song、`/ocean/v6/singer/list`（热门歌手）、`/v4/follow_list`（关注） |
| 专辑 | `/v1/album_audio/lite`（专辑歌曲）、`mobile_newalbum_sp`（新碟） |
| 排行 | `/ocean/v6/rank/list`、`/openapi/kmr/v2/rank/audio`、`m.kugou.com` 排行页 |
| 歌词 | `lyrics.kugou.com/search` → `/download` |
| 评论 | `/mcomment/v1/cmtlist` |

### 听歌记录与上报

| 方法 | 路径 |
| --- | --- |
| `uploadPlayHistory` | `/playhistory/v1/upload_songs` |
| `recentSongPlays` | `/playhistory/v1/get_songs` |
| `listeningRanking` | `/v2/get_list` |
| 概念版上报（`KugouPlaybackLogClient`） | `d.kugou.com`：`/v3/qrydid` 与 `/v2/gen` 建立加密会话，`/v2/post` 上报开始与结束事件 |

概念版上报不自动重试：响应丢失时服务端可能已经计入。

### 云盘

| 方法 | 路径 |
| --- | --- |
| `cloudLibrary` | `/v1/get_list` |
| `userCloudURL` | `/bsstrackercdngz/v2/query_musicclound_url` |
| `deleteCloudSongs` | `/v1/del_files` |
| `matchCloudFile` | `/v2/album_audio/audio` |
| 上传 | `/bsstrackercdngz/v1/upload/auth` → `/v2/multipart/initiate/music` → `/v3/multipart/upload` → `/v3/multipart/complete` → `/v1/add_files` |

## 取流

入口是 `KugouMusicAPI.songURLResult(song:quality:)`；云盘歌曲用 `userCloudURL`。

1. **选文件 hash**：每档音质对应一个 hash（`hash`、`320hash`、`sqhash`、`hrhash`，保存在 `kugouQualityHashes`）。缺 hash、各档 hash 相同或缺目标档时，先补全元数据（`completePlaybackMetadata`）。仍没有 hash 时返回 `missingHash`。
2. **逐档回退**：从期望档往下试 `hires` → `lossless` → `exhigh` → `standard`。蝰蛇音效档只在明确选择时请求，失败后降到 Hi-Res。
3. **每个 hash 依次走三条通道**：
   - 网关 `/v5/url`（`x-router: trackercdn.kugou.com`），主通道。已登录时先用概念版身份（`appid=3116`），再用标准版（`1005`）；扫码登录的令牌必须保持概念版身份，否则付费歌曲返回 20018。
   - `trackercdn.kugou.com/i/v2/`，按会员类型逐个尝试，只认识基础档位。
   - 网页接口 `wwwapi.kugou.com/yy/index.php`，只认识基础档位。
4. **音质参数**：

   | 音质 | `quality` |
   | --- | --- |
   | 标准 | `128` |
   | 较高 / 极高 | `320` |
   | 无损 | `flac` |
   | Hi-Res | `high` |
   | 蝰蛇全景声（`sky`） | `viper_atmos` |
   | 蝰蛇母带（`jymaster`） | `viper_clear` |

5. **请求签名**：`/v5/url` 另带 `key`，由文件 hash、客户端盐值、`appid`、`mid`、`userid` 取 MD5 得到；概念版与标准版的盐值不同。
6. **核对音质**：读返回的格式、码率、采样率；无损与 Hi-Res 读文件头确认。蝰蛇档的响应不标明档位，没有该档时返回带 `is_hash_backup` 的 128k 文件，所以由文件判断：声道多于 2 是全景声，高解析 FLAC 是母带。
7. 收藏歌单里可能保存着过期的 hash：全部失败后，补全元数据并用新 hash 再试一次。

### 失败原因（`KugouPlaybackError`）

| 情况 | 判断依据 | 说明 |
| --- | --- | --- |
| `missingHash` | 没有文件 hash | 需重新搜索 |
| `loginExpired` / `needsLogin` | `error_code` 20018 | 已登录为失效，未登录为需要登录 |
| `verification` | `error_code` 20028 | 触发平台安全验证 |
| `needsMembership` / `needsLogin` | `fail_process` 含 vip 或 pkg，或 `status` 为 2 | 需要会员 |
| `needsPurchase` | `fail_process` 含 buy | 需要购买 |
| `noRights` | `status` 为 3 | 暂无版权 |
| `refused(code)` | 其他 | 原样给出错误码 |

`isPermission` 为真的几种（登录、会员、购买、无版权）是账号层面的拒绝，与缺文件或请求失败区分开。

### 作为其他平台的音源

`KugouAudioSource` 按歌名和歌手搜索匹配（结果缓存在 `AudioSourceMatchCache`），再走上面的取流流程。

## 测试

`KugouAuthorizationTests`、`KugouPlaybackQualityTests`、`KugouInitialResolutionTests`，以及需要账号的 `KugouLivePlaybackTests`、`KugouPlaybackReportLiveTests`。
