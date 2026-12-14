# 插件系统方案（平台与音源插件化）

[返回架构说明](README.md)

状态（2026-12-12）：阶段 0a–7 已实施，应用内不再有任何平台实现，五个平台插件在单独的 `coda-plugins` 仓库。阶段 8 的扩展点未做。插件作者以[开发说明书](../../PluginSDK/GUIDE.md)为准，其第 15 节列出宿主目前与本方案不同的地方。

本文是设计方案。第 1–11 节保留设计时的表述（其中“现在的”指移除内置平台之前），与实现的差异见下。

### 与实现的差异

| 方案 | 现状 |
| --- | --- |
| 洛雪脚本并入「设置 → 插件」，作为兼容类型（§5.3、§8.1） | 未做。自定义音源仍是单独的设置页，由 `CustomAudioSource` 处理 |
| `coda.events`、插件设置项 `settings@1`、`x.` 自定义能力以外的扩展点（§9） | 未做 |
| 登录方式包含 `webLogin`、账号密码表单（§5.1） | 只有扫码；安全验证可用 `coda.ui.openWebSession`，需要在平台网页里签名的登录用 `coda.ui.openPage` |
| `sources[].mark.image`、`assets` | 不使用，图标用 `mark.glyph` |
| `covers@1`、`coda.settingsSync@1` | 可声明，宿主不调用 |
| 对拍工具放在 `Tests/PluginParity/`（§10.1） | 对照测试在迁移时与 Swift 适配器逐项比较，适配器删除后随之移除；录制的响应在 `coda-plugins/fixtures/` |
| 首次启动说明引导到插件页（§10.4） | 引导页未加入插件说明 |

## 1. 背景与结论

