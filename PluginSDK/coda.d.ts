// Coda plugin SDK — host API and capability interfaces (plugin format 1).
//
// A plugin is a folder (or a `.codaplugin` zip of it) with `plugin.json` and
// one JavaScript entry. The entry exports `activate(coda)`, which registers
// each source declared in `plugin.json` with `coda.sources.register` before
// its first `await`. Capability ids, member names and data shapes follow
// folia-major's Folium 2 source mods where they overlap
// (https://github.com/chthollyphile/folia-major, AGPL-3.0).
//
// The runtime is JavaScriptCore without Node: no `require`, `process`, `fs`
// or Node `crypto`. Byte work (hashing, ciphers, compression, decryption)
// runs natively through `coda.crypto`, `coda.codec` and `coda.decrypt`.

export type Bytes = Uint8Array;
/** Anything the host accepts as bytes: a string is UTF-8. */
export type BytesLike = Uint8Array | ArrayBuffer | string | number[] | { base64: string } | { hex: string };
export type JSONValue = null | boolean | number | string | JSONValue[] | { [key: string]: JSONValue };

// ---------------------------------------------------------------------------
// plugin.json
// ---------------------------------------------------------------------------

export type LocalizedText = string | { [language: string]: string };

export interface PluginManifest {
  /** Plugin format version: 1. */
  coda: 1;
  /** `[a-z0-9-]+`, unique among installed plugins. */
  id: string;
  name: LocalizedText;
  /** Semantic version, e.g. `1.2.0`. */
  version: string;
  author?: string;
  description?: LocalizedText;
  /** Entry script, relative, ending in `.js`. */
  main: string;
  /** Coda versions this plugin runs on, e.g. `>=0.2.0 <1`. */
  host?: string;
  /** Folder of `<language>.json` string tables for `coda.i18n`. */
  locales?: string;
  assets?: string;
  permissions?: Array<'net' | 'storage' | 'secrets' | 'ui.web' | 'files.pick'>;
  /** Hosts `coda.net` may reach: `example.com`, `*.example.com`, or `*`. */
  hosts?: string[];
  /** Keychain slots `coda.secrets` may use. */
  secrets?: string[];
  sources: Array<{
    /** Platform id `[a-z0-9._-]{1,64}`. The ids `netease`, `qq`, `kugou`, `qishui`, `bodian` take over Coda's saved data for those platforms. */
    id: string;
    name: LocalizedText;
    shortName?: LocalizedText;
    /** `glyph`: a SwiftUI `Path` description on a 24×24 grid (filled), or one character. `image` is not drawn yet. */
    mark?: { glyph?: string; image?: string; palette?: [string, string, string, string] };
    /** Every capability id the source registers (except `x.` ones). */
    requires: CapabilityID[];
    enableNotice?: LocalizedText;
  }>;
  /** Saved logins of an old platform this plugin may read, after the user agrees. */
  legacy?: { [sourceID: string]: { keychain?: string[] } };
  /** https address answering `{ version, url, sha256 }`. */
  updateURL?: string;
  repository?: string;
  bugs?: string;
}

export type CapabilityID =
  | 'search@1' | 'songs@1' | 'playback.audio@1' | 'reports@1' | 'lyrics@1' | 'auth@1' | 'library@1'
  | 'catalog@1' | 'recommendations@1' | 'explore@1' | 'mutations@1' | 'covers@1'
  | 'coda.home@1' | 'coda.charts@1' | 'coda.browse@1' | 'coda.comments@1' | 'coda.cloud@1' | 'coda.stats@1'
  | 'coda.settingsSync@1';

// ---------------------------------------------------------------------------
// Data shapes
// ---------------------------------------------------------------------------

export interface ArtistCredit { id?: string; name: string; /** The artist's picture, where the answer carries it. */ coverUrl?: string }

