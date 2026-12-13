# AMLL TTML DataBase

Source: https://github.com/amll-dev/amll-ttml-db
License: CC0-1.0 (public domain dedication)

Coda's「AMLL TTML」lyrics source downloads lyrics from this database at runtime; no lyric file is bundled in the repository or the app.

- `metadata/raw-lyrics-index.jsonl` is downloaded at most once a day and cached in the user's Caches directory. It lists each submission's song name, artists, album and platform ids (NetEase, QQ Music, Apple Music, Spotify).
- A track is looked up by its own NetEase id or QQ Music mid; otherwise by name and artist against the index, accepted only through Coda's shared lyric metadata match.
- Files are fetched from the AMLL lyrics site (`amlldb.bikonoo.com`), jsDelivr or raw GitHub, in that order.

The lyrics are contributed by the AMLL community; the TTML author named in each file is shown as the lyric contributor.
