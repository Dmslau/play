# 波点音乐接口

> 已归档：记录 2026-12-10 移除内置平台之前的实现，文中的 Swift 文件与类型大多已不存在。现在平台由插件提供，见[插件系统方案](../../../architecture/plugin-system.md)。

[返回官方接口说明](README.md)

## 源码

| 文件 | 内容 |
| --- | --- |
| `Bodian/BodianMusicAPI.swift` | 传输层、请求签名、扫码登录、搜索与详情、歌单编辑、取流、歌词，`BodianError` |
| `Bodian/BodianCatalog.swift` | 首页、排行、分类歌单、收藏、评论、听歌记录、用户资料 |

协议移植自 bodian-music-api 0.1.2（许可证 AGPL-3.0，取自 folia-major），见 `ThirdPartyNotices/Bodian.md`。

波点音乐只作为自己歌曲的音源，不参与其他平台歌曲的官方取流（`AudioSourceID` 中没有波点）。

## 传输

| 主机 | 用途 |
| --- | --- |
| `https://bd-api.kuwo.cn` | 全部业务接口，路径以 `/api/` 开头 |
| `https://mlyric.kuwo.cn/mobi.s` | 歌词 |
| `https://bodian-oia.kuwo.cn/bodian/download.html` | 登录二维码指向的页面 |

- 公共查询参数：`uid`（未登录为 -1）、`token`。登录后请求头另带 `uid`、`token`；请求头模拟 Windows 客户端，`devid` 为每个安装固定的 32 位小写十六进制设备 ID。
- **签名**（`signed: true` 的请求）：加入毫秒时间戳 `timestamp`，再计算 `sign`。做法是把查询串中的字母和数字排序后接在固定前缀后面；有请求体时再接上「请求体 + 前缀」的 MD5；最后接上路径，整体取 MD5。前缀写在源码中。
- 返回 `code` 不是 200 时：407 为地区限制（`regionRestricted`），11012 为登录失效（`authRequired`），20018 为无播放权限（`notPlayable`），其余为 `business(code)`。

## 接口清单

`data(path)` 请求 `/api/<path>` 并取返回中的 `data`。

### 登录与账号

| 功能 | 路径 |
| --- | --- |
| 二维码 | `/api/ucenter/login/qrCode` |
| 轮询 | `/api/ucenter/login/qrCodeStatus`（1 等待、2 过期、3 已确认） |
| 换取凭证 | `POST /api/ucenter/users/login`，`authType=10`；返回 11027 表示已扫码未确认 |
| 用户资料 | `ucenter/users/pub/<uid>` |
| 验证登录 | 读取「我喜欢」歌单（`service/playlist/fond`），能读到即有效 |

### 搜索

| 功能 | 路径 |
| --- | --- |
| 单曲、专辑、歌手、歌单 | `search/music/list`、`search/album/list`、`search/artist/list`、`search/playlist/list` |
| 联想 | `search/tip/v2/list` |
| 热词 | `search/topic/word/list` |

### 曲库与发现

| 功能 | 路径 |
| --- | --- |
| 专辑 | `service/album/<id>`、`service/album/music/<id>` |
| 歌手 | `service/artist/<id>`、`service/artist/music/<id>`、`service/artist/album/<id>` |
| 排行 | `/api/service/home/bangNew`、`service/bang/<id>/musics` |
| 首页 | `service/home/index`、`service/home/module` |
| AI 歌单 | `service/home/aiPlaylistDetail` |
| 推荐歌单 | `service/finds/playlist`、`service/category/<id>/playlist` |
| 推荐歌曲（私人 FM） | `service/music/recommendList` |
| 歌单详情 | `service/playlist/info/<id>`、`service/playlist/<id>/musicList` |
| 评论 | `comments/v3/hot`、`comments/v3/new` |

### 歌单与收藏

| 功能 | 路径 |
| --- | --- |
| 自建歌单 | `service/playlist/userCreate` |
| 收藏的歌单与专辑 | `service/collect/4/list`（专辑为 `sourceType` 6 的行） |
| 关注的歌手 | `service/collect/7/list` |
| 新建 / 删除 / 修改歌单 | `/api/service/playlist`（POST / DELETE / PUT） |
| 加歌 / 删歌 | `/api/service/playlist/music`、`/api/service/playlist/music/delete` |
| 收藏 / 取消收藏 | `/api/service/collect`；状态查询 `service/collect/multipleState` |
| 喜欢歌曲 | 往「我喜欢」歌单加歌或删歌 |

### 听歌记录

| 功能 | 路径 |
| --- | --- |
| 读取 | `playlist/history/page` |
| 上报 | `POST /api/playlist/history/add`（由 `Core/Player/CloudHistoryReporter.swift` 调用） |

### 歌词

`mlyric.kuwo.cn/mobi.s`：参数 `q` 为 Base64 编码的查询串（`type=lyric&lrcx=1&rid=<id>...`）。返回的内容同样是 Base64，解码后为逐字歌词，逐字时间按原项目的规则解码（`decodeWordTiming`）。

## 取流

入口是 `BodianMusicAPI.playback(_:quality:)`，所有请求都签名。

1. **检查权限**：`/api/play/music/v2/checkRight`，参数 `musicId`、`freeSign`（歌曲列表里带的免费播放凭证，截断到 4096 字符）。

   | `status` | 结果 |
   | --- | --- |
   | 3 | 只能试听（`previewOnly`） |
   | 7 或缺失 | 已登录为无权限（`notPlayable`），未登录为需要登录（`authRequired`） |
   | 其他 | 可以播放 |

2. **取地址**：`/api/play/music/v2/audioUrl`，参数 `devId`、`musicId`、`format`、`br`、`freeSign`。优先使用 `audioHttpsUrl`。

   | 音质 | `format` | `br` |
   | --- | --- | --- |
   | 标准、较高 | `mp3` | `128kmp3` |
   | 极高 | `mp3` | `320kmp3` |
   | 无损及以上 | `flac` | `2000kflac` |

3. **核对音质**：服务端会静默降档，所以按返回的 `format` 和 `bitrate` 判断实际音质：flac 为无损，码率 ≥ 320 为极高，其余为标准。

## 测试

`BodianMusicTests`，以及需要账号的 `BodianLiveTests`、`BodianAccountLiveTests`。