export interface Song {
  /** The platform's own id. NetEase-style numeric ids stay numeric strings. */
  id: string;
  title: string;
  artists: ArtistCredit[] | string;
  album?: { id?: string; name: string } | string;
  durationMs?: number;
  coverUrl?: string;
  /** 1 when the song needs a membership. */
  fee?: number;
  /** Optional kind: `'cloud'` for cloud-drive entries so their Coda id stays separate from catalog songs. */
  kind?: 'song' | 'cloud';
  /** Anything the plugin needs later; stored with the song and handed back unchanged. */
  data?: { [key: string]: JSONValue };
}

export interface Playlist {
  id: string;
  title: string;
  coverUrl?: string;
  trackCount?: number;
  playCount?: number;
  copywriter?: string;
  /** Who made the list, as its page shows them. The host names the account's own lists itself. */
  creatorName?: string;
  creatorAvatarUrl?: string;
  /** The list's introduction, read from `getPlaylistDetail`. */
  description?: string;
  /** `chart` and `radio` are shown as such. */
  type?: 'playlist' | 'chart' | 'radio';
  /** The account's 「我喜欢」 list. */
  isLiked?: boolean;
  /** The daily recommendation list already shown as the daily songs card. */
  isDaily?: boolean;
  ownerId?: string;
  isOwned?: boolean;
  isSubscribed?: boolean;
  data?: { [key: string]: JSONValue };
}

export interface Album {
  id: string;
  title: string;
  artists?: ArtistCredit[] | string;
  coverUrl?: string;
  trackCount?: number;
  releaseType?: string;
  /** Milliseconds since 1970. */
  releaseDate?: number;
  description?: string;
  company?: string;
}

export interface Artist {
  id: string;
  name: string;
  coverUrl?: string;
  description?: string;
  /** Other names, shown under the artist's name. */
  aliases?: string[];
  /** The artist's whole catalog, not just the songs returned here. */
  songCount?: number;
  albumCount?: number;
}

export interface Page<T> { items: T[]; total?: number; hasMore?: boolean }

/** A song of another platform, handed to source-only plugins (`foreignSongs: true`). */
export interface ForeignSong {
  source: string;
  songId?: number;
  id?: string;
  data?: { [key: string]: JSONValue };
  title: string;
  artists: string[];
  album: string;
  durationMs: number;
}

export type Quality = 'standard' | 'higher' | 'exhigh' | 'lossless' | 'hires' | 'jyeffect' | 'sky' | 'jymaster';

export interface AudioSource {
  url: string;
  /** The tier actually served. */
  quality?: Quality;
  title?: string;
  format?: string;
  /** kbps or bps. */
  bitrate?: number;
  size?: number;
  durationMs?: number;
  /** The file is encrypted; Coda decrypts it while playing (`coda.decrypt.schemes()`). */
  encryption?: { scheme: 'qmc' | 'qishui'; key: string };
}

export interface QualityOption { quality: Quality; title?: string; restriction?: string; actual?: Quality }

export interface Lyrics {
  instrumental?: boolean;
  /** Plain LRC. */
  lrc?: string;
  /** Word-timed lyrics: NetEase YRC, or encrypted / third-party formats Coda decodes. */
  main?: { format: 'yrc' | 'qrc' | 'krc' | 'lrcx'; text: string; encrypted?: boolean };
  translation?: string;
  romanization?: string;
}

export interface Profile { userId: string; nickname?: string; avatarUrl?: string; vipType?: number }

export interface Comment {
  id: string;
  content: string;
  /** Milliseconds since 1970. */
  time: number;
  likedCount?: number;
  liked?: boolean;
  user: { id?: number; nickname: string; avatarUrl?: string };
  replyTo?: { nickname: string; content: string };
}

// ---------------------------------------------------------------------------
// Capabilities (members are optional: register what the platform has)
// ---------------------------------------------------------------------------