目标：把音乐平台接入和自定义音源接入从应用本体剥离为插件，设置里提供插件入口，用户可自行安装、启用、停用；以后的新功能也能通过插件提供。参照 [folia-major](https://github.com/chthollyphile/folia-major) 的 Folium 2 音源模组。

**Coda 只是宿主，不分内置、官方与第三方：所有插件都是第三方插件。** 应用不自带任何平台插件，不预置插件地址，不给任何插件特殊权限或标签。现在的五个平台（网易云、QQ 音乐、酷狗、汽水、波点）从应用里移出，改写为独立分发的第三方插件，与其他人写的插件同等对待。

### 1.1 folia 的做法

- 每个平台是一个「音源模组」：目录或 zip，含清单 `mod.json` 和 JS 入口。宿主不静态注册任何平台，内置的十家也是模组，放在安装包的 `builtin-mods/` 里。
- 清单的 `sources[].requires` 按「能力 id@版本」声明它实现了什么（`search@1`、`songs@1`、`playback.audio@1`、`lyrics@1`、`auth@1`、`library@1`、`catalog@1`、`recommendations@1`、`explore@1`、`mutations@1`、`covers@1`、`reports@1`、`raw@1`）。不运行代码也能知道它提供什么。
- 脚本在 `activate(folium)` 里、第一个 `await` 之前调用 `folium.sources.register(def)`，`def.capabilities` 按能力 id 给出实现对象。歌曲统一为 `FoliumSourceSong`（字符串 `id`、`title`、`artists`、`album`、`durationMs`、`coverUrl`，平台私有字段放 `data`）。
- 失败抛 `folium.sources.error(code, …)`，宿主按 `code` 区分要登录、要会员、地区限制、网络错误。
- 「设置 → 音源」里每家三态：启用 / 只用于匹配 / 停用。安装支持市场与拖入 zip，校验 SHA-256；启用前弹原生确认窗，确认绑定内容摘要；Ed25519 签名区分官方与第三方。

### 1.2 能借鉴什么，不能借鉴什么

| 部分 | 结论 | 原因 |
| --- | --- | --- |
| 清单格式、能力 id 与版本、能力接口的成员与数据形状 | **沿用** | 设计成熟，与 Coda 现有能力协议大体对得上（见第 5 节） |
| 三态管理、安装校验、启用确认、错误隔离、启动时限 | **沿用** | 与平台无关 |
| 内置音源、官方签名、覆盖与接管（`builtin-mods`、`trustedKeys`、`claims`）、模组市场 | **不沿用** | Coda 没有内置与官方插件；旧数据的承接改为按平台 id 匹配并经用户确认（第 6、8 节），插件来源改为用户自行添加的插件源 |
| client / main 双入口 | **不沿用**，改为单个脚本 | folia 的 main 入口是 Electron 主进程里的 Node 模块；iOS 只能在 JavaScriptCore 里跑 JS，没有 Node，也不能加载原生代码 |
| folia 内置平台的实现代码 | **不能复用** | 它们是 Node 第三方库的薄壳：网易云用 NeteaseCloudMusicApi Enhanced（Node 工作线程）、QQ 用 `@yakult-green-tea/qq-music-api`（本机 HTTP 服务）、酷狗用 KuGouMusicApi、波点用 `bodian-music-api`，都依赖 Node 的 `http`、`crypto`、`fs`。Coda 的插件要从 Coda 自己的 Swift 适配器移植 |

folia 以 AGPL-3.0 发布，Coda 同为 AGPL-3.0。借鉴接口定义（类型名、成员名、文档结构）时在 `ThirdPartyNotices` 注明出处。

## 2. 目标、非目标与硬约束

**目标**

1. 平台与音源都以插件形式加载；宿主代码里不再有任何一家平台的实现，应用安装包里也不带任何插件。
2. 任何人都可以按同一格式写平台插件和音源插件，用户在「设置 → 插件」安装；所有插件走同一套安装、确认与权限规则。
3. 插件格式与 folia 的音源模组尽量同形：清单字段、能力 id、成员名、数据形状能对上的都对上，方便作者在两边移植。
4. 后续新功能（歌词源、首页模块等）通过新增能力或扩展点提供，不改插件格式的大版本。

**非目标（本轮不做）**

- 不兼容直接加载 folia 的模组包（它们依赖 Node 与 Electron）。
- 不做原生插件，Mac 也不做：两端都只加载 JS 插件。
- 插件不能画任意界面。界面类扩展只开放声明式描述（第 9 节）。
- 不做插件市场服务端，不预置任何插件地址；插件来源由用户自行添加（第 8 节）。

**硬约束**（沿用 [平台适配层重构方案](../archive/native-platforms/platform-adapter-refactor.md) 第 3 节，插件化后仍须满足）

| 约束 | 插件化后的做法 |
| --- | --- |
| `Track` / `ProviderSong` / `ProviderPlaylist` 的 JSON 编码不变（iCloud 同步、离线下载、历史） | 宿主保留一份「旧平台编码表」：平台 id 为 `netease`、`qq`、`kugou`、`qishui`、`bodian` 的歌曲与歌单，`data` 里与旧平铺键同名的字段（`qqMid`、`kugouHash`、`qishui`…）按白名单写回顶层；其余插件的 `data` 写进新增的 `pluginData` 键。编码表按平台 id 生效，与插件是谁写的无关。`PlatformGoldenTests` 继续把关 |
| `identifier(provider:kind:value:)` 结果不变 | 平台标识字符串即现有 `rawValue`，哈希输入不变；平台 id 为 `netease` 的歌曲继续用正数数字 ID |
| `MusicProvider` rawValue 不变 | 想承接旧数据的插件，把 `sources[].id` 写成这五个旧 id 之一；同一 id 同时只能有一个已安装插件 |
| 钥匙串里已保存的账号可读 | 插件在清单 `legacy` 里声明要承接的旧 id；启用确认窗口写明「将使用已保存的 ××× 登录」，用户确认后才把旧钥匙串键交给它（第 8.2 节） |
| 聚合模式语义不变 | 每个插件一个独立的 JS 上下文，并发请求天然隔离；代际检查留在宿主入口层 |
| iOS 上 JavaScriptCore 没有 JIT | 加解密、压缩、大块二进制处理由宿主原生实现，经宿主 API 提供（第 7 节）；JS 只做请求拼装与数据映射 |

## 3. 插件包格式

一个插件是一个目录，分发时打成 zip，扩展名为 `.codaplugin`：

```
bodian/
  plugin.json        清单（必需）
  index.js           脚本入口（必需），单文件，已打包
  locales/           可选，<语言>.json
  assets/            可选，静态资源（平台标识图等）
  coda.sig.json      可选，作者自己的 Ed25519 签名（第 8.2 节）
```

### 3.1 清单 `plugin.json`

```json
{
  "coda": 1,
  "id": "bodian",
  "name": "波点音乐",
  "version": "1.0.0",
  "author": "某作者",
  "description": "波点音乐：扫码登录、搜索、播放、歌词、曲库与歌单改动。",
  "main": "index.js",
  "host": ">=0.2.0",
  "locales": "locales",
  "assets": "assets",
  "permissions": ["net", "storage", "secrets"],
  "hosts": ["*.kuwo.cn", "*.bodian.cn"],
  "secrets": ["session", "deviceId"],
  "sources": [
    {
      "id": "bodian",
      "name": { "zh-Hans": "波点音乐", "en": "Bodian Music" },
      "shortName": "波点",
      "mark": { "image": "assets/mark.png", "palette": ["#FF4D4F", "#FF7A45", "#FFA940", "#FFC069"] },
      "requires": ["search@1", "songs@1", "playback.audio@1", "lyrics@1", "auth@1", "library@1", "catalog@1", "mutations@1"]
    }
  ],
  "legacy": { "bodian": { "keychain": ["bodian.session", "bodian.deviceId"] } },
  "updateURL": "https://…/bodian.json",
  "repository": "https://github.com/…",
  "bugs": "https://github.com/…/issues"
}
```

| 字段 | 说明 |
| --- | --- |
| `coda` | 插件格式的大版本（对应 folia 的 `folium`）。小版本只增不改，由宿主能力查询体现 |
| `id` | 插件 id，小写字母、数字、`-` |
| `main` | 脚本入口，单个文件。作者用 TS / ESM 写，用 esbuild 打成一个 IIFE（JavaScriptCore 的公开 API 不支持 ES 模块加载） |
| `host` | 支持的 Coda 版本范围；上界过期时可手动「仍然尝试加载」 |
| `permissions` | 功能开关，不是安全边界（与 folia 一致）：未声明就调用对应宿主 API 直接拒绝。取值见第 7 节 |
| `hosts` | 允许请求的域名（通配）。启用确认窗口里列出；不在列表里的请求被拒绝。音源插件常需任意域名，可写 `"*"`，确认窗口会醒目提示 |
| `secrets` | 钥匙串槽位名，每个 64 KB |
| `sources[]` | 插件提供的平台或音源，不运行脚本也能读到：设置页、启用确认都读它 |
| `sources[].id` | 平台 id，全局唯一；已有同 id 的已安装插件时安装被拒绝，需先卸载 |
| `sources[].requires` | 用到的标准能力。宿主没实现其中一个时清单校验失败 |
| `sources[].mark` | 标识图与四色调色板（对应现在 `PlatformDescriptor.palette`，用于生成混合歌单封面） |
| `sources[].enableNotice` | 启用前要让用户看到的一句话 |
| `legacy` | 要承接的旧平台数据：键是五个旧平台 id 之一（须与某个 `sources[].id` 相同），值列出要读的旧钥匙串键。只能列出宿主旧平台表里该平台确有的键，启用时单独确认 |
| `updateURL` | 可选，返回最新版本号、下载地址与 SHA-256 的 JSON |

一个插件可以声明多个 `sources`（例如一个插件同时提供平台和一个只做歌词的源）。只提供取流的音源插件（洛雪类）也走 `sources`，只声明 `playback.audio@1`（第 5.3 节）。

### 3.2 脚本入口

```js
// index.js（打包后的单文件）
module.exports.activate = function (coda) {
  const api = createBodianApi(coda)           // 插件自己的请求层，用 coda.net / coda.crypto
  const handle = coda.sources.register({
    id: 'bodian',
    getAvailability: () => ({ configured: true }),
    describeFailure: (operation, error) => null,
    capabilities: {
      'search@1':   { searchSongs: (q, limit, offset) => api.searchSongs(q, limit, offset), /* … */ },
      'songs@1':    { getSong: id => api.song(id), getSongs: ids => api.songs(ids) },
      'playback.audio@1': {
        qualities: ['standard', 'high', 'lossless', 'hires'],
        getAudioSource: (song, quality) => api.playURL(song, quality),
      },
      'lyrics@1':   { getLyrics: song => api.lyrics(song) },
      'auth@1':     { /* getLoginStatus、logout、getLoginMethods、createQr、checkLogin … */ },
      // …
    },
  })
  // 注册之后才能 await
  return () => { /* 停用时的收尾，可选 */ }
}
```

- 与 folia 一致：在 `activate` 的第一个 `await` 之前注册，宿主第一屏才找得到；清单没声明的 id、重复注册、没有能力都抛错。
- 能力或成员随账号变化（登录后多出曲库能力）时调 `handle.changed()`，宿主重新读取。
- 失败抛 `coda.sources.error(code, message, details)`。常用取值：`auth-required`、`membership-required`、`region-blocked`、`not-found`、`no-stream`、`unsupported`、`rate-limited`、`network`（见 `PluginSDK/coda.d.ts`），宿主按取值决定界面提示。

## 4. 运行时

### 4.1 每个插件一个上下文

- 每个启用的插件一个 `JSContext`（同一个 `JSVirtualMachine` 不共享），在自己的串行队列上执行，与现有 `LXScriptRuntime` 相同。
- 宿主调用插件：在插件队列上调用能力成员，拿到 Promise 后桥接为 Swift `async`。插件调用宿主：宿主 API 都返回 Promise，原生侧在后台完成后回到插件队列 resolve。
- 时限：`activate` 5 秒；普通调用默认 20 秒，`playback.audio@1.getAudioSource` 默认 30 秒（汽水取整文件更久，插件可在能力上声明 `timeoutMs`，上限 60 秒）。超时的调用在宿主侧失败，插件里的 Promise 之后再 resolve 也被丢弃。
- 错误隔离：`activate`、每次能力调用、每个事件回调各自 try/catch；同一插件连续失败只记日志、在插件页标出，不弹提示（同 folia「音源方法失败是平常结果」）。
- 安全启动：上次启动未完成（插件初始化期间崩溃），下次启动询问是否不带插件启动，并标出最后在初始化的插件。
- iOS 上第三方应用的 JavaScriptCore 只有解释器，没有 JIT。JSON 解析是原生实现，不受影响；逐字节的加解密、压缩、歌词解码一律交给宿主 API。

### 4.2 宿主侧的适配

- `MusicProvider` 从封闭枚举改为字符串结构体 `MusicProvider(rawValue:)`，`Codable` 编码不变。共享代码不再引用任何具体平台；五个旧 id 只出现在「旧平台编码表」（`LegacyPlatforms`：平铺键白名单、网易云正数 ID、旧钥匙串键）里，只用于读写旧数据。`PlatformRegistry` 从穷尽 `switch` 改为运行时注册表，由插件管理器填充。
- 偏好里保存的当前平台（`music.provider`）指向未安装的插件时，界面进入「未安装平台插件」空状态，不回退到某个默认平台。
- 新增一个通用适配器 `ScriptPlatform`：遵循全部能力协议，每个方法把参数转成能力调用、把结果映射回呈现模型。插件没注册的能力不进 `PlatformDescriptor.endpoints`，界面按现有规则隐藏（「没登记的功能就隐藏」，不需要为 JS 插件改界面）。
- 新增 `ScriptAudioSource`：遵循 `AudioSource`，供换源取流与聚合查询使用，替代 `CustomAudioSource` 与五个 `*AudioSource`。
- `PlatformDescriptor` 的字段（首页模块、标题、`audioSourceFetchesWholeFile` 等）改由清单 `sources[]` 与能力声明生成。

## 5. 能力

### 5.1 沿用 folia 的标准能力

能力 id、成员名、参数与返回形状沿用 folia 的定义；Coda 有差异的地方在「Coda 差异」一列。

| 能力 | 主要成员 | 对应 Coda 能力（`MusicServiceFeature`） | Coda 差异 |
| --- | --- | --- | --- |
| `search@1` | `searchSongs`、`searchAlbums`、`searchPlaylists` | `searchSongs`、`searchAlbums`、`searchPlaylists` | 增加 `searchArtists`、`suggestions`（`searchSuggestions`） |
| `songs@1` | `getSong`、`getSongs`、`getAvailability`、`getCounterparts` | `songDetails` | — |
| `playback.audio@1` | `getAudioSource(song, quality)` | `playback`、`audioQualities` | 音质用 Coda 统一档位 id（见 [统一音质](unified-audio-quality.md)）；增加 `qualityOptions(song)`；返回值增加 `headers`、`format`、`encryption`（第 5.4 节统一解密入口） |
| `reports@1` | `reportPlayback` | `playbackReporting` | — |
| `lyrics@1` | `getLyrics`、`crossSource` | `lyrics` | 歌词可标 `encrypted: true`（`qrc` / `krc` / `lrcx`），由宿主经统一解密入口解开（第 5.4 节） |
| `auth@1` | `getLoginStatus`、`logout`、`getLoginMethods`、`createQr`、`checkLogin`、`submitLoginForm` | `login`、`profile` | 增加短信登录（`sendSmsCode`、`smsLogin`）与网页登录（`webLogin`，宿主开 WKWebView，第 7 节）；`getLoginStatus` 返回值增加会员快照 |
| `library@1` | `getUserPlaylists`、`getLikedSongIds`、`getUserAlbums`、`getCloudCollection`、`getListeningRankCollections` | `userPlaylists`、`likedSongs`、`collectionAlbums`、`recentPlays` | 增加 `getRecentSongs`、`getFollowedArtists` |
| `catalog@1` | `getPlaylistDetail`、`getPlaylistTracks`、`getAlbumDetail`、`getAlbumTracks`、`getArtistDetail`、`getArtistSongs`、`getArtistAlbums` | `playlistDetail`、`albumDetail`、`artistDetail`、`artistAlbums` | 增加 `getSimilarArtists`、`getSimilarSongs` |
| `recommendations@1` | `getDailySongs`、`getPersonalFm`、`getRecommendedCollections`、`dislikeSong` | `dailySongs`、`personalFM`、`fmFeedback`、`recommendedPlaylists`、`recommendedSongs`、`recommendationFeedback` | 增加 `getIntelligenceList`（心动模式）、`getRadarPlaylists` |
| `explore@1` | `getFeed`、`getSectionItems` | 探索页（`PlatformExplore`） | — |
| `mutations@1` | `likeSong`、`updatePlaylistTracks`、`createPlaylist`、`subscribePlaylist`、`subscribeAlbum` | `favoriteChanges`、`playlistCreation`、`playlistTrackAddition`、`playlistChanges`、`playlistSubscriptions` | 增加 `deletePlaylist`、`renamePlaylist`、`followArtist`、`setPlaylistCover` |
| `covers@1` | `hosts`、`sized` | 封面尺寸 | — |

### 5.2 Coda 新增的标准能力

folia 没有、Coda 现在有的功能，按同样的写法新增标准能力（以 `coda.` 前缀区分来源，宿主同样当标准能力处理）：

| 能力 | 成员 | 对应 Coda 能力 |
| --- | --- | --- |
| `coda.home@1` | `getHomeFeed()` → 有序分区列表（版式、标题、是否需要登录、内容），`getHomeModules()` | 首页模块（`PlatformHomeFeed`、`HomeModule`、`HomeFeedBlock`） |
| `coda.charts@1` | `getToplists()`、`getToplistPreview(id)` | `toplists`、`toplistSongs` |
| `coda.browse@1` | `getNewAlbums`、`getTopArtists`、`getCategoryPlaylists`、`getHighQualityPlaylists` | `newAlbums`、`topArtists`、`highQualityPlaylists` |
| `coda.comments@1` | `getComments(song, sort, cursor)`、`postComment`、`likeComment` | `comments`、`commentChanges` |
| `coda.cloud@1` | `getCloudTracks`、`uploadCloudFile(fileHandle)`、`deleteCloudTracks` | `cloud`、`cloudChanges` |
| `coda.stats@1` | `getPlayRanking(range)`、`getRankingPeriods()`、`getProfileStatistics()` | `playRanking`、`profileStatistics` |
| `coda.settingsSync@1` | `readSettings()`、`writeSettings(blob)` | （网易云保存 Coda 设置同步，宿主未使用） |

第三方自定义能力写成 `x.<插件 id>.<名字>@<版本>`，宿主不读。

### 5.3 音源插件（取流）

只为别的平台的歌取流的插件（现在的自定义音源）声明 `playback.audio@1`，并在能力上写 `foreignSongs: true`。宿主把别家的歌按 folia 的 `FoliumSourceForeignSong` 形状（来源平台 id、歌曲 id、歌名、歌手、专辑、时长）传给 `getAudioSource`。现有 `AudioSourceResolver` 的调度（并发查询、`QualityRace`、超时、降级）不变，只是候选音源从固定的五个加自定义，变成「所有启用且声明了取流的插件」。

洛雪（LX Music）脚本作为兼容类型保留：导入时宿主自动生成一个只含 `playback.audio@1` 的插件外壳，脚本仍跑在现在的 `LXHostPreload` 环境里。用户看到的是插件列表里的一项，「设置 → 自定义音源」页并入「设置 → 插件」。

### 5.4 统一解密入口

音频、歌词等内容的解密全部收在宿主的一个模块里：`Sources/Coda/Core/Decryption/`，对外只有一个入口 `ContentDecryption`。播放、下载、缓存、换源检查、歌词加载、插件宿主 API 都经它调用，别处不再各自实现解密。所有方案对所有插件一视同仁，按需调用：插件声明内容是哪种加密、给出密钥，宿主在真正需要明文时（播放、下载落盘、取歌词）才解。

**方案表**

| 类别 | `scheme` | 内容 | 输入 | 现在的代码位置（迁入 `Core/Decryption/`） |
| --- | --- | --- | --- | --- |
| 音频 | `qmc` | QQ 音乐 mflac / mgg / qmc 系列 | `ekey`；没有时依次尝试地址里的 `ekey` 参数、文件尾部内嵌密钥（QTag / 长度前缀）、按文件名匿名取密钥 | `Core/Player/QMCDecryptor.swift`、`Core/Player/EncryptedAudio.swift` |
| 音频 | `qishui` | 汽水 m4a：`mdat` 按块 AES-CTR | `play_auth`（宿主还原出 16 字节密钥） | `Core/API/Qishui/QishuiAudio.swift`（`key(from:)`、`decryptFile`、MP4 box 解析、头部音质判断） |
| 歌词 | `qrc` | QQ 音乐 QRC：十六进制 → 改版 3DES → zlib | 密文 | `Core/Player/Lyrics/QQMusicModifiedDES.swift`、`QQMusicLyricDecoder.swift` |
| 歌词 | `krc` | 酷狗 KRC：base64 → 去掉 `krc1` 头 → 固定密钥异或 → zlib | 密文 | `Core/API/Shared/AlternativeLyricsAPI.swift` 的 `decodeKRC` |
| 歌词 | `lrcx` | 酷我 / 波点逐字歌词：时间轴参数还原 | 原文与 `factors` | `Core/API/Bodian/BodianMusicAPI.swift` 的 `decodeWordTiming` |

新增方案只在这个模块里加一项，插件通过 `coda.decrypt.schemes()` 查询宿主支持哪些。

**入口形状（宿主内部）**

```swift
enum ContentDecryption {
    // 音频：只认文件，不把整首读进内存
    static func audioKey(_ scheme: AudioScheme, key: String?) throws -> AudioKey        // 校验并还原密钥
    static func probe(_ header: Data, key: AudioKey) throws -> AudioProbe              // 只解开头，判断格式、音质、声道
    static func decryptFile(_ source: URL, to destination: URL, key: AudioKey) throws  // 整首解密落盘
    static func playable(_ url: URL) async throws -> URL                               // 带密钥标记的地址 → 可播放的本地文件
    // 歌词：小块文本
    static func lyrics(_ scheme: LyricScheme, _ payload: String) throws -> String
}
```

- 密钥随地址传递沿用现在的做法：宿主把 `{ url, encryption }` 转成带 fragment 的地址（`#coda-ekey=…`、汽水的 `play_auth` 标记），fragment 不会发给服务器；队列、缓存、下载记录都只存这个地址，需要明文时交给 `ContentDecryption.playable`。
- 最近 3 个解密文件留作重播（现有行为）；下载与离线保存的是解密后的文件。

**插件怎么用**

- 音频（声明式）：`playback.audio@1.getAudioSource` 返回

  ```js
  { url, quality: 'lossless', format: 'flac', encryption: { scheme: 'qmc', key: ekey } }
  { url, quality: 'lossless', encryption: { scheme: 'qishui', key: playAuth } }
  ```

  音频文件不进 JS（iOS 无 JIT，几十 MB 在解释器里太慢），插件只交密钥。
- 歌词（两种都可以）：
  - 声明式：`lyrics@1.getLyrics` 返回 `{ main: { format: 'qrc', encrypted: true, text } }`，宿主解密后交给现有解析器；
  - 按需：插件自己调 `await coda.decrypt.lyrics('krc', payload)` 拿到明文，再做自己的处理。
- 洛雪脚本（兼容类型）返回 `{ url, ekey }` 时，宿主同样转成 `encryption: { scheme: 'qmc' }`。

**不归这里管的**：请求签名与接口传输加解密（网易云 weapi / eapi、酷狗接口响应的 AES-CBC 与播放日志、QQ 音乐收藏传输、洛雪脚本的加密函数）属于平台协议，随插件移植，插件用 `coda.crypto` 的原语自己实现，不进 `ContentDecryption`。

## 6. 数据模型映射

| 插件侧（同 folia） | 宿主呈现模型 | 规则 |
| --- | --- | --- |
| `FoliumSourceSong`（`id`、`publicId`、`title`、`artists[]`、`album`、`durationMs`、`coverUrl`、`data`） | `Track` / `ProviderSong` | 网易云：`id` 是数字字符串，转成正数 `Int` 原样使用；其余平台：`identifier(provider:kind:"song", value: id)` 得到负数 ID 并登记到目录。`artists[]` 的 id 写入 `ProviderArtist` |
| `data` | 平台引用 | 平台 id 是五个旧 id 之一时：`data` 里与旧平铺键同名的字段（`qqMid`、`qqMediaMid`、`kugouHash`、`kugouAlbumAudioId`、`qishui`、`bodian`…）按 `LegacyPlatforms` 白名单写回顶层，编码不变，其余字段进 `pluginData`；其他平台 id：整个 `data` 存进 `PlatformTrackReference.plugin([String: JSONValue])`，编码为 `pluginData` 键 |
| `FoliumSourceCollection`（`type` 为 playlist / album / artist / radio / cloud / listening_rank） | `PlaylistSummary`、`AlbumSummary`、`ArtistSummary`、`ProviderPlaylist` | `isOwned`、`isLiked` 直接对应「我创建的」「我喜欢」；`data` 规则同上（`qqDirectoryID`、`kugouCreateListID`…） |
| `FoliumSourceLyricsResult`（`main`、`wordByWord`、`translationText`、`romanizationText`） | `LyricResponse` | `qrc` / `krc` / `yrc` / `ttml` 交给现有解析器 |
| `FoliumSourceUser` + 会员快照 | `AccountSummary`、`MusicMembershipSnapshot` | — |

`PlatformTrackReference` 从五个固定分支变为「旧平台的已知字段 + `pluginData`」。宿主共享代码只读通用字段，平台私有字段原样存取、原样交回插件。

## 7. 宿主 API（`coda.*`）

| 命名空间 | 内容 | 权限 |
| --- | --- | --- |
| `coda.net` | `fetch(url, init)`：任意方法（含带正文的 GET，波点需要）、二进制正文、超时、重定向控制、取响应头；每个插件独立的 Cookie 罐 `coda.net.cookies`（读写、导入导出）；`multipart` 表单 | `net`，域名受 `hosts` 限制 |
| `coda.crypto` | `md5`、`sha1`、`sha256`、`hmac`、`aes`（ECB / CBC / CTR / GCM）、`rsa`（无填充模幂、PKCS#1 v1.5、OAEP）、`des`、`randomBytes`、`uuid` | 无 |
| `coda.codec` | `base64`、`hex`、`utf8`、`zlib.inflate/deflate`、`gzip` | 无 |
| `coda.decrypt` | `schemes()`：宿主支持的解密方案；`lyrics(scheme, payload)`：按需解密歌词（`qrc` / `krc` / `lrcx`）。音频解密不在 JS 里调用，只能在 `getAudioSource` 的返回值里声明（第 5.4 节） | 无 |
| `coda.files` | 用户经宿主文件选择器选中的本地文件，以不透明句柄交给插件：`describe(handle)` 返回大小、文件名、MD5（宿主分块计算）、标签里的歌名 / 歌手 / 专辑 / 时长；插件拿不到路径，也不能读未经用户选择的文件 | `files.pick` |
| `coda.net.upload` | `upload(url, { file: handle, method, headers, offset, length, onProgress })`：宿主从磁盘流式读取正文上传，文件不进 JS 内存；支持分片（`offset` / `length`）与进度回调 | `net`，域名受 `hosts` 限制 |
| `coda.storage` | 键值存储，每插件 4 MB；同步读的小值用 `pageStore`（同 folia） | `storage` |
| `coda.secrets` | 清单 `secrets` 声明的钥匙串槽位 | `secrets` |
| `coda.ui` | `openWebSession({ url, userAgent, finishWhen: { cookie \| urlPrefix }, inject })`：弹出 WKWebView 登录 / 安全验证页，返回 Cookie 与最终地址；`openExternal(url)`；`toast(text)` | `ui.web` |
| `coda.device` | 系统、应用版本、语言、稳定的设备 id（每插件不同） | 无 |
| `coda.i18n` | `key()`、`text()`，读插件的 `locales/` | 无 |
| `coda.log` | 分级日志，进现有日志系统；凭据值不写日志 | 无 |
| 全局补齐 | `setTimeout` / `setInterval`、`URL`、`URLSearchParams`、`TextEncoder` / `TextDecoder`、`atob` / `btoa`、`console` | 无 |

`coda.ui.openWebSession` 覆盖现在所有直接用 WKWebView 的地方：QQ 音乐网页登录取回跳地址里的授权码，网易云网页登录读 Cookie；登录过程中打开的网页由登录页呈现，不经主窗口。`coda.ui.openPage({ url, userAgent, fetchHosts })` 是后台隔离网页，供插件执行脚本、读取 Cookie，必要时盖在登录页上显示；汽水 passport 登录由官方 bdms 组件在其中签名，缺少签名时平台扫码后返回 7 / 1049。

## 8. 安装与管理

### 8.1 设置入口

「设置 → 插件」一页，分四段：

1. **音乐平台与音源**：每个 `source` 一行，三态 启用 / 只用于匹配 / 停用（同 folia），切换不用重启。停用的插件不创建上下文；它在队列、历史、歌单里的歌保留，标「平台未启用」。没装任何平台插件时，这里是空状态，说明如何添加插件源或从文件安装。
2. **已安装插件**：名称、版本、作者、来源（哪个插件源 / 文件 / 网址）、签名状态（未签名 / 作者密钥已固定 / 签名与固定密钥不符）、权限与域名、承接的旧平台数据、错误记录；操作：检查更新、清除数据、卸载。
3. **插件源**：用户自行添加的索引地址（类似 AltStore 的源）。索引是一个 JSON，列出若干插件的 id、名称、版本、下载地址与 SHA-256。应用不预置任何插件源。
4. **安装**：从插件源选择、从文件（`.codaplugin`，iOS 用文件选择器、Mac 也支持拖入）、从网址、导入洛雪脚本（`.js`，兼容类型）。

### 8.2 信任

所有插件一视同仁，没有哪个插件因为来源不同而获得额外权限。

- **安装**：先解压到暂存目录校验（清单合法、`main` 存在、包不超过 32 MB、与插件源或 `updateURL` 给出的 SHA-256 一致），通过后原子替换。新装的插件默认停用。
- **启用确认**：原生弹窗列出插件提供的平台、权限、可访问域名、会保管哪些平台的登录；确认绑定到包内容的 SHA-256，内容一变需重新确认。插件不是沙箱（与 folia 一致），确认窗口写明这一点。
- **承接旧数据**：插件在 `legacy` 里声明承接某个旧平台（如 `qq`）时，启用确认里单独一项「使用已保存的 QQ 音乐登录」，用户可以不勾选；不勾选则插件以空会话启动。旧钥匙串键同时只交给一个插件，卸载该插件时不删除旧键（除非用户点「清除数据」）。
- **作者签名（可选）**：插件可带作者自己生成的 Ed25519 签名 `coda.sig.json`（含公钥与对包摘要的签名）。首次安装时记下这个公钥；之后的更新必须由同一把密钥签名，否则拒绝更新并提示「签名与已安装版本不符」。没有签名的插件照常可用，只是更新时不做这项检查。应用里不内置任何公钥。

### 8.3 更新

更新来源依次为：安装它的插件源、清单的 `updateURL`、`repository` 指向的 GitHub 仓库最新正式 Release 里的 `<id>-<版本>.codaplugin`（同 folia）。启动约 1 分钟后检查一次，之后最多每 6 小时一次；更新需用户点击，内容变化后重新确认。

## 9. 其他扩展点（后续）

插件不能渲染 SwiftUI。界面类扩展只开放声明式描述，宿主用现有组件渲染：

- **歌词源**：`lyrics@1` 带 `crossSource`，可替代现在应用自带的额外歌词来源（`AMLLLyricsAPI`、`AlternativeLyricsAPI`）。
- **首页模块**：`coda.home@1` 返回的分区用现有版式（歌曲列表、歌单货架、榜单卡片、场景卡片…）。
- **插件设置项**：`settings@1` 返回表单描述（开关、单选、文本、按钮），宿主在插件详情页渲染。
- **播放事件**：`coda.events.on('playback.songChanged' | 'playback.ended', …)`，供上报、统计类插件使用。

## 10. 五个现有平台的迁移

五个平台改写为第三方插件后，在 Coda 仓库之外单独维护与发布，与其他人写的插件地位相同。Coda 仓库只保留：插件 SDK（宿主 API 与能力接口的类型定义）、一个示例插件、对拍测试工具。

### 10.1 源码与构建

```
Coda 仓库
  PluginSDK/
    coda.d.ts                      # 宿主 API 与能力接口的类型定义，供作者使用
    sample/                        # 示例插件：覆盖每个标准能力，用于宿主自测
  Tests/PluginParity/              # 对拍工具：用录制的响应驱动插件，比对呈现模型

平台插件仓库（独立）
  bodian/  src/*.ts  plugin.json  locales/  assets/
  kugou/   …
  qq/      …
  netease/ …
  qishui/  …
  index.json                       # 插件源索引
```

- 插件仓库用 esbuild 把每个插件打成单个 `index.js`，打包成 `.codaplugin` 发布，并更新插件源索引。
- 开发调试：DEBUG 构建可以从本机目录直接加载插件（环境变量 `CODA_PLUGIN_DEV_DIR`），改完脚本不用重新打包；Release 构建没有这个入口。
- 每个插件的请求层从现有 Swift 适配器逐个函数移植（`*MusicAPI.swift`、`*Platform+*.swift`），签名与加密改为调用 `coda.crypto`。

### 10.2 各平台的原生依赖

| 平台 | Swift 行数 | 需要宿主提供 | 备注 |
| --- | --- | --- | --- |
| 波点 | 1611 | MD5；带正文的 GET | 最小，作为试点 |
| 酷狗 | 4553 | AES、RSA（3 处）、MD5 | 有云盘；歌词现为纯 LRC |
| QQ 音乐 | 5641 | AES-CBC / GCM、RSA、MD5、SHA1；网页登录读 Cookie | 加密音频与 QRC 歌词走统一解密入口（`qmc`、`qrc`） |
| 网易云 | 2788 | AES-ECB / CBC（weapi / eapi / linuxapi）、MD5；`coda.files` 与 `coda.net.upload`（云盘上传） | 歌曲 ID 为正数，需保持；设置同步挂在网易云账号上；云盘上传整体迁入插件：`upload/check` → `nos/token/alloc` → 上传到 NOS → `upload/cloud/info/v2` → `cloud/pub/v2` 全由 JS 编排，宿主只负责选文件、算 MD5、读标签和流式上传 |
| 汽水 | 3698 | AES-CTR、SHA256；passport 登录与安全验证（11 处 WKWebView） | 取流要整文件解密，走统一解密入口（`qishui`） |

### 10.3 迁移顺序与对拍

顺序：**波点 → 酷狗 → QQ 音乐 → 网易云 → 汽水**，从依赖最少到最多。

每个平台的步骤：

1. 写 JS 插件。迁移期间 Swift 适配器仍在应用里，DEBUG 构建可切换由插件还是 Swift 适配器提供该平台。
2. 对拍测试：录制各接口的真实响应作为夹具，用同一份夹具分别驱动 Swift 适配器与 JS 插件，逐项比较映射出的呈现模型（`Track` JSON 逐字节一致、ID 一致、分页一致）。
3. Mac 与 iPhone、iPad 真机手动验证登录、搜索、播放、歌词、曲库、写操作，以及「承接旧数据」后已保存的账号、歌单、离线歌曲照常可用。

五个插件都通过后，一次性发布不含任何平台实现的 Coda 版本：删除 `Core/API/<平台>/` 与五个 `*AudioSource`，`Core/API/Shared/Platform/` 只剩呈现模型、能力协议、`ScriptPlatform`、注册表与 `LegacyPlatforms`。

### 10.4 现有用户升级

升级到不含平台的版本后，应用里没有任何平台，直到用户自己安装插件：

- 歌单、历史、离线下载、播放队列、iCloud 同步数据都保留；涉及的平台显示「未安装平台插件」。已下载的离线歌曲仍可播放。
- 钥匙串里的旧账号保留不动，装上声明了 `legacy` 的插件并确认后接着用，不用重新登录。
- 首次启动的说明页解释变化，并引导到「设置 → 插件」添加插件源或从文件安装。应用不预置、不推荐具体的插件地址。
- CHANGELOG 写明这一变化。

## 11. 已定与待决

**已定（2026-12-10）**

- **没有内置插件与官方插件，只有第三方插件。** 应用不带插件、不预置插件源、不内置签名公钥；五个现有平台改为独立发布的第三方插件。
- **Mac 与 iOS 统一用 JS 插件。** Mac 虽能加载原生代码，也不做原生插件；同一个 `.codaplugin` 两端通用，运行时与宿主 API 两端一致。
- **网易云云盘上传迁入 JS 插件。** 宿主新增 `coda.files` 与 `coda.net.upload`（第 7 节），上传流程由插件编排，见第 10.2 节。
- **iCloud 同步里的插件歌曲。** 开启 iCloud 同步后插件会随之安装；另一台设备仍没有同一插件时，歌曲显示「未安装平台插件」并保留数据，不删除。
- **音频与歌词解密由宿主保留，并整理成统一解密入口 `ContentDecryption`**（第 5.4 节）：汽水 AES-CTR、QQ 音乐 mflac / mgg、QRC、KRC、酷我逐字歌词都在这一处，对所有插件开放，按需调用。

**待决**

暂无。

## 12. 阶段

阶段 0a–7 已完成（2026-12-10）；8 未开始。五个插件的真机逐项验收结果未在本仓库记录。

| 阶段 | 内容 | 完成标准 |
| --- | --- | --- |
| 0a | 统一解密入口：把第 5.4 节方案表里的代码迁入 `Core/Decryption/`，播放、下载、缓存、歌词加载改为只经 `ContentDecryption` 调用；不改行为 | 现有解密相关测试通过；`Core/Decryption/` 之外不再有音频或歌词解密代码 |
| 0b | `MusicProvider` 改字符串结构体，`PlatformRegistry` 改运行时注册；抽出 `LegacyPlatforms`；`PlatformTrackReference` 加 `plugin` 分支 | 金样测试全部通过，行为无变化 |
| 1 | 插件运行时：从 `LXScriptRuntime` 抽出 `PluginRuntime`，实现第 7 节宿主 API；清单解析与校验；安装、确认、作者签名固定 | 单元测试覆盖宿主 API 与清单校验 |
| 2 | 「设置 → 插件」页：三态管理、插件源、从文件 / 网址安装、承接旧数据确认；洛雪脚本并入为兼容类型；`ScriptAudioSource` | 现有自定义音源在新页面里照常工作 |
| 3 | `ScriptPlatform` 通用适配器；`PluginSDK`（类型定义与示例插件）；DEBUG 本机目录加载 | 示例插件跑通搜索、播放、歌词 |
| 4 | 波点插件（试点），建立对拍测试流程 | 对拍一致，真机验证通过 |
| 5 | 酷狗、QQ 音乐、网易云插件依次完成 | 同上 |
| 6 | 汽水插件 | 同上 |
| 7 | 删除应用内全部平台实现；升级说明页；更新 `music-platforms.md`、`music-api-mapping.md`、`official-api/`（改为描述插件能力，平台细节随插件仓库维护） | 应用内无任何平台实现；升级后装插件即可恢复原有账号与数据 |
| 8 | 扩展点：歌词源、插件设置项、播放事件 | 按需 |
