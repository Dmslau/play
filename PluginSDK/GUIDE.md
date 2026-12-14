# Coda 平台插件开发说明书

适用于插件格式 1（`"coda": 1`）、Coda 0.1.6。本文以宿主的实际实现为准，2026-12-12 核对。

- 完整类型定义：[`coda.d.ts`](coda.d.ts)
- 可直接运行的示例：[`sample/`](sample)
- 设计背景：[插件系统方案](../docs/architecture/plugin-system.md)（其中部分接口是规划，尚未实现，写插件时以本文和类型定义为准）

**目录**

1. [插件能做什么](#1-插件能做什么)
2. [写出第一个插件](#2-写出第一个插件)
3. [清单 plugin.json](#3-清单-pluginjson)
4. [运行环境](#4-运行环境)
5. [注册与生命周期](#5-注册与生命周期)
6. [数据形状](#6-数据形状)
7. [能力参考](#7-能力参考)
8. [登录与账号](#8-登录与账号)
9. [播放与加密音频](#9-播放与加密音频)
10. [歌词](#10-歌词)
11. [宿主 API](#11-宿主-api)
12. [错误处理](#12-错误处理)
13. [调试与测试](#13-调试与测试)
14. [打包、签名与发布](#14-打包签名与发布)
15. [已知限制](#15-已知限制)
16. [发布前检查](#16-发布前检查)

## 1. 插件能做什么

Coda 本身不带任何音乐平台，也没有官方插件。搜索、播放、歌词、登录、歌单、首页、榜单、评论、云盘都由第三方插件提供，同一个插件包在 Mac、iPhone、iPad 上通用。

插件只交数据，不画界面。它声明自己实现了哪些「能力」，Coda 据此显示对应功能；没实现的功能自动隐藏。所以可以先只做搜索和播放，以后再逐项补。

一个插件声明一个或多个 `source`，常见有三种：

| 类型 | 需要实现 | 在 Coda 里的表现 |
| --- | --- | --- |
| 音乐平台 | `search@1`、`playback.audio@1`，其余按需 | 作为平台出现；同时也能为其他平台的歌换源 |
| 纯音源 | 只有 `playback.audio@1`，并设 `foreignSongs: true` | 不作为平台显示，直接拿到别家的歌去取流 |
| 歌词来源 | `search@1` 加 `lyrics@1` | Coda 先用它搜索匹配，再取歌词；建议用户设为「只用于匹配」 |

用户在「设置 → 插件」里为每个 source 选择三种状态：**启用**、**只用于匹配**（不作为平台显示，只提供音源和歌词）、**停用**。

## 2. 写出第一个插件

新建文件夹 `hello-music`，放入两个文件。这个例子使用公开的 iTunes Search API，能搜索并播放 30 秒试听。

`plugin.json`：

```json
{
  "coda": 1,
  "id": "hello-music",
  "name": "你好音乐",
  "version": "1.0.0",
  "main": "index.js",
  "permissions": ["net"],
  "hosts": ["itunes.apple.com"],
  "sources": [
    {
      "id": "hello-music",
      "name": "你好音乐",
      "requires": ["search@1", "playback.audio@1"]
    }
  ]
}
```

`index.js`：

```js
module.exports.activate = function (coda) {
  function toSong(item) {
    return {
      id: String(item.trackId),
      title: item.trackName,
      artists: [{ id: String(item.artistId), name: item.artistName }],
      album: { id: String(item.collectionId), name: item.collectionName },
      durationMs: item.trackTimeMillis,
      coverUrl: item.artworkUrl100,
      data: { preview: item.previewUrl },   // 之后的调用里会原样交还
    };
  }

  coda.sources.register({
    id: 'hello-music',
    capabilities: {
      'search@1': {
        async searchSongs(keyword, limit, offset) {
          const res = await coda.net.fetch('https://itunes.apple.com/search', {
            query: { term: keyword, media: 'music', entity: 'song', limit: String(limit + offset) },
          });
          if (!res.ok) throw coda.sources.error('network', 'HTTP ' + res.status);
          const rows = (await res.json()).results.filter((r) => r.previewUrl);
          return { items: rows.slice(offset, offset + limit).map(toSong), hasMore: rows.length >= limit + offset };
        },
      },
      'playback.audio@1': {
        qualities: ['standard'],
        async getAudioSource(song, quality) {
          if (!song.data.preview) throw coda.sources.error('no-stream', '这首歌没有试听片段');
          return { url: song.data.preview, quality: 'standard', format: 'm4a' };
        },
      },
    },
  });
};
```

在 Coda 仓库目录下用 DEBUG 构建加载它：

```bash
CODA_PLUGIN_DEV_DIR=~/hello-music swift run
```

在「设置 → 插件」能看到它标着「开发」并处于「运行中」，就可以去搜索了。

> 直接运行的可执行文件没有版本号，所以 `swift run` 时不检查清单里的 `host`；打包后的应用会检查。

## 3. 清单 plugin.json

安装时，宿主在不运行脚本的情况下检查清单，有一项不合格就拒绝安装。

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `coda` | 是 | 插件格式版本，固定为 `1` |
| `id` | 是 | 插件 id，小写字母、数字、`-`，最长 64 个字符。更新时靠它识别同一个插件，发布后不要改 |
| `name` | 是 | 名称。可以是字符串，或按语言给出：`{ "zh-Hans": "…", "en": "…" }` |
| `version` | 是 | `主.次.修订`，例如 `1.2.0`。`-` 之后的预发布后缀不参与比较 |
| `main` | 是 | 入口脚本，相对路径，以 `.js` 结尾，不能含 `..` |
| `sources` | 是 | 至少一个，见下表 |
| `permissions` | 否 | 用到的权限，见下文 |
| `hosts` | 否 | 允许 `coda.net` 访问的域名。不写等于一个都不能访问 |
| `secrets` | 否 | 要使用的钥匙串槽位名 |
| `host` | 否 | 支持的 Coda 版本范围，如 `">=0.1.0 <1"`，多个条件用空格分开、同时满足 |
| `locales` | 否 | 字符串表所在文件夹，见 `coda.i18n` |
| `legacy` | 否 | 承接旧版本保存的登录，见[第 8 节](#承接旧版本的登录) |
| `author`、`description` | 否 | 安装确认页和详情页显示 |
| `repository`、`bugs` | 否 | 详情页的「项目主页」「反馈问题」 |
| `updateURL` | 否 | 检查更新的 https 地址，见[第 14 节](#14-打包签名与发布) |

`sources[]` 的字段：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `id` | 是 | 平台 id，小写字母、数字、`.`、`_`、`-`，最长 64 个字符。已被其他插件占用时无法安装。用户的歌单、历史、下载都按它归属，发布后不要改 |
| `name` | 是 | 平台名称 |
| `shortName` | 否 | 空间小时使用的短名 |
| `requires` | 是 | 会注册的全部标准能力。脚本注册了没写在这里的能力会报错（`x.` 开头的除外） |
| `mark.glyph` | 否 | 平台图标。SwiftUI `Path` 描述字符串，画在 24×24 网格上，填充绘制，例如 `"12 2 m 22 22 l 2 22 l h"`；也可以写一个字符，例如 `"试"`，显示为圆环加文字 |
| `mark.palette` | 否 | 四个同色系颜色 `#RRGGBB`，不足四个会退回灰色 |
| `enableNotice` | 否 | 启用前要提醒用户的一句话，例如「只能播放 30 秒试听」 |

不提供有效的 `glyph` 时，Coda 用 `shortName` 的首字符加圆环代替。`netease`、`qq`、`kugou`、`qishui`、`bodian` 五个 id 有内置图形，可以不写。

**权限**

| 权限 | 开放的 API |
| --- | --- |
| `net` | `coda.net.*` |
| `storage` | `coda.storage` |
| `secrets` | `coda.secrets`（读写自己的槽位） |
| `ui.web` | `coda.ui.openWebSession`、`coda.ui.openPage` |
| `files.pick` | `coda.files.pick` |

没声明就调用会抛 `permission-denied`。其余 API 不需要权限。

**域名**

`example.com` 只匹配它自己；`*.example.com` 匹配它自己和所有子域名；`*` 匹配任意网站，安装确认时会显示「可访问任意网站」。只写实际用到的域名，用户在确认页上会逐条看到。重定向到未列出的域名时不会跟随，插件收到的是那个 3xx 响应本身。音频地址和封面由播放器和图片组件加载，不受 `hosts` 限制。

## 4. 运行环境

脚本运行在 JavaScriptCore 里，不是 Node，也不是浏览器。

- **没有** `require`、`process`、`fs`、`Buffer`、`crypto`、`AbortController`、`structuredClone`、`performance`、`FormData`、`Blob`、`XMLHttpRequest`。
- **有** `fetch`（等同 `coda.net.fetch`）、`Headers`、`URL`、`URLSearchParams`、`TextEncoder` / `TextDecoder`、`atob` / `btoa`、`setTimeout` / `setInterval`、`queueMicrotask`、`console`，以及 `Intl` 等语言内置对象。
- 入口必须是**单个普通脚本**，用 `module.exports.activate` 导出。写 `export` 会直接报语法错误。
- Coda 支持 iOS 16，语法不要超出 Safari 16 的范围。
- iOS 上没有 JIT，逐字节循环很慢。哈希、加解密、压缩一律用 `coda.crypto` 和 `coda.codec`，它们由原生代码执行。

用 TypeScript 或多文件开发时，用打包工具输出 CommonJS 单文件，例如 esbuild：

```bash
npx esbuild src/index.ts --bundle --format=cjs --platform=neutral --target=safari16 --outfile=index.js
```

依赖里如果用到 Node 或浏览器专有的模块，打包可能成功，运行时仍会失败。

**隔离与时限**

- 每个插件有自己的运行环境、Cookie、存储和钥匙串槽位，互相看不到。
- 一个插件的脚本串行执行。等待网络时可以处理别的调用，所以多个请求会交错，共享变量要考虑这一点。
- 超时后宿主立即按失败处理，脚本之后再返回的结果会被丢弃。

| 调用 | 时限 |
| --- | --- |
| `activate` | 5 秒 |
| 一般能力调用 | 20 秒 |
| `uploadCloudFile` | 30 分钟 |
| `getAudioSource`，播放自己平台的歌 | 30 秒，可用 `timeoutMs` 调整，最多 60 秒 |
| `getAudioSource`，为其他平台的歌换源 | 连同搜索匹配共 10 秒；声明 `wholeFile` 的平台 20 秒 |
| 单次网络请求 | 20 秒，可用 `timeout`（毫秒）调整 |

## 5. 注册与生命周期

入口导出 `activate(coda)`，为清单里的每个 source 调用一次 `coda.sources.register`。请在第一个 `await` 之前注册，网络请求放到能力被调用时再做，否则会拖慢应用启动。

```js
module.exports.activate = function (coda) {
  const handle = coda.sources.register({
    id: 'my-music',
    capabilities: { /* 能力 id → 实现对象 */ },
    // 可选：当前能否提供服务，例如还缺某项配置
    async getAvailability() { return { configured: true }; },
  });

  // 可选：返回一个函数，插件停止时调用
  return () => { /* 收尾 */ };
};
```

下列情况会让启动失败：id 没在清单里声明、同一个 id 注册两次、一项能力都没有、能力没写进 `requires`。

**函数与常量。** 能力对象里，函数是可调用的成员，其余值（如 `qualities`、`dailyTitle`）是注册时读取的常量。宿主按成员是否存在来决定显示哪些功能，所以不支持的功能不要写一个只会抛错的函数，直接不写。

**能力变化。** 登录后多出某些成员时，修改能力对象，再调用 `handle.changed()`，宿主会重新读取。

**返回值。** 必须能转成 JSON。`Uint8Array` 不会按字节传回，需要时先转成 base64；`undefined` 视为 `null`。

**启动崩溃保护。** 如果应用在启动插件时意外退出，下次会暂停那个插件，由用户在详情页手动重新启动。

## 6. 数据形状

### 歌曲 Song

```js
{
  id: '12345',                                  // 必填，平台自己的 id
  title: '歌名',
  artists: [{ id: 'a1', name: '歌手' }],         // 也可以是字符串
  album: { id: 'al1', name: '专辑' },            // 也可以是字符串
  durationMs: 215000,
  coverUrl: 'https://…',
  fee: 1,                                       // 需要会员时为 1
  kind: 'cloud',                                // 仅云盘歌曲
  data: { mid: '…' },                           // 任意 JSON，之后原样交还
}
```

- **`id` 要稳定且唯一。** Coda 用「平台 id + 歌曲 id」生成内部编号，收藏、历史、下载都引用它。没有 `id` 的条目会被直接丢弃，不报错。
- **大整数 id 用字符串。** 超过 2^53 的数字在 JavaScript 里会丢精度。
- **带上歌手和专辑的 `id`，** 否则从歌曲跳转不到歌手页和专辑页。
- **`durationMs` 尽量准确。** 换源和歌词匹配都会比较时长。
- **取流和取歌词要用的私有字段放进 `data`。** 它会随歌曲保存，数月后从历史里播放时仍会交还，所以不要放会过期的签名地址，也不要放登录凭证。键名不要用 `_` 开头，宿主占用了其中一部分。
- 宿主交回歌曲时，`artists` 里只有名字；歌手 id 在 `data._artists`，专辑 id 在 `data._album`。自己需要时另存到 `data` 更稳妥。

### 歌单 Playlist

```js
{
  id: 'p1', title: '歌单名', coverUrl: '…', trackCount: 30, playCount: 12000,
  description: '…', copywriter: '推荐语',
  creatorName: '作者', creatorAvatarUrl: '…', ownerId: '42',
  type: 'playlist',        // 或 'chart'、'radio'
  isLiked: false,          // 当前账号的「我喜欢」
  isOwned: true,           // 当前账号创建
  isSubscribed: false,     // 当前账号收藏
  isDaily: false,          // 已作为每日推荐展示的歌单，避免重复
  data: {},
}
```

`isLiked` 决定哪个歌单是「我喜欢」，宿主不按歌单名字猜测。不能收藏的歌单（如系统生成的）可以加 `subscribable: false`，收藏按钮会隐藏。

### 专辑、歌手、分页

```js
// Album（releaseDate 为毫秒时间戳）
{ id, title, artists: [{ id, name }], coverUrl, trackCount, releaseDate, releaseType, description, company }
// Artist
{ id, name, coverUrl, description, aliases: ['别名'], songCount, albumCount }
// Page<T>
{ items: [], total: 100, hasMore: true }
```

专辑和歌手没有 `data` 字段，之后的调用只交还 `id`、名称和封面等基本信息，`id` 必须足以查到它们。分页务必给出 `hasMore`。

## 7. 能力参考

成员全部可选，除非注明。没写返回值的成员返回什么都可以，失败时抛错。

### `search@1` 搜索

| 成员 | 返回 |
| --- | --- |
| `searchSongs(keyword, limit, offset)` | `Page<Song>` |
| `searchAlbums(keyword, limit, offset)` | `Page<Album>` |
| `searchArtists(keyword, limit, offset)` | `Page<Artist>` |
| `searchPlaylists(keyword, limit, offset)` | `Page<Playlist>` |
| `suggestions(keyword, limit)` | `string[]` 搜索联想词 |

`searchSongs` 除了搜索页，还用于换源和匹配歌词。搜索时不要求用户已登录，尽量支持匿名搜索。

### `songs@1` 歌曲信息

`getSongs(songs)` → `Song[]`：补全歌曲详情。只在宿主手上仅有歌曲 ID、没有歌名时调用（例如旧版本保存的歌单），每次最多 500 首。按 `id` 对应，返回顺序不限，查不到的不用返回。

其他情况直接使用列表里已有的信息，所以搜索、歌单等接口返回的歌曲本身就要完整。

### `playback.audio@1` 播放

`getAudioSource(song, quality)` → `AudioSource`，`qualityOptions(song)` → `QualityOption[]`。见[第 9 节](#9-播放与加密音频)。

### `lyrics@1` 歌词

`getLyrics(song)` → `Lyrics`。见[第 10 节](#10-歌词)。

### `auth@1` 登录

见[第 8 节](#8-登录与账号)。

### `library@1` 我的音乐

| 成员 | 返回 |
| --- | --- |
| `getUserPlaylists()` | `Playlist[]`，创建的和收藏的都放这里，用 `isOwned` / `isSubscribed` 区分 |
| `getLikedSongs()` | `Song[]` |
| `getUserAlbums()` | `Album[]` |
| `getFollowedArtists()` | `Artist[]` |
| `getRecentSongs(limit)` | `[{ song, playedAt }]`，`playedAt` 为毫秒时间戳 |

常量：`playlistSectionTitle`（歌单分区标题）、`likedSongsAlwaysAvailable`、`followsArtistsByName`、`recentPlaysLimit`。

### `catalog@1` 歌单、专辑与歌手详情

| 成员 | 返回 |
| --- | --- |
| `getPlaylistDetail(playlist)` | `{ playlist, songs, isLiked, isOwned, isSubscribed }`，`songs` 要给全部歌曲，宿主不翻页。榜单也走这里 |
| `getAlbumDetail(album)` | `{ album, songs }` |
| `getArtistDetail(artist)` | `{ artist, songs }`，`songs` 是热门歌曲 |
| `getArtistTracks(artist, limit, offset)` | `{ items, hasMore, name }`；不提供时只显示详情里的歌曲 |
| `getArtistAlbums(artist, limit, offset)` | `Page<Album>` |
| `getSimilarArtists(artist)` | `Artist[]` |
| `getSimilarSongs(song, limit)` | `Song[]` |
| `getArtistAliases(artist)` | `string[]`，用于匹配歌词 |
| `getPlaylistCover(playlist)` | `string \| null`；不提供时取歌单详情里的封面 |

### `recommendations@1` 推荐

| 成员 | 返回 |
| --- | --- |
| `getDailySongs()` | `Song[]` 每日推荐 |
| `getRecommendedSongs()` | `Song[]` |
| `getPersonalFm()` | `Song[]` 私人漫游，每次给下一批 |
| `getRecommendedCollections(limit)` | `Playlist[]` |
| `dislikeSong(song, from)` | `from` 为 `'daily'` 时**必须**返回一首替换的歌，否则算失败；为 `'fm'` 时不用返回 |
| `getIntelligenceList(song, playlist)` | `Song[]` 心动模式；`playlist` 可能为 `null` |

常量：`dailyTitle`、`dailyRefreshNote`。

### `explore@1` 探索

| 成员 | 说明 |
| --- | --- |
| `shelves`（常量） | `[{ id, title, tier }]`，`tier` 为 `recommended`、`popular`、`curated`、`styles` |
| `getShelves()` | 动态分类，形状同上，取到后替换 `shelves` |
| `getSectionItems(id, offset, limit)` | `Page<Playlist>` |

### `mutations@1` 收藏与编辑

| 成员 | 返回 |
| --- | --- |
| `likeSong(song, liked)` | — |
| `createPlaylist(name, isPrivate)` | 新建的 `Playlist`，必须带 `id` |
| `deletePlaylist(playlist)` | — |
| `renamePlaylist(playlist, name)` | 平台最终保存的名字 |
| `updatePlaylistTracks(playlist, songs, adding)` | — |
| `subscribePlaylist(playlist, subscribed)` | — |
| `subscribeAlbum(album, saved)` | — |
| `isAlbumSubscribed(album)` | `boolean \| null` |
| `followArtist(artist, followed)` | — |
| `isArtistFollowed(artist)` | `boolean`；不提供时从关注列表判断 |

平台返回失败时一定要抛错。正常返回就表示已经生效，界面会据此更新。

### `coda.home@1` 首页

| 成员 | 说明 |
| --- | --- |
| `blocks`（常量） | `[{ slot, title, layout, requiresLogin, optional }]`，`layout` 为 `songs` 或 `playlists`；`slot` 自己命名，`playlists`、`trending`、`newSongs`、`radios`、`regional` 是 Coda 已有的名字 |
| `getHomeFeed(refresh)` | 以 `slot` 为键的对象，值是 `Song[]` 或 `Playlist[]`，与 `layout` 一致 |
| `modules`（常量） | 首页模块顺序：`similar`、`scenes`、`albums`、`artists`，或上面的 `slot`。不写时为：相似歌曲、全部 `blocks`、新碟、热门歌手（后两项和相似歌曲只在有对应能力时出现） |
| `getHomeSongs(areaId)` | 按地区的歌曲：0 全部、7 华语、96 欧美、8 日本、16 韩国 |
| `continuousMix`（常量） | `personalFM`、`guessYouLike` 或 `scenes` |
| `dailyTitle`（常量） | 首页每日推荐卡片的标题 |
| `getListeningScenes()` | `[{ title, mode, sceneId }]` 听歌场景 |
| `getSceneFeed(request)` | `{ songs, state }`，场景或电台的连续播放；返回更新后的 `state`，下次会带回来 |

### `coda.charts@1` 排行榜

- `getToplists()` → `Playlist[]`。点开榜单时调用 `catalog@1.getPlaylistDetail`，两者要一起实现。
- `getToplistPreview(chart)` → `Song[]` 或 `[{ song, previousRank, growthRatio }]`，宿主取前 10 条。

### `coda.browse@1` 浏览

| 成员 | 返回 |
| --- | --- |
| `getNewAlbums(limit, offset)` | `Album[]` |
| `getTopArtists(limit)` | `Artist[]` |
| `getCategoryPlaylists(category, order, limit, offset)` | `{ items, total, hasMore }` |
| `getHighQualityPlaylists(category, limit, before)` | `{ items, before, hasMore }`；`before` 首次为 0，之后是你上次返回的整数 |
| `getDailyCollections()` | `Playlist[]`；不提供时用推荐歌单代替 |
| `getRadarPlaylists()` | `Playlist[]`，可带 `subtitle` |

### `coda.comments@1` 评论

| 成员 | 说明 |
| --- | --- |
| `getComments(song, sort, offset, limit, before)` | `sort` 为 `'hot'` 或 `'latest'`；返回 `{ comments, hotComments, total, hasMore }` |
| `postComment(song, content, replyTo)` | `replyTo` 为评论 id 或 `null` |
| `likeComment(song, commentId, liked)`、`deleteComment(song, commentId)` | — |
| `needsLogin`（常量） | 读评论是否需要登录 |

评论形状：`{ id, content, time, likedCount, liked, user: { id, nickname, avatarUrl }, replyTo: { nickname, content } }`，`time` 为毫秒时间戳。评论 `id` 必须是整数（可写成字符串）：非整数 id 会被换成内部编号，点赞、回复、删除时插件拿到的就不是原来的 id。

### `coda.cloud@1` 云盘

| 成员 | 说明 |
| --- | --- |
| `getCloudTracks()` | `{ items: [{ song, cloudId, fileSize }], size, maxSize }`，大小以字节计。调用时没有分页参数，需一次取全 |
| `uploadCloudFile(file)` | `file` 是文件句柄，配合 `coda.files.describe` 和 `coda.net.upload` 使用 |
| `deleteCloudTrack(song, cloudId)` | `cloudId` 是列表里给出的值，可能为 `null` |
| `listsUnmatchedFiles`（常量） | 列表含没匹配到歌曲的文件时设为 `true`，这类条目写 `{ fileId, fileName }` |

### `coda.stats@1` 听歌统计

- `getPlayRanking(userId, week)` → `[{ song, playCount }]`；`userId` 为 `null` 表示当前账号，`week` 为 `true` 表示最近一周。
- 平台有自己的统计周期时，用常量 `periods: [{ title, value }]` 加 `getListeningRank(period)`。
- `getProfileStatistics(userId)` → `{ level, listenSongs, follows, followeds, playlistCount }`。

### `reports@1` 听歌上报

- `reportPlayback(event)`：开始时 `{ type: 'start', song, position, quality }`，结束时 `{ type: 'end', song, position, progress, duration, completed }`，时间单位为秒。只收到自己平台歌曲的事件。
- `recentPlay(song)`：写入平台的最近播放，仅在登录后调用。

失败会被忽略，不影响播放。

### 自定义能力

以 `x.` 开头的能力不用写进 `requires`，目前宿主不会调用。

## 8. 登录与账号

宿主负责登录界面、保存凭证（存于系统钥匙串）和多账号切换，插件负责与平台对话。登录窗口支持**扫码**、**短信验证码**和**网页登录**，插件实现了哪几种就显示哪几种。

```js
'auth@1': {
  // 可选：多种扫码渠道，用户可切换
  qrChannels: [{ id: 'app', name: '某某音乐', prompt: '请用 App 扫码' }],

  async createQr(channel) {
    return { key: '轮询用的标识', url: '二维码内容', prompt: '请用某某 App 扫码并确认' };
    // 平台直接给图片时，用 imageBase64 代替 url
  },
  async checkLogin(key) {
    // status: 'waiting' | 'scanned' | 'expired' | 'error' | 'confirmed'
    return { status: 'confirmed', nickname: '昵称', credentials: { userid: '42', token: '…' } };
  },
  async cancelQr(key) {},

  async restoreSession(credentials) { session = credentials; },
  async logout() { session = null; },
  async getProfile(credentials) {
    return { userId: '42', nickname: '昵称', avatarUrl: 'https://…' };
  },
  async validate(credentials) { return 'valid'; },   // 'valid' | 'invalid' | 'unknown'
}
```

流程：

1. 宿主调用 `createQr`，显示二维码，之后每 3 秒调用一次 `checkLogin`。偶发错误可以直接抛出，连续 15 次失败才会中止。
2. 返回 `confirmed` 后，宿主用 `getProfile(credentials)` 确认账号；这里抛错就不会登录成功。
3. 宿主保存凭证，并调用 `restoreSession`。此后每次应用启动、切换到另一个账号、续期成功后都会调用它。
4. 退出登录时调用 `logout`，插件清掉内存里的会话。

要点：

- **切换账号时不会先调用 `logout`，** 宿主直接用新凭证调用 `restoreSession`。在这里要整体替换会话，并清掉上一个账号留下的缓存，如「我喜欢」歌单的 id。
- **`credentials` 只能包含字符串，并且必须有 `userid`，** 与 `getProfile` 返回的 `userId` 一致。缺少时，账号导入会失败，没有 `getProfile` 时也无法登录。
- **不要自己再保存一份凭证。** 以宿主传来的为准，多账号切换才不会错乱。
- `getProfile`、`validate`、`getMembership`、`revoke`、`refreshSession` 会带着凭证调用，对应的不一定是当前账号，请使用参数，不要用内存里的会话。
- `logout` 只清本地状态。要让服务器上的会话失效，写在 `revoke(credentials)` 里，宿主在需要时于 `logout` 之后调用。

**续期。** 凭证会过期的平台实现 `refreshSession(credentials)`，返回 `{ credentials, nextCheckSeconds }`。不需要更新时省略 `credentials`；`nextCheckSeconds` 会被限制在 60–3600 秒之间，不返回则不再定时检查。

**会员。** `getMembership(credentials)` 返回 `{ name, isMember, profile }`。`name` 目前只识别 Coda 已有的名称：`汽水会员`、`波点会员`、`波点大会员`、`音乐包`、`黑胶VIP`、`黑胶SVIP`、`绿钻`、`豪华绿钻`、`超级会员`、`VIP会员`、`豪华VIP`、`超级VIP`、`非会员`、`会员状态未知`。其他名称显示为「会员状态未知」，`isMember: false` 显示为「非会员」。

### 短信与网页登录

同时实现 `sendSmsCode` 和 `smsLogin` 会出现「短信验证码」，实现 `webLogin` 会出现「网页登录」。三种方式可以只提供其中几种：

```js
async sendSmsCode({ phone, countryCode }) {          // phone 只含数字，countryCode 目前固定为 '86'
  await requestCode(phone);
  return { resendSeconds: 60 };                      // 多少秒后可以重发，默认 60
},
async smsLogin({ phone, countryCode, code }) {
  return { credentials: { userid: '42', token: '…' }, nickname: '昵称' };
},
async webLogin() {
  const { cookies } = await coda.ui.openWebSession({ url: 'https://example.com/login', finish: { cookie: 'session_id' } });
  return { credentials: { userid: '42', token: cookies.find((c) => c.name === 'session_id').value } };
},
async cancelLogin() {},                              // 可选：用户换了登录方式或关掉登录页，清掉中间状态
```

- 这三个调用的时限是 10 分钟，可以在里面等用户完成平台的安全验证。
- 失败时抛出带中文说明的错误，登录页会原样显示；抛 `cancelled` 则不显示。
- 平台要求滑块等验证时，打开平台自己的网页让用户完成，不要模拟或绕过。
- 返回的 `credentials` 与扫码登录完全一样，之后同样经过 `getProfile` 和 `restoreSession`。

### 网页验证

`coda.ui.openWebSession` 会打开一个独立的网页窗口，等到指定 Cookie 出现或到达指定地址后关闭，并返回全部 Cookie。它可用于平台的安全验证等场景：

```js
const { cookies, url } = await coda.ui.openWebSession({
  url: 'https://example.com/verify',
  title: '安全验证',
  finish: { cookie: 'session_id', urlPrefix: 'https://example.com/done' },
});
```

`finish` 的几个条件满足任意一个即结束：出现 `cookie` 中的任一 Cookie；将要打开以 `urlPrefix` 开头的地址（该页不会真正载入，返回的 `url` 是完整地址，可从中取授权码）；用户点了 `button` 指定文字的按钮，用于没有明确结束标志的验证页。

登录过程中打开时，网页盖在登录页上。用户取消时抛 `cancelled`。等待用户操作的时间也计入当前能力调用的时限：`webLogin`、`sendSmsCode`、`smsLogin` 有 10 分钟，其他调用只有 20 秒，别在里面等待长时间操作。

### 后台网页

有些平台的登录请求必须由它自己的网页组件发出。`coda.ui.openPage` 在后台打开一个隔离的网页（独立 Cookie，主页面只能停留在 `url` 的源），插件在里面执行脚本：

```js
const page = await coda.ui.openPage({ url: 'https://example.com/', fetchHosts: ['verify.example.com'] });
const text = await page.evaluate('const r = await fetch(path); return await r.text();', { path: '/login/qrcode' });
const cookies = await page.cookies();
await page.close();
```

- `evaluate(script, args)` 把 `script` 当作异步函数体执行，`args` 的键就是参数名，返回值须能转成 JSON。`runScript('lib/x.js')` 执行插件包里的脚本文件。
- `show({ title })` 把网页盖在登录页上，供用户完成平台的安全验证，`hide()` 收起；只能在登录页打开时使用。用户点「取消」时，网页的 `window` 会收到 `coda:dismiss` 事件。验证耗时可能超过一次能力调用的时限，应让它在后台进行，`checkLogin` 先返回 `scanned`。
- 网页脚本要访问 `fetchHosts` 里的其他域名又受跨域限制时，用 `window.webkit.messageHandlers.codaFetch.postMessage({ url, method, headers, body })`，得到 `{ status, headers, body, url }`。请求带网页自己的 Cookie，不跟随重定向。
- `url` 与 `fetchHosts` 的域名都要写进 `hosts`。
- 系统可能在应用进入后台时结束网页进程，之后的调用抛 `page-lost`，此时 `load()` 重新载入（Cookie 保留）再继续。
- 用完要 `close()`，登录取消时（`cancelQr`）也要关闭。

### 承接旧版本的登录

旧版 Coda 内置过 `netease`、`qq`、`kugou`、`qishui`、`bodian` 五个平台。使用这些 source id 的插件会接管用户已有的歌单、历史、下载和账号。歌曲 `data` 里会出现旧字段，例如 QQ 音乐的 `qqMid`，插件要能处理。`netease` 的数字 id 会直接作为内部编号，须保持为正整数。

还要读取旧的钥匙串条目时，在清单里声明：

```json
"legacy": { "kugou": { "keychain": ["beans.kugou.auth.v2"] } }
```

用户同意后，用 `coda.secrets.legacy('beans.kugou.auth.v2')` 读取，只读。用户可以拒绝，此时调用会抛错，要有退路。

## 9. 播放与加密音频

```js
'playback.audio@1': {
  qualities: ['standard', 'exhigh', 'lossless'],
  async getAudioSource(song, quality) {
    return { url: 'https://…', quality: 'exhigh', format: 'mp3', bitrate: 320, size: 8123456, durationMs: 215000 };
  },
}
```

音质 id 从低到高为 `standard`（标准）、`higher`（较高）、`exhigh`（极高）、`lossless`（无损）、`hires`（Hi-Res）；另有 `jyeffect`（高清臻音）、`sky`（全景声）、`jymaster`（母带）。

- **返回实际拿到的音质。** 请求无损但平台只给 320k 时，`quality` 写 `exhigh`。界面按这个值显示。
- 不返回 `quality` 时，宿主会当作请求的音质。
- 播放地址不能附带自定义请求头，需要 `Referer` 等请求头才能访问的地址无法播放。
- 每首歌可用音质不同时，实现 `qualityOptions(song)`，返回 `[{ quality, title, restriction, actual }]`；`restriction` 是不可用的原因。不实现则使用 `qualities`。

| 常量 | 作用 |
| --- | --- |
| `timeoutMs` | `getAudioSource` 的时限，最多 60000 |
| `namesOwnTiers` | 使用平台自己的音质名称，由 `title` 给出 |
| `wholeFile` | 播放前须取得整个文件；换源时限放宽到 20 秒，且不参与预加载 |
| `foreignSongs` | 纯音源插件设为 `true` |

### 加密音频

插件只交出加密方式和密钥，不要在脚本里解密音频。宿主在播放和下载时解密。

```js
return { url, quality: 'lossless', encryption: { scheme: 'qmc', key: ekey } };
```

| `scheme` | 内容 | `key` |
| --- | --- | --- |
| `qmc` | QQ 音乐 mflac / mgg 系列 | `ekey` |
| `qishui` | 汽水音乐 AES-CTR 加密的 m4a | `play_auth` |

其他加密格式不支持。拿到这类文件时，换用未加密的音质，或抛 `no-stream`。

### 为其他平台的歌取流

**平台插件**不用额外处理：Coda 用 `searchSongs` 搜索，比对歌名、歌手和时长，再把匹配的歌交给 `getAudioSource`。

**纯音源插件**设 `foreignSongs: true` 后，`getAudioSource` 直接收到别家的歌：

```js
{ source: 'qq', id: '…', songId: -123, title: '歌名', artists: ['歌手'], album: '专辑', durationMs: 215000, data: {} }
```

注意这里的 `artists` 是字符串数组。`id` 和 `data` 来自原平台，可能缺失。换源时限很短，请尽快返回；没有结果就抛 `not-found` 或 `no-stream`。

## 10. 歌词

```js
async getLyrics(song) {
  return {
    lrc: '[00:01.00]第一句\n[00:05.20]第二句',
    main: { format: 'yrc', text: '[1000,2000](1000,500,0)第(1500,500,0)一(2000,1000,0)句' },
    translation: '[00:01.00]First line',
    romanization: '[00:01.00]di yi ju',
  };
}
```

全部字段可选。`lrc` 是逐行歌词；`main` 是逐字歌词，只有 `main` 时宿主会自动生成逐行版本。

| `main.format` | 内容 | 加密时 |
| --- | --- | --- |
| `yrc` | 网易云逐字格式：`[行开始,行时长](字开始,字时长,0)字`，单位毫秒 | — |
| `qrc` | QQ 音乐 | `encrypted: true`，`text` 为十六进制密文 |
| `krc` | 酷狗 | `encrypted: true`，`text` 为 base64 密文 |
| `lrcx` | 酷我、波点 | — |

- 纯音乐返回 `{ instrumental: true }`。
- 没有歌词返回 `{}`，不要抛错。
- 自己的格式可以转换成 YRC 再返回。需要先解密再处理时，用 `coda.decrypt.lyrics('qrc' | 'krc', text)`。
- 为其他平台的歌提供歌词，须同时实现 `search@1.searchSongs`。

## 11. 宿主 API

### 网络 `coda.net`

```js
const res = await coda.net.fetch('https://api.example.com/v1/songs', {
  method: 'POST',
  query: { page: '1' },           // 附加到地址
  json: { ids: [1, 2] },          // 或 form: {…}，或 body: 字符串 / 字节 / URLSearchParams / multipart
  headers: { Referer: 'https://example.com/' },
  timeout: 10000,                 // 毫秒
  userAgent: '…',                 // 默认是桌面 Safari
  redirect: 'manual',             // 不跟随重定向；'error' 遇到重定向时抛 network
  cookies: false,                 // 不使用 Cookie 罐
});
res.status; res.ok; res.headers.get('content-type');
await res.json();                 // 或 text()、bytes()、arrayBuffer()
```

- 有请求体时默认 `POST`，否则 `GET`。
- HTTP 错误状态不会抛错，要自己检查 `res.ok`。只有连接失败才抛 `network`。
- `text()` 按响应声明的字符集解码，支持 GBK。响应头没声明时，用 `new TextDecoder('gbk').decode(await res.bytes())`。
- 默认自动保存和携带 Cookie，重启后仍在。自己设置了 `Cookie` 请求头时，不再附加罐里的。
- `coda.net.cookies` 提供 `list`、`get`、`set`、`remove`、`clear`。`res.headers.getSetCookie()` 只给出 `name=value`，不含有效期等属性。

上传文件：

```js
await coda.net.upload('https://upload.example.com/', {
  file, method: 'PUT', headers: {}, offset: 0, length: 4194304,
  onProgress(sent, total) {},
});
```

不写 `offset` 和 `length` 时，文件从磁盘直接上传，不进入脚本内存。

### 加密 `coda.crypto` 与编码 `coda.codec`

字节参数可以是 `Uint8Array`、`ArrayBuffer`、字符串（按 UTF-8）、`{ hex: '…' }` 或 `{ base64: '…' }`。

```js
coda.crypto.md5('text');                                   // 十六进制字符串
coda.crypto.sha256(bytes, 'base64');                       // 'hex' | 'base64' | 'bytes'
coda.crypto.hmac('sha256', key, data);
coda.crypto.aes.encrypt(data, key, { mode: 'cbc', iv, output: 'base64' });
coda.crypto.aes.decrypt({ base64: text }, key, { mode: 'ecb', output: 'utf8' });
coda.crypto.rsa.encrypt(data, publicKeyPem, { padding: 'pkcs1', output: 'hex' });
coda.crypto.randomBytes(16); coda.crypto.uuid();

coda.codec.base64.encode(bytes, { url: true }); coda.codec.hex.decode('0aff');
coda.codec.gzip.decompress(bytes); coda.codec.zlib.inflate(bytes, 'raw');
coda.codec.concat(a, 'b', c);
```

- 哈希和 HMAC 都支持 `md5`、`sha1`、`sha256`、`sha384`、`sha512`。
- AES 支持 `cbc`（默认）、`ecb`、`ctr`、`gcm`；`des`、`tripleDes` 支持 `cbc`、`ecb`。默认 PKCS#7 填充，`padding: false` 关闭。
- 不写 `iv` 时按全零处理（GCM 必须提供）。
- GCM 加密结果的末尾 16 字节是校验标签；解密时标签可以留在末尾，或用 `tag` 传入。
- RSA 只支持公钥加密。`padding: 'none'` 是无填充运算，此时公钥也可以写成十六进制模数，指数固定为 65537。

### 存储

| API | 用途 | 说明 |
| --- | --- | --- |
| `coda.storage` | 设置、缓存 | `get(key, 默认值)`、`set`、`remove`、`keys`；值为 JSON，共 4 MB，超出抛 `storage-full` |
| `coda.secrets` | 设备密钥等敏感数据 | `get`、`set`、`remove`；槽位要在清单 `secrets` 里声明，每个 64 KB |

两者都是同步调用。用户在详情页「清除插件数据」会清空它们和 Cookie。

### 其他

| API | 说明 |
| --- | --- |
| `coda.files.pick({ types: ['mp3', 'flac'] })` | 让用户选一个文件，返回句柄；取消返回 `null` |
| `coda.files.describe(file)` | `{ name, extension, size, md5, isAudio, title, artist, album, durationMs }` |
| `coda.files.read(file, offset, length)` | 读取字节，一次最多 16 MB，不写 `length` 时为 4 MB |
| `coda.ui.toast(text)` | 短提示，前面会带插件名 |
| `coda.ui.openExternal(url)` | 在系统浏览器打开 |
| `coda.device` | `platform`（`macos` / `ios`）、`osVersion`、`appVersion`、`language`、`deviceId`（每个插件、每台设备不同的随机值） |
| `coda.i18n.text(key, values)` | 取 `locales/<语言>.json` 里的文字，`{name}` 会被替换 |
| `coda.log.debug / info / warn / error` | 日志。`warn` 和 `error` 显示在插件详情页 |
| `coda.version`、`coda.plugin` | Coda 版本；插件自己的 `id` 和 `version` |

`coda.i18n` 按从具体到宽泛的顺序查找字符串表：系统语言是 `zh-Hans-CN` 时，依次找 `zh-Hans-CN`、`zh-Hans`、`zh`、其他 `zh-*`，最后是 `en`，都没有就返回 `key` 本身。中文用 `zh-Hans.json` 或 `zh.json` 都可以。

## 12. 错误处理

```js
throw coda.sources.error('auth-required', '登录已过期，请重新扫码');
```

`message` 会直接显示给用户，请写清原因和下一步，不要带凭证、完整请求地址或原始响应。

| `code` | 何时使用 | 宿主的处理 |
| --- | --- | --- |
| `auth-required` | 需要登录或登录过期 | 我的音乐加载失败时优先显示这条信息 |
| `not-found` | 内容不存在 | 按「找不到歌曲」处理；换源时表示没有匹配 |
| `no-stream` | 有这首歌但没有可播放地址 | 换源时记为无可用音源，并保留你的说明 |
| `unsupported` | 不支持的操作 | 按「平台不支持」处理 |
| `membership-required`、`region-blocked`、`rate-limited`、`network`、自定义 | 其他情况 | 显示 `message` |

宿主自己抛出的 `code` 有 `permission-denied`、`invalid-argument`、`network`、`cancelled`、`crypto`、`decrypt`、`storage-full`、`secrets`、`file`、`timeout`。普通的 JavaScript 异常会变成 `script`。

常见错误做法：

- 接口失败时返回空数组。用户会以为歌单真的空了，应当抛错。
- 只看 HTTP 状态。很多平台用 200 返回业务错误码，要检查响应内容。

## 13. 调试与测试

**加载目录。** `CODA_PLUGIN_DEV_DIR` 可以指向一个插件文件夹，或包含多个插件文件夹的目录。只有 DEBUG 构建支持，加载后自动确认并启用，清单里的 `legacy` 也视为已同意。

使用打包后的开发版（会检查 `host`）。先退出正在运行的 Coda Dev，再执行：

```bash
CODA_PLUGIN_DEV_DIR=~/hello-music "/Applications/Coda Dev.app/Contents/MacOS/Coda"
```

**改动生效。** 改了脚本或字符串表，在插件详情页点「重新启动」；改了 `plugin.json`，重启应用。

**插件没出现在列表里。** 多半是清单校验失败，在系统日志里查看原因：

```bash
log stream --level debug --predicate 'subsystem == "wow.caicai.coda" && category == "plugins"'
```

**iPhone 和 iPad。** 打包成 `.codaplugin` 后，用「从文件安装」或「从网址安装」。

**自动化测试。** 宿主测试可以直接驱动插件，参考 [`PluginPlatformTests.swift`](../Tests/CodaCoreTests/PluginPlatformTests.swift)：用 `PluginRuntime` 加载文件夹，`invoke` 调用成员，再用 `ScriptPlatform` 检查映射后的结果。`PluginRuntime` 的 `protocolClasses` 参数可以用录制的响应代替真实网络。录制前去掉凭证和个人信息。

```bash
swift test --filter PluginPlatformTests
```

## 14. 打包、签名与发布

打包工具在 Coda 仓库里，以下命令均在仓库目录执行。

**签名（可选，建议做）。** 生成一次密钥，妥善保管，不要放进插件文件夹或仓库：

```bash
swift Scripts/coda-plugin.swift keygen ~/.coda-plugin.key
```

```bash
swift Scripts/coda-plugin.swift sign ~/hello-music ~/.coda-plugin.key
```

用户首次安装时，Coda 记下你的公钥，之后只接受同一把密钥签名的更新。**密钥丢失后，老用户只能卸载重装。** 签名之后再改动任何文件都要重新签名，失效的签名等同于未签名。

**打包：**

```bash
swift Scripts/coda-plugin.swift pack ~/hello-music
```

输出 `hello-music-1.0.0.codaplugin` 和两个值：`content digest` 是包内容的摘要，`package sha256` 是文件本身的校验值，写插件源时用后者。`.codaplugin` 是 zip 格式，最大 32 MB，以 `.` 开头的文件不会打进去；文件夹里的其他东西都会，先清理源码、测试数据和 `node_modules`。

**发布。** 把文件放到 https 地址，用户可以「从网址安装」。要让用户浏览和更新，提供一个插件源，即 https 地址上的 JSON：

```json
{
  "name": "我的插件源",
  "plugins": [
    {
      "id": "hello-music", "name": "你好音乐", "version": "1.0.0", "author": "作者", "description": "…",
      "url": "https://example.com/hello-music-1.0.0.codaplugin",
      "sha256": "<package sha256>"
    }
  ]
}
```

**更新。** 提高 `version`，重新签名、打包，再更新插件源。用户打开「设置 → 插件」时，Coda 会比较插件源里的版本，以及清单 `updateURL` 返回的 `{ "version", "url", "sha256" }`。用户需要手动点更新，而且**只要包内容有变化，就要重新确认权限后才会启用**，所以不必要的小版本会打扰用户。

## 15. 已知限制

以下是当前宿主的实际情况，与类型定义或设计文档的描述不同时，以这里为准。

| 项目 | 现状 |
| --- | --- |
| `mark.image`、`assets` | 可以写，但不会使用；图标用 `mark.glyph` |
| `covers@1`、`coda.settingsSync@1` | 可以声明，宿主目前不会调用 |
| 登录方式 | 只有扫码，没有账号密码或网页登录入口 |
| 会员名称 | 只识别固定名称，见[第 8 节](#8-登录与账号) |
| 插件设置界面 | 尚未提供 |
| 插件源自动刷新 | 没有后台检查，只在打开插件页时检查 |

## 16. 发布前检查

- [ ] `hosts` 和 `permissions` 只包含实际用到的项
- [ ] `requires` 与脚本注册的能力一致
- [ ] 未登录、登录过期、断网时，都有看得懂的提示
- [ ] 写操作失败时会抛错
- [ ] 返回的 `quality` 是实际音质
- [ ] 分页给出 `hasMore`，翻到最后能停下
- [ ] 重启应用后，能从历史记录播放以前的歌（检查 `data` 里没有过期地址）
- [ ] 切换账号后，不会看到上一个账号的内容
- [ ] 日志和错误信息里没有凭证
- [ ] 在 Mac 和 iPhone 或 iPad 上都实际安装试过
- [ ] 包里没有密钥、测试数据和多余文件
- [ ] 已提高 `version`，并重新签名、打包