export interface Capabilities {
  'search@1'?: {
    searchSongs?(keyword: string, limit: number, offset: number): Promise<Page<Song>>;
    searchAlbums?(keyword: string, limit: number, offset: number): Promise<Page<Album>>;
    searchArtists?(keyword: string, limit: number, offset: number): Promise<Page<Artist>>;
    searchPlaylists?(keyword: string, limit: number, offset: number): Promise<Page<Playlist>>;
    suggestions?(keyword: string, limit: number): Promise<string[]>;
  };
  /** Called for songs Coda knows by id alone (e.g. saved before plugins); return what was found, in any order. */
  'songs@1'?: { getSongs?(songs: Song[]): Promise<Song[]> };
  'playback.audio@1'?: {
    /** Tiers offered when `qualityOptions` is absent. */
    qualities?: Quality[];
    /** The plugin names its own tiers (brand names) instead of Coda's. */
    namesOwnTiers?: boolean;
    /** The stream must be fetched whole before playing (e.g. encrypted MP4). */
    wholeFile?: boolean;
    /** Source-only plugins: `getAudioSource` receives songs of other platforms. */
    foreignSongs?: boolean;
    timeoutMs?: number;
    getAudioSource(song: Song | ForeignSong, quality: Quality): Promise<AudioSource>;
    qualityOptions?(song: Song | ForeignSong): Promise<QualityOption[]>;
  };
  'reports@1'?: {
    reportPlayback?(event: { type: 'start' | 'end'; song: Song; position: number; progress?: number; duration?: number; completed?: boolean; quality?: string }): Promise<void>;
    recentPlay?(song: Song): Promise<void>;
  };
  'lyrics@1'?: { getLyrics(song: Song): Promise<Lyrics> };
  'auth@1'?: {
    qrChannels?: Array<{ id: string; name: string; prompt?: string; singleDeviceHint?: string }>;
    createQr?(channel?: string): Promise<{ key: string; url?: string; imageBase64?: string; prompt?: string }>;
    checkLogin?(key: string): Promise<{ status: 'waiting' | 'scanned' | 'expired' | 'confirmed' | 'error'; credentials?: Record<string, string>; nickname?: string; message?: string }>;
    cancelQr?(key: string): Promise<void>;
    /** Phone sign-in; offered when both are implemented. `phone` is digits only, `countryCode` e.g. `86`. */
    sendSmsCode?(request: { phone: string; countryCode: string }): Promise<{ resendSeconds?: number } | void>;
    smsLogin?(request: { phone: string; countryCode: string; code: string }): Promise<{ credentials: Record<string, string>; nickname?: string }>;
    /** Signs in on the platform's own page, usually with `coda.ui.openWebSession`. */
    webLogin?(): Promise<{ credentials: Record<string, string>; nickname?: string }>;
    /** The user left the phone or web sign-in: drop what it kept. */
    cancelLogin?(): Promise<void>;
    /** Coda restores a saved account: put these credentials in use. */
    restoreSession?(credentials: Record<string, string>): Promise<void>;
    /** Renews an expiring session and reports when to check next. */
    refreshSession?(credentials: Record<string, string>): Promise<{ credentials?: Record<string, string>; nextCheckSeconds?: number } | null>;
    logout?(): Promise<void>;
    revoke?(credentials: Record<string, string>): Promise<void>;
    getProfile?(credentials: Record<string, string>): Promise<Profile>;
    validate?(credentials: Record<string, string>): Promise<'valid' | 'invalid' | 'unknown'>;
    getMembership?(credentials: Record<string, string>): Promise<{ name?: string; isMember?: boolean; profile?: Profile }>;
  };
  'library@1'?: {
    playlistSectionTitle?: string;
    likedSongsAlwaysAvailable?: boolean;
    followsArtistsByName?: boolean;
    recentPlaysLimit?: number;
    getUserPlaylists?(): Promise<Playlist[]>;
    getLikedSongs?(): Promise<Song[]>;
    getUserAlbums?(): Promise<Album[]>;
    getFollowedArtists?(): Promise<Artist[]>;
    getRecentSongs?(limit: number): Promise<Array<{ song: Song; playedAt?: number }>>;
  };
  'catalog@1'?: {
    getPlaylistDetail?(playlist: Playlist): Promise<{ playlist?: Playlist; songs: Song[]; isLiked?: boolean; isOwned?: boolean; isSubscribed?: boolean }>;
    getAlbumDetail?(album: Album): Promise<{ album: Album; songs: Song[] }>;
    getArtistDetail?(artist: Artist): Promise<{ artist: Artist; songs: Song[] }>;
    getArtistAlbums?(artist: Artist, limit: number, offset: number): Promise<Page<Album>>;
    getSimilarArtists?(artist: Artist): Promise<Artist[]>;
    getSimilarSongs?(song: Song, limit: number): Promise<Song[]>;
    /** The artist's songs page by page. Without it, the detail page's songs are shown all at once. */
    getArtistTracks?(artist: Artist, limit: number, offset: number): Promise<{ items: Song[]; hasMore?: boolean; name?: string }>;
    /** Other names (aliases, translations), used to match lyrics from other sources. */
    getArtistAliases?(artist: Artist): Promise<string[]>;
    /** A cover where the playlist's own entry has none. Without it, the detail page's cover is used. */
    getPlaylistCover?(playlist: Playlist): Promise<string | null>;
  };
  'recommendations@1'?: {
    dailyTitle?: string;
    dailyRefreshNote?: string;
    getDailySongs?(): Promise<Song[]>;
    getRecommendedSongs?(): Promise<Song[]>;
    getPersonalFm?(): Promise<Song[]>;
    getRecommendedCollections?(limit: number): Promise<Playlist[]>;
    /** `daily` returns a replacement song; `fm` returns nothing. */
    dislikeSong?(song: Song, from: 'daily' | 'fm'): Promise<Song | null>;
    getIntelligenceList?(song: Song, playlist: Playlist | null): Promise<Song[]>;
  };
  'explore@1'?: {
    shelves?: Array<{ id: string; title: string; tier?: 'recommended' | 'popular' | 'curated' | 'styles' }>;
    getShelves?(): Promise<Array<{ id: string; title: string; tier?: 'recommended' | 'popular' | 'curated' | 'styles' }>>;
    getSectionItems?(id: string, offset: number, limit: number): Promise<Page<Playlist>>;
  };
  'mutations@1'?: {
    likeSong?(song: Song, liked: boolean): Promise<void>;
    createPlaylist?(name: string, isPrivate: boolean): Promise<Playlist>;
    deletePlaylist?(playlist: Playlist): Promise<void>;
    /** Returns the name the platform kept. */
    renamePlaylist?(playlist: Playlist, name: string): Promise<string>;
    updatePlaylistTracks?(playlist: Playlist, songs: Song[], adding: boolean): Promise<void>;
    subscribePlaylist?(playlist: Playlist, subscribed: boolean): Promise<void>;
    subscribeAlbum?(album: Album, saved: boolean): Promise<void>;
    isAlbumSubscribed?(album: Album): Promise<boolean | null>;
    followArtist?(artist: Artist, followed: boolean): Promise<void>;
    /** Without it, the followed-artists list decides. */
    isArtistFollowed?(artist: Artist): Promise<boolean>;
  };
  'coda.home@1'?: {
    dailyTitle?: string;
    /** Module order on the home page (`'similar'`, `'scenes'`, `'albums'`, `'artists'`, or discovery block slot names). */
    modules?: string[];
    continuousMix?: 'personalFM' | 'guessYouLike' | 'scenes';
    /** Blocks of the home page, in order. */
    blocks?: Array<{ slot: string; title: string; layout: 'songs' | 'playlists'; requiresLogin?: boolean; optional?: boolean }>;
    /** Content by block slot. `refresh` asks for a fresh arrangement where supported. */
    getHomeFeed?(refresh?: boolean): Promise<{ [slot: string]: Song[] | Playlist[] }>;
    /** New/recommended songs by region (0 all, 7 Chinese, 96 Western, 8 Japanese, 16 Korean). */
    getHomeSongs?(areaId: number): Promise<Song[]>;
    /** Listening modes/scenes for platforms with a `'scenes'` home module. */
    getListeningScenes?(): Promise<Array<{ title: string; mode: string; sceneId?: number | null }>>;
    /** Continuous feed page for a listening scene or radio. */
    getSceneFeed?(request: {
      kind: 'scene' | 'radio';
      scene?: { title?: string; mode: string; sceneId?: number | null };
      radio?: { id: string; flowType: number; triggerInfo: string };
      state: { startedAt: number; requestCount: number; cursor: string; hasMore: boolean };
      excluding?: string[];
      played?: Array<{ media_id: string; type: string; duration: number; played_mills: number }>;
    }): Promise<{ songs: Song[]; state: { startedAt: number; requestCount: number; cursor: string; hasMore: boolean } }>;
  };
  'coda.charts@1'?: {
    getToplists?(): Promise<Playlist[]>;
    getToplistPreview?(chart: Playlist): Promise<Array<Song | { song: Song; previousRank?: number; growthRatio?: number }>>;
  };
  'coda.comments@1'?: {
    needsLogin?: boolean;
    getComments?(song: Song, sort: string, offset: number, limit: number, before?: number): Promise<{ comments: Comment[]; hotComments?: Comment[]; total?: number; hasMore?: boolean }>;
    postComment?(song: Song, content: string, replyTo: string | null): Promise<void>;
    likeComment?(song: Song, commentId: string, liked: boolean): Promise<void>;
    deleteComment?(song: Song, commentId: string): Promise<void>;
  };
  'coda.browse@1'?: {
    getNewAlbums?(limit: number, offset: number): Promise<Album[]>;
    getTopArtists?(limit: number): Promise<Artist[]>;
    /** Playlists by category name (「全部」 included). Without it, recommendations stand in for 「全部」. */
    getCategoryPlaylists?(category: string, order: string, limit: number, offset: number): Promise<{ items: Playlist[]; total?: number; hasMore?: boolean }>;
    /** `before` is 0 first, then the cursor the last page returned. */
    getHighQualityPlaylists?(category: string, limit: number, before: number): Promise<{ items: Playlist[]; before?: number; hasMore?: boolean }>;
    /** The day's playlists. Without it, recommended playlists stand in. */
    getDailyCollections?(): Promise<Playlist[]>;
    /** Generated playlists (NetEase 「私人雷达」) with their seed-song line. */
    getRadarPlaylists?(): Promise<Array<Playlist & { subtitle?: string }>>;
  };
  'coda.cloud@1'?: {
    listsUnmatchedFiles?: boolean;
    /** `cloudId` is the drive's own entry id, passed back to `deleteCloudTrack`. Sizes in bytes. */
    getCloudTracks?(): Promise<{ items: Array<{ song?: Song; cloudId?: JSONValue; fileSize?: number; fileId?: string; fileName?: string }>; hasMore?: boolean; size?: number; maxSize?: number }>;
    /** `file` is a `coda.files` handle of the file the listener chose. */
    uploadCloudFile?(file: string): Promise<void>;
    deleteCloudTrack?(song: Song, cloudId: JSONValue | null): Promise<void>;
  };
  'coda.stats@1'?: {
    /** `userId` null for the signed-in account. */
    getPlayRanking?(userId: string | null, week: boolean): Promise<Array<{ song: Song; playCount?: number }>>;
    /** The platform's own ranking periods; without them the account page offers 最近一周 / 全部时间. */
    periods?: Array<{ title: string; value: number }>;
    getListeningRank?(period: number): Promise<Array<{ song: Song; playCount?: number }>>;
    getProfileStatistics?(userId: string): Promise<{ level?: number; listenSongs?: number; follows?: number; followeds?: number; playlistCount?: number }>;
  };
  'coda.settingsSync@1'?: { [member: string]: unknown };
  [extension: `x.${string}`]: { [member: string]: unknown } | undefined;
}

