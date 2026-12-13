# 网易云音乐接口

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

## 源码

| 文件 | 内容 |
| --- | --- |
| `Netease/NeteaseAPI.swift` | 全部业务接口的静态入口（也是其他平台的统一入口，见 [README](README.md#调用分层)）、取流与音质列表 |
| `Netease/NeteaseClient.swift` | 传输层：Cookie、设备 ID、weapi / eapi / api 三种请求、令牌刷新、云盘文件上传 |
| `Netease/NeteaseCrypto.swift` | weapi 与 eapi 的加密 |
| `Netease/NeteaseHomeDiscovery.swift` | 首页分区（`/homepage/block/page`）与地区热歌 |
| `Netease/NeteaseCloudUpload.swift` | 云盘上传的四步流程 |
| `Netease/NeteasePlaybackLog.swift` | 听歌记录上报（客户端日志加密与压缩） |
| `Netease/NeteaseAudioSource.swift` | 作为其他平台歌曲音源的取流；`NeteaseSongLookup` 按歌名搜网易云歌曲 ID（自定义音源也用） |
| `Shared/SongCommentsAPI.swift` | 歌曲评论的读取、点赞、发表与删除 |

## 传输

| 方式 | 地址 | 用途 |
| --- | --- | --- |
| eapi | `POST https://interface.music.163.com/eapi<path>` | 绝大多数接口。请求体为 `params`：对「接口路径 + 载荷 + 摘要」做 AES-128-ECB，十六进制输出。User-Agent 模拟 iOS 客户端 |
| weapi | `POST https://music.163.com/weapi<path>` | 评论点赞与少量网页接口。两次 AES-128-CBC，第二次密钥为固定值并附预先计算好的 RSA 密文（`encSecKey`），无需在客户端做 RSA |
| api | `POST https://music.163.com/api<path>` | 不加密的网页接口：手机号登录（`/w/login/cellphone`）、关注歌手（eapi 会返回 -460） |

- Cookie 只由 `NeteaseClient` 管理（`URLSession` 不存 Cookie），保存在应用支持目录的 `cookies.json`；`MUSIC_U` 是登录凭证，`__csrf` 用于 weapi。
- 每个安装有固定的 52 位设备 ID（应用支持目录的 `device-id`），接口请求与听歌上报共用。
- 认证指纹：`MUSIC_U` 的 SHA-256。请求开始与返回时都会比对，账号切换后旧请求的结果被丢弃；刷新令牌保留指纹。
- 接口返回 `code` 不是 200 时抛出 `NeteaseAPIError.business`；301 等需要登录的情况为 `.needLogin`。

## 接口清单

除标注外均为 eapi。

### 登录与账号

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| `qrKey` | `/login/qrcode/unikey` | 二维码 key，二维码内容为 `https://music.163.com/login?codekey=<key>` |
| `qrCheck` | `/login/qrcode/client/login` | 轮询扫码状态（800 过期、801 等待、802 已扫、803 成功） |
| `loginCellphone` | `/w/login/cellphone`（api） | 手机号 + 验证码登录 |
| `refreshLogin` | `/login/token/refresh` | 刷新令牌 |
| `logout` | `/logout` | 退出 |
| `userAccount` | `/nuser/account/get` | 账号资料与会员类型 |

### 用户资料库

| 方法 | 路径 |
| --- | --- |
| `userPlaylists` | `/user/playlist` |
| `likedTrackIDs` / `likeTrack` | `/song/like/get`、`/radio/like` |
| `likedAlbums` / `likedArtists` | `/album/sublist`、`/artist/sublist` |
| `subscribeAlbum` | `/album/sub`、`/album/unsub` |
| `subscribeArtist` | `/artist/sub`、`/artist/unsub`（api） |
| `playRecords` / `recentSongs` | `/v1/play/record`、`/play-record/song/list` |
| `createPlaylist` / `deletePlaylist` | `/playlist/create`、`/playlist/remove` |
| `playlistTracks` | `/playlist/manipulate/tracks`（`op` 为 `add` / `del`） |
| `cloudSongs` / `cloudDelete` | `/v1/cloud/get`、`/cloud/del` |
| `cloudUpload` | `/cloud/upload/check` → `/nos/token/alloc` → 上传到 NOS（经 `wanproxy.127.net/lbs` 取节点）→ `/upload/cloud/info/v2` → `/cloud/pub/v2` |

### 曲库与发现

| 方法 | 路径 |
| --- | --- |
| `search` | `/cloudsearch/pc`（`type` 区分单曲、歌手、专辑、歌单） |
| `searchSuggest` / `searchDefaultKeyword` | `/search/suggest/web`、`/search/defaultkeyword/get` |
| `songDetails` | `/v3/song/detail` |
| `playlistDetail` / `playlistBrief` | `/v6/playlist/detail` |
| `album` / `albumDynamic` / `newAlbums` | `/v1/album/<id>`、`/album/detail/dynamic`、`/album/new` |
| `artist` / `artistAlbums` | `/v1/artist/<id>`、`/artist/albums/<id>` |
| `topArtists` / `similarArtists` | `/toplist/artist`、`/discovery/simiArtist` |
| `toplists` / `toplistPreviewTracks` | `/toplist`、`/v6/playlist/detail` |
| `topPlaylists` / `highQualityPlaylists` | `/playlist/list`、`/playlist/highquality/list` |
| `personalizedPlaylists` / `recommendResource` | `/personalized/playlist`、`/v1/discovery/recommend/resource` |
| `dailyRecommendSongs` / `dislikeRecommendedSong` | `/v3/discovery/recommend/songs`、`/v2/discovery/recommend/dislike` |
| `radarPlaylists` | `/pc/customize/block/page` |
| `homeDiscovery` / `homeTopSongs` | `/homepage/block/page`、`/v1/discovery/new/songs` |
| `personalFM` / `fmTrash` | `/v1/radio/get`、`/radio/trash/add` |
| `intelligenceList` | `/playmode/intelligence/list`（心动模式） |
| `similarSongs` | `/v1/discovery/simiSong` |
| `lyric` | `/song/lyric/v1`（逐字歌词），失败退回 `/song/lyric` |

### 评论（`SongCommentsAPI`）

| 方法 | 路径 |
| --- | --- |
| `songComments` | `/v1/resource/hotcomments/<资源>`、`/v1/resource/comments/<资源>` |
| `likeSongComment` | `/v1/comment/like`、`/v1/comment/unlike`（weapi） |
| `sendSongComment` | `/resource/comments/add`、`/resource/comments/reply` |
| `deleteSongComment` | `/resource/comments/delete` |

### 听歌上报（`NeteasePlaybackLog`）

播放器按真实播放进度调用 `NeteaseClient.uploadPlaybackLog`：事件经加密与 zstd 压缩后上传到 `https://clientlog3.music.163.com/api/clientlog/encrypt/upload`，失败时退回 `music.163.com` 的同名路径。调度见 `Core/Player/PlaybackHistoryReporter.swift`。

## 取流

| 方法 | 说明 |
| --- | --- |
| `songURL(ids:level:)` | `/song/enhance/player/url/v1`，参数 `ids`、`level`、`encodeType=flac`；`sky` 附 `immerseType=c51`。返回 `SongURLData`（地址、码率、大小、格式、`level`、`fee`、`freeTrialInfo`、`code`）。服务器标为无损或 Hi-Res 的文件会读文件头核对实际音质 |
| `preferredSongURL(id:quality:alwaysHighest:)` | 播放用：从期望音质往下逐档请求，取最高的完整音源。「最高」从 `jymaster` 开始；环绕声与音效档只在明确选择时请求。只有试听片段时返回试听，都没有地址时返回拒绝原因所在的那一条 |
| `songAudioQualities` / `songAudioQualityOptions` | 音源优选的音质列表：`/song/music/detail/get` 列出全部档位（含母带 `jm`、音效 `je`、环绕 `sk`），失败退回 `/v3/song/detail` |
| `NeteaseAudioSource.resolve` | 其他平台的歌：先用 `NeteaseSongLookup` 搜到歌曲 ID，再请求同一个取流接口。拒绝时按 `code`、`fee` 给出原因（`NeteaseRefusal`），试听片段不算完整音源 |

以上方法在当前平台不是网易云时，转给 `PlatformMusicAPI.songURLs`（见各平台文档）。

- 地址的 CDN 主机连不上时，`NeteaseCDNHost` 换备用主机重试一次。
- 拒绝原因：`fee` 为 1 是 VIP 专属，4 是付费专辑；`code` 为 404、-110、-105 是无版权或下架，301 需要登录。

## 测试

`NeteasePlaybackQualityTests`（取流与音质判断）、`AudioQualityOptionCheckTests`（`SongURLData` 的音质解析）。
