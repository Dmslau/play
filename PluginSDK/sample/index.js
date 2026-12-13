// Sample Coda plugin: search and 30-second previews from the public iTunes
// Search API. Types: ../coda.d.ts. Keep each capability small: map the
// service's JSON to Coda's shapes and let the host do the rest.

const SEARCH = 'https://itunes.apple.com/search';
const LOOKUP = 'https://itunes.apple.com/lookup';

/** @param {import('../coda').Coda} coda */
module.exports.activate = function (coda) {
  const country = () => coda.storage.get('country', coda.device.language.startsWith('zh') ? 'cn' : 'us');

  async function get(url, query) {
    const response = await coda.net.fetch(url, { query: Object.assign({ country: country() }, query), timeout: 15000 });
    if (!response.ok) throw coda.sources.error('network', 'HTTP ' + response.status);
    return response.json();
  }

  function cover(url) {
    return url ? url.replace(/\/\d+x\d+bb\./, '/600x600bb.') : undefined;
  }

  /** @returns {import('../coda').Song} */
  function song(item) {
    return {
      id: String(item.trackId),
      title: item.trackName || '',
      artists: [{ id: item.artistId ? String(item.artistId) : undefined, name: item.artistName || '' }],
      album: { id: item.collectionId ? String(item.collectionId) : undefined, name: item.collectionName || '' },
      durationMs: item.trackTimeMillis || 30000,
      coverUrl: cover(item.artworkUrl100),
      // Anything needed later travels in `data` and comes back unchanged.
      data: { preview: item.previewUrl || null },
    };
  }

  function album(item) {
    return {
      id: String(item.collectionId), title: item.collectionName || '',
      artists: [{ id: item.artistId ? String(item.artistId) : undefined, name: item.artistName || '' }],
      coverUrl: cover(item.artworkUrl100), trackCount: item.trackCount,
      releaseDate: item.releaseDate ? Date.parse(item.releaseDate) : undefined,
      company: item.copyright,
    };
  }

  function artist(item) {
    return { id: String(item.artistId), name: item.artistName || '' };
  }

  async function search(keyword, entity, limit, offset) {
    const json = await get(SEARCH, { term: keyword, media: 'music', entity: entity, limit: String(Math.min(limit + offset, 200)) });
    const results = json.results || [];
    return { items: results.slice(offset, offset + limit), total: json.resultCount, hasMore: results.length >= limit + offset };
  }

  async function lookup(ids, entity) {
    const json = await get(LOOKUP, Object.assign({ id: ids.join(',') }, entity ? { entity: entity, limit: '200' } : {}));
    return json.results || [];
  }

  coda.sources.register({
    id: 'sample-previews',
    capabilities: {
      'search@1': {
        async searchSongs(keyword, limit, offset) {
          const page = await search(keyword, 'song', limit, offset);
          return { items: page.items.filter((i) => i.previewUrl).map(song), total: page.total, hasMore: page.hasMore };
        },
        async searchAlbums(keyword, limit, offset) {
          const page = await search(keyword, 'album', limit, offset);
          return { items: page.items.map(album), total: page.total, hasMore: page.hasMore };
        },
        async searchArtists(keyword, limit, offset) {
          const page = await search(keyword, 'musicArtist', limit, offset);
          return { items: page.items.map(artist), total: page.total, hasMore: page.hasMore };
        },
      },

      'songs@1': {
        async getSongs(songs) {
          const found = await lookup(songs.map((s) => s.id));
          return found.filter((i) => i.wrapperType === 'track').map(song);
        },
      },

      'playback.audio@1': {
        qualities: ['standard'],
        async getAudioSource(item) {
          let preview = item.data && item.data.preview;
          if (!preview) {
            const [found] = await lookup([item.id]);
            preview = found && found.previewUrl;
          }
          if (!preview) throw coda.sources.error('no-stream', coda.i18n.text('noPreview'));
          return { url: preview, quality: 'standard', format: 'm4a', durationMs: 30000 };
        },
      },

      'lyrics@1': {
        // The service has no lyrics; say so instead of failing.
        async getLyrics() {
          return { lrc: '' };
        },
      },

      'catalog@1': {
        async getAlbumDetail(item) {
          const results = await lookup([item.id], 'song');
          const info = results.find((r) => r.wrapperType === 'collection');
          if (!info) throw coda.sources.error('not-found');
          return { album: album(info), songs: results.filter((r) => r.wrapperType === 'track' && r.previewUrl).map(song) };
        },
        async getArtistDetail(item) {
          const results = await lookup([item.id], 'song');
          const info = results.find((r) => r.wrapperType === 'artist');
          if (!info) throw coda.sources.error('not-found');
          return { artist: artist(info), songs: results.filter((r) => r.wrapperType === 'track' && r.previewUrl).map(song) };
        },
        async getArtistAlbums(item, limit, offset) {
          const results = await lookup([item.id], 'album');
          const albums = results.filter((r) => r.wrapperType === 'collection').map(album);
          return { items: albums.slice(offset, offset + limit), hasMore: albums.length > offset + limit };
        },
        async getPlaylistDetail(item) {
          if (item.data && item.data.chart) {
            const feed = await coda.net.fetch('https://rss.applemarketingtools.com/api/v2/' + country() + '/music/most-played/50/songs.json');
            const json = await feed.json();
            const ids = ((json.feed && json.feed.results) || []).map((r) => r.id);
            const found = ids.length ? await lookup(ids) : [];
            const byId = new Map(found.map((r) => [String(r.trackId), r]));
            return { songs: ids.map((id) => byId.get(String(id))).filter((r) => r && r.previewUrl).map(song) };
          }
          throw coda.sources.error('not-found');
        },
      },

      'coda.charts@1': {
        async getToplists() {
          return [{ id: 'most-played', title: coda.i18n.text('chart'), type: 'chart', data: { chart: true } }];
        },
      },
    },
  });
};