export interface SourceDefinition {
  /** A source id declared in plugin.json. */
  id: string;
  capabilities: Capabilities;
  /** Whether the source can serve now (e.g. a required setting is filled in). */
  getAvailability?(): Promise<{ configured: boolean; message?: string }>;
}

export interface SourceHandle {
  id: string;
  /** Capabilities changed (e.g. after sign-in): the host reads them again. */
  changed(): void;
}

export interface SourceError extends Error {
  /** `auth-required`, `membership-required`, `region-blocked`, `not-found`, `no-stream`, `unsupported`, `network`, `rate-limited`… */
  code: string;
  details?: JSONValue;
}

// ---------------------------------------------------------------------------
// Host API
// ---------------------------------------------------------------------------

export interface FetchInit {
  method?: string;
  headers?: Record<string, string> | Headers;
  body?: BytesLike | URLSearchParams | Multipart | null;
  /** JSON body (sets Content-Type). */
  json?: JSONValue;
  /** Form body (sets Content-Type). */
  form?: Record<string, string> | URLSearchParams;
  /** Appended to the URL. */
  query?: Record<string, string> | URLSearchParams;
  /** Milliseconds; default 20 s, at most 60 s. */
  timeout?: number;
  redirect?: 'follow' | 'manual' | 'error';
  /** Use and store the plugin's own cookie jar (default true). */
  cookies?: boolean;
  userAgent?: string;
}

export interface CodaResponse {
  status: number;
  statusText: string;
  ok: boolean;
  url: string;
  redirected: boolean;
  headers: Headers & { getSetCookie(): string[] };
  bytes(): Promise<Bytes>;
  arrayBuffer(): Promise<ArrayBuffer>;
  /** Decoded with the response charset (gbk and others included). */
  text(): Promise<string>;
  json(): Promise<any>;
}

export interface Cookie { name: string; value: string; domain: string; path?: string; expires?: number }
export interface Multipart { readonly __codaMultipart: true }

export interface CipherOptions {
  mode?: 'ecb' | 'cbc' | 'ctr' | 'gcm';
  iv?: BytesLike;
  /** PKCS#7; `false` / `'none'` for none. */
  padding?: boolean | 'none';
  aad?: BytesLike;
  /** GCM tag, for decryption. */
  tag?: BytesLike;
  output?: 'bytes' | 'hex' | 'base64' | 'utf8';
}

export interface Coda {
  /** Coda's version. */
  version: string;
  plugin: { id: string; version: string };

  sources: {
    register(definition: SourceDefinition): SourceHandle;
    error(code: string, message?: string, details?: JSONValue): SourceError;
  };

  net: {
    /** Only hosts listed in plugin.json `hosts`; needs `net`. */
    fetch(url: string | URL, init?: FetchInit): Promise<CodaResponse>;
    cookies: {
      list(domain?: string): Cookie[];
      get(name: string, domain?: string): Cookie | null;
      set(cookie: Cookie): void;
      remove(name?: string, domain?: string): void;
      clear(): void;
    };
    multipart(fields: Array<{ name: string; value: BytesLike; filename?: string; contentType?: string }>): Multipart;
    /** Streams a picked file (or a slice of it) as the request body. */
    upload(url: string, options: { file: string; method?: string; headers?: Record<string, string>; offset?: number; length?: number; timeout?: number; cookies?: boolean; onProgress?(sent: number, total: number): void }): Promise<CodaResponse>;
  };

  crypto: {
    md5(data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    sha1(data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    sha256(data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    sha512(data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    hash(algorithm: 'md5' | 'sha1' | 'sha256' | 'sha384' | 'sha512', data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    hmac(algorithm: 'md5' | 'sha1' | 'sha256' | 'sha384' | 'sha512', key: BytesLike, data: BytesLike, encoding?: 'hex' | 'base64' | 'bytes'): any;
    aes: { encrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any; decrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any };
    des: { encrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any; decrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any };
    tripleDes: { encrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any; decrypt(data: BytesLike, key: BytesLike, options?: CipherOptions): any };
    rsa: {
      /** `publicKey`: PEM, or a hex modulus for `padding: 'none'` with exponent 65537. */
      encrypt(data: BytesLike, publicKey: string, options?: { padding?: 'pkcs1' | 'oaep' | 'oaep-sha256' | 'none'; output?: 'bytes' | 'hex' | 'base64' }): any;
    };
    randomBytes(count: number): Bytes;
    uuid(): string;
  };

  codec: {
    utf8: { encode(text: string): Bytes; decode(bytes: BytesLike): string };
    base64: { encode(bytes: BytesLike, options?: { url?: boolean }): string; decode(text: string): Bytes };
    hex: { encode(bytes: BytesLike): string; decode(text: string): Bytes };
    latin1: { encode(text: string): Bytes; decode(bytes: BytesLike): string };
    zlib: { inflate(bytes: BytesLike, format?: 'zlib' | 'gzip' | 'raw' | 'auto'): Bytes; deflate(bytes: BytesLike, format?: 'zlib' | 'gzip' | 'raw'): Bytes };
    gzip: { decompress(bytes: BytesLike): Bytes; compress(bytes: BytesLike): Bytes };
    concat(...parts: BytesLike[]): Bytes;
  };

  /** Coda's one decryption entry, open to every plugin. */
  decrypt: {
    /** `audio`: what an `AudioSource.encryption` may name (`qmc`, `qishui`); `lyrics`: `qrc`, `krc`, `lrcx`. */
    schemes(): { audio: string[]; lyrics: string[] };
    /** Decrypts `qrc` (hex) or `krc` (base64) lyrics to text. */
    lyrics(scheme: 'qrc' | 'krc', payload: string): string;
    /** Kuwo lrcx word timing: returns a function mapping a word's two raw numbers to milliseconds. */
    lrcxTiming(text: string): (a: number, b: number) => { start: number; duration: number } | null;
  };

  /** JSON values kept on this device (needs `storage`, 4 MB). */
  storage: { get<T = any>(key: string, fallback?: T): T; set(key: string, value: any): void; remove(key: string): void; keys(): string[] };
  /** Keychain slots declared in plugin.json `secrets` (needs `secrets`). */
  secrets: {
    get(slot: string): string | null;
    set(slot: string, value: string | null): void;
    remove(slot: string): void;
    /** A legacy keychain item the user handed over (plugin.json `legacy`). */
    legacy(key: string): string | null;
  };
  /** Needs `files.pick`. */
  files: {
    /** Returns a handle, or null when cancelled. */
    pick(options?: { types?: string[] }): Promise<string | null>;
    describe(handle: string): Promise<{ name: string; extension: string; size: number; md5: string; isAudio: boolean; title?: string; artist?: string; album?: string; durationMs?: number }>;
    read(handle: string, offset?: number, length?: number): Promise<Bytes>;
  };
  ui: {
    /** A sign-in page in an isolated web view (needs `ui.web`). */
    openWebSession(options: { url: string; title?: string; userAgent?: string; cookies?: Cookie[]; finish: { cookie?: string | string[]; urlPrefix?: string | string[]; button?: string } }): Promise<{ url: string; cookies: Cookie[] }>;
    /** A background web page in its own cookie jar (needs `ui.web`; `url` and `fetchHosts` must be in `hosts`). */
    openPage(options: { url: string; userAgent?: string; fetchHosts?: string[] }): Promise<WebPage>;
    openExternal(url: string): Promise<void>;
    toast(text: string): void;
  };
  /** `deviceId` is random per plugin and device, kept in the plugin's storage. */
  device: { platform: 'macos' | 'ios'; osVersion: string; appVersion: string; language: string; deviceId: string };
  i18n: { language(): string; text(key: string, values?: Record<string, string | number>): string };
  log: { debug(...args: any[]): void; info(...args: any[]): void; warn(...args: any[]): void; error(...args: any[]): void };
}

/** `coda.ui.openPage`. Calls fail with `page-lost` after the system ended the page's process (`load()` starts over), `cancelled` once closed. */
export interface WebPage {
  /** Loads `url` again; cookies stay. */
  load(): Promise<void>;
  /** Runs `script` as the body of an async function whose parameters are the names in `args`; returns a JSON value. */
  evaluate(script: string, args?: Record<string, any>): Promise<any>;
  /** Runs a `.js` file of the plugin package in the page. */
  runScript(path: string): Promise<void>;
  cookies(): Promise<Cookie[]>;
  /** Shows the page over the sign-in page; the user closing it dispatches `coda:dismiss` on `window`. */
  show(options?: { title?: string }): Promise<void>;
  hide(): Promise<void>;
  close(): Promise<void>;
}

/** The entry's export. May return a function called when the plugin stops. */
export type Activate = (coda: Coda) => void | (() => void) | Promise<void | (() => void)>;
