import Foundation

/// The JavaScript every plugin context runs before the plugin: the `coda`
/// object (docs/architecture/plugin-system.md §7), the web globals plugins
/// expect (timers, URL, TextEncoder, atob…), and the bridge the host uses to
/// invoke capabilities. Native work is reached through `__coda_native__`,
/// which this script hides from the plugin.
enum PluginHostPreload {
    static let script = #"""
(function () {
  'use strict';
  const N = globalThis.__coda_native__;
  delete globalThis.__coda_native__;
  const setup = N.setup;
  const freeze = Object.freeze;

  // ---------- errors ----------
  class CodaSourceError extends Error {
    constructor(code, message, details) {
      super(message || code);
      this.name = 'CodaSourceError';
      this.code = String(code || 'unknown');
      if (details !== undefined) this.details = details;
    }
  }
  function describeError(error) {
    if (error && typeof error === 'object') {
      return {
        code: error.code ? String(error.code) : (error.name === 'CodaSourceError' ? 'unknown' : 'script'),
        message: String(error.message || error),
        details: error.details === undefined ? null : safeJSON(error.details),
        stack: error.stack ? String(error.stack).slice(0, 2000) : null,
      };
    }
    return { code: 'script', message: String(error), details: null, stack: null };
  }
  function safeJSON(value) {
    try { return JSON.parse(JSON.stringify(value)); } catch (_) { return null; }
  }

  // ---------- async bridge ----------
  const pending = new Map();
  let nextCall = 1;
  function host(name, args, onProgress) {
    return new Promise(function (resolve, reject) {
      const id = nextCall++;
      pending.set(id, { resolve: resolve, reject: reject, onProgress: onProgress });
      N.async(name, id, args || []);
    });
  }
  globalThis.__coda_settle__ = function (id, ok, value) {
    const entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    if (ok) entry.resolve(value);
    else entry.reject(new CodaSourceError(value && value.code || 'network', value && value.message, value && value.details));
  };
  globalThis.__coda_progress__ = function (id, done, total) {
    const entry = pending.get(id);
    if (entry && entry.onProgress) { try { entry.onProgress(done, total); } catch (_) {} }
  };
  const sync = function (name) { return N.sync(name, Array.prototype.slice.call(arguments, 1)); };

  // ---------- timers ----------
  const timers = new Map();
  let nextTimer = 1;
  function schedule(fn, delay, args, repeat) {
    if (typeof fn !== 'function') throw new TypeError('callback must be a function');
    const id = nextTimer++;
    timers.set(id, { fn: fn, args: args, delay: Math.max(0, Number(delay) || 0), repeat: repeat });
    N.sync('timer', [id, Math.max(0, Number(delay) || 0)]);
    return id;
  }
  globalThis.__coda_timer__ = function (id) {
    const timer = timers.get(id);
    if (!timer) return;
    if (timer.repeat) N.sync('timer', [id, Math.max(10, timer.delay)]); else timers.delete(id);
    try { timer.fn.apply(undefined, timer.args); } catch (error) { N.sync('log', ['error', 'timer: ' + describeError(error).message]); }
  };
  globalThis.setTimeout = function (fn, delay) { return schedule(fn, delay, Array.prototype.slice.call(arguments, 2), false); };
  globalThis.setInterval = function (fn, delay) { return schedule(fn, delay, Array.prototype.slice.call(arguments, 2), true); };
  globalThis.clearTimeout = globalThis.clearInterval = function (id) { timers.delete(id); };
  globalThis.queueMicrotask = function (fn) { Promise.resolve().then(fn); };

  // ---------- text, base64 ----------
  globalThis.TextEncoder = class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(text) { return sync('utf8.encode', String(text === undefined ? '' : text)); }
  };
  globalThis.TextDecoder = class TextDecoder {
    constructor(label) { this.label = String(label || 'utf-8').toLowerCase(); }
    get encoding() { return this.label; }
    decode(bytes) { return bytes === undefined ? '' : sync('text.decode', bytes, this.label); }
  };
  globalThis.atob = function (text) { return sync('atob', String(text)); };
  globalThis.btoa = function (text) { return sync('btoa', String(text)); };

  // ---------- URL ----------
  function formEncode(text) {
    return encodeURIComponent(text).replace(/%20/g, '+').replace(/[!'()~]/g, function (c) {
      return '%' + c.charCodeAt(0).toString(16).toUpperCase();
    });
  }
  function formDecode(text) {
    try { return decodeURIComponent(text.replace(/\+/g, ' ')); } catch (_) { return text; }
  }
  class URLSearchParams {
    constructor(init) {
      this._list = [];
      this._url = null;
      if (init == null) return;
      if (typeof init === 'string') {
        this._parse(init);
      } else if (init instanceof URLSearchParams) {
        this._list = init._list.map(function (pair) { return pair.slice(); });
      } else if (Array.isArray(init) || typeof init[Symbol.iterator] === 'function') {
        for (const pair of init) this._list.push([String(pair[0]), String(pair[1])]);
      } else {
        for (const key of Object.keys(init)) this._list.push([key, String(init[key])]);
      }
    }
    _parse(text) {
      this._list = [];
      const query = text.charAt(0) === '?' ? text.slice(1) : text;
      if (!query) return;
      for (const part of query.split('&')) {
        if (!part) continue;
        const index = part.indexOf('=');
        const key = index < 0 ? part : part.slice(0, index);
        const value = index < 0 ? '' : part.slice(index + 1);
        this._list.push([formDecode(key), formDecode(value)]);
      }
    }
    _update() { if (this._url) this._url._search = this._list.length ? '?' + this.toString() : ''; }
    append(key, value) { this._list.push([String(key), String(value)]); this._update(); }
    delete(key) { key = String(key); this._list = this._list.filter(function (pair) { return pair[0] !== key; }); this._update(); }
    get(key) { key = String(key); const pair = this._list.find(function (p) { return p[0] === key; }); return pair ? pair[1] : null; }
    getAll(key) { key = String(key); return this._list.filter(function (p) { return p[0] === key; }).map(function (p) { return p[1]; }); }
    has(key) { key = String(key); return this._list.some(function (p) { return p[0] === key; }); }
    set(key, value) {
      key = String(key); value = String(value);
      const index = this._list.findIndex(function (p) { return p[0] === key; });
      if (index < 0) this._list.push([key, value]);
      else { this._list[index][1] = value; this._list = this._list.filter(function (p, i) { return i <= index || p[0] !== key; }); }
      this._update();
    }
    sort() { this._list.sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0; }); this._update(); }
    forEach(fn, self) { for (const pair of this._list) fn.call(self, pair[1], pair[0], this); }
    keys() { return this._list.map(function (p) { return p[0]; })[Symbol.iterator](); }
    values() { return this._list.map(function (p) { return p[1]; })[Symbol.iterator](); }
    entries() { return this._list.map(function (p) { return [p[0], p[1]]; })[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    get size() { return this._list.length; }
    toString() { return this._list.map(function (p) { return formEncode(p[0]) + '=' + formEncode(p[1]); }).join('&'); }
  }
  globalThis.URLSearchParams = URLSearchParams;

  class URL {
    constructor(href, base) {
      const parts = sync('url.parse', String(href), base === undefined ? null : String(base));
      if (!parts) throw new TypeError('Invalid URL: ' + href);
      this._protocol = parts.protocol; this._username = parts.username; this._password = parts.password;
      this._hostname = parts.hostname; this._port = parts.port; this._pathname = parts.pathname;
      this._search = parts.search; this._hash = parts.hash;
      this._params = new URLSearchParams(this._search);
      this._params._url = this;
    }
    get protocol() { return this._protocol; }
    set protocol(value) { value = String(value); this._protocol = value.endsWith(':') ? value : value + ':'; }
    get username() { return this._username; }
    set username(value) { this._username = String(value); }
    get password() { return this._password; }
    set password(value) { this._password = String(value); }
    get hostname() { return this._hostname; }
    set hostname(value) { this._hostname = String(value); }
    get port() { return this._port; }
    set port(value) { this._port = String(value); }
    get host() { return this._hostname + (this._port ? ':' + this._port : ''); }
    set host(value) { const parts = String(value).split(':'); this._hostname = parts[0]; this._port = parts[1] || ''; }
    get origin() { return this._protocol + '//' + this.host; }
    get pathname() { return this._pathname; }
    set pathname(value) { value = String(value); this._pathname = value.charAt(0) === '/' ? value : '/' + value; }
    get search() { return this._search; }
    set search(value) {
      value = String(value);
      this._search = value && value !== '?' ? (value.charAt(0) === '?' ? value : '?' + value) : '';
      this._params._parse(this._search);
    }
    get searchParams() { return this._params; }
    get hash() { return this._hash; }
    set hash(value) { value = String(value); this._hash = value && value !== '#' ? (value.charAt(0) === '#' ? value : '#' + value) : ''; }
    get href() {
      const auth = this._username ? this._username + (this._password ? ':' + this._password : '') + '@' : '';
      return this._protocol + '//' + auth + this.host + this._pathname + this._search + this._hash;
    }
    set href(value) { const next = new URL(value); Object.assign(this, next); this._params._url = this; }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }
  globalThis.URL = URL;

  // ---------- console ----------
  function format(args) {
    return Array.prototype.map.call(args, function (item) {
      if (typeof item === 'string') return item;
      if (item instanceof Error) return item.name + ': ' + item.message;
      try { return JSON.stringify(item); } catch (_) { return String(item); }
    }).join(' ');
  }
  const log = freeze({
    debug: function () { N.sync('log', ['debug', format(arguments)]); },
    info: function () { N.sync('log', ['info', format(arguments)]); },
    warn: function () { N.sync('log', ['warn', format(arguments)]); },
    error: function () { N.sync('log', ['error', format(arguments)]); },
  });
  globalThis.console = freeze({ log: log.info, info: log.info, debug: log.debug, warn: log.warn, error: log.error, trace: log.debug });

  // ---------- coda.codec ----------
  const codec = freeze({
    utf8: freeze({
      encode: function (text) { return sync('utf8.encode', String(text)); },
      decode: function (bytes) { return sync('text.decode', bytes, 'utf-8'); },
    }),
    base64: freeze({
      encode: function (bytes, options) { return sync('base64.encode', bytes, !!(options && options.url)); },
      decode: function (text) { return sync('base64.decode', String(text)); },
    }),
    hex: freeze({
      encode: function (bytes) { return sync('hex.encode', bytes); },
      decode: function (text) { return sync('hex.decode', String(text)); },
    }),
    latin1: freeze({
      encode: function (text) { return sync('latin1.encode', String(text)); },
      decode: function (bytes) { return sync('text.decode', bytes, 'latin1'); },
    }),
    zlib: freeze({
      inflate: function (bytes, format) { return sync('zlib.inflate', bytes, format || 'zlib'); },
      deflate: function (bytes, format) { return sync('zlib.deflate', bytes, format || 'zlib'); },
    }),
    gzip: freeze({
      decompress: function (bytes) { return sync('zlib.inflate', bytes, 'gzip'); },
      compress: function (bytes) { return sync('zlib.deflate', bytes, 'gzip'); },
    }),
    concat: function () { return sync('bytes.concat', Array.prototype.slice.call(arguments)); },
  });

  // ---------- coda.crypto ----------
  function output(bytes, encoding) {
    switch (encoding) {
      case 'hex': return sync('hex.encode', bytes);
      case 'base64': return sync('base64.encode', bytes, false);
      case 'utf8': return sync('text.decode', bytes, 'utf-8');
      default: return bytes;
    }
  }
  function hash(algorithm) {
    return function (data, encoding) { return output(sync('hash', algorithm, data), encoding || 'hex'); };
  }
  function cipher(algorithm, encrypt) {
    return function (data, key, options) {
      options = options || {};
      const bytes = sync('cipher', {
        algorithm: algorithm, mode: options.mode || 'cbc', encrypt: encrypt, data: data, key: key,
        iv: options.iv === undefined ? null : options.iv, padding: options.padding !== false && options.padding !== 'none',
        aad: options.aad === undefined ? null : options.aad, tag: options.tag === undefined ? null : options.tag,
      });
      return output(bytes, options.output || 'bytes');
    };
  }
  const crypto = freeze({
    md5: hash('md5'), sha1: hash('sha1'), sha256: hash('sha256'), sha512: hash('sha512'),
    hash: function (algorithm, data, encoding) { return output(sync('hash', algorithm, data), encoding || 'hex'); },
    hmac: function (algorithm, key, data, encoding) { return output(sync('hmac', algorithm, key, data), encoding || 'hex'); },
    aes: freeze({ encrypt: cipher('aes', true), decrypt: cipher('aes', false) }),
    des: freeze({ encrypt: cipher('des', true), decrypt: cipher('des', false) }),
    tripleDes: freeze({ encrypt: cipher('3des', true), decrypt: cipher('3des', false) }),
    rsa: freeze({
      encrypt: function (data, publicKey, options) {
        options = options || {};
        return output(sync('rsa', data, String(publicKey), options.padding || 'pkcs1'), options.output || 'bytes');
      },
    }),
    randomBytes: function (count) { return sync('random', Number(count) || 0); },
    uuid: function () { return sync('uuid'); },
  });

  // ---------- coda.decrypt ----------
  const decrypt = freeze({
    schemes: function () { return sync('decrypt.schemes'); },
    lyrics: function (scheme, payload) { return sync('decrypt.lyrics', String(scheme), String(payload)); },
    lrcxTiming: function (text) {
      const factors = sync('decrypt.lrcxFactors', String(text));
      return function (a, b) { return sync('decrypt.lrcxTiming', Number(a), Number(b), factors); };
    },
  });

  // ---------- coda.net ----------
  function headersObject(init) {
    const result = {};
    if (!init) return result;
    if (typeof init.forEach === 'function' && !Array.isArray(init)) {
      init.forEach(function (value, key) { result[String(key)] = String(value); });
    } else if (Array.isArray(init)) {
      for (const pair of init) result[String(pair[0])] = String(pair[1]);
    } else {
      for (const key of Object.keys(init)) if (init[key] != null) result[key] = String(init[key]);
    }
    return result;
  }
  class Headers {
    constructor(raw, setCookies) { this._raw = raw || {}; this._cookies = setCookies || []; }
    get(name) { const value = this._raw[String(name).toLowerCase()]; return value === undefined ? null : value; }
    has(name) { return String(name).toLowerCase() in this._raw; }
    getSetCookie() { return this._cookies.slice(); }
    forEach(fn, self) { for (const key of Object.keys(this._raw)) fn.call(self, this._raw[key], key, this); }
    entries() { return Object.entries(this._raw)[Symbol.iterator](); }
    keys() { return Object.keys(this._raw)[Symbol.iterator](); }
    [Symbol.iterator]() { return this.entries(); }
    toJSON() { return Object.assign({}, this._raw); }
  }
  class Response {
    constructor(raw) {
      this.status = raw.status; this.statusText = raw.statusText || ''; this.url = raw.url || '';
      this.ok = raw.status >= 200 && raw.status < 300; this.redirected = !!raw.redirected;
      this.headers = new Headers(raw.headers, raw.setCookies); this._body = raw.body;
    }
    bytes() { return Promise.resolve(this._body); }
    arrayBuffer() { const b = this._body; return Promise.resolve(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength)); }
    text() {
      const type = this.headers.get('content-type') || '';
      const match = /charset=([^;]+)/i.exec(type);
      return Promise.resolve(sync('text.decode', this._body, match ? match[1].trim() : 'utf-8'));
    }
    json() { return this.text().then(function (text) { return JSON.parse(text); }); }
  }
  function requestBody(init) {
    if (init.json !== undefined) return { body: JSON.stringify(init.json), type: 'application/json' };
    if (init.form !== undefined) {
      const params = init.form instanceof URLSearchParams ? init.form : new URLSearchParams(init.form);
      return { body: params.toString(), type: 'application/x-www-form-urlencoded' };
    }
    if (init.body instanceof URLSearchParams) return { body: init.body.toString(), type: 'application/x-www-form-urlencoded;charset=UTF-8' };
    if (init.body && init.body.__codaMultipart) return { body: init.body.body, type: init.body.contentType };
    return { body: init.body === undefined ? null : init.body, type: null };
  }
  function fetch(input, init) {
    init = init || {};
    const url = String(input && input.href ? input.href : input);
    const headers = headersObject(init.headers);
    const body = requestBody(init);
    if (body.type && !Object.keys(headers).some(function (k) { return k.toLowerCase() === 'content-type'; })) headers['Content-Type'] = body.type;
    let query = '';
    if (init.query) {
      const params = init.query instanceof URLSearchParams ? init.query : new URLSearchParams(init.query);
      query = params.toString();
    }
    return host('net.fetch', [{
      url: query ? url + (url.indexOf('?') < 0 ? '?' : '&') + query : url,
      method: String(init.method || (body.body != null ? 'POST' : 'GET')).toUpperCase(),
      headers: headers, timeout: init.timeout || 0, redirect: init.redirect || 'follow',
      cookies: init.cookies !== false, userAgent: init.userAgent || null,
    }, body.body]).then(function (raw) { return new Response(raw); });
  }
  const cookies = freeze({
    list: function (domain) { return sync('cookies.list', domain == null ? null : String(domain)); },
    get: function (name, domain) {
      const found = sync('cookies.list', domain == null ? null : String(domain)).find(function (c) { return c.name === name; });
      return found ? found.value : null;
    },
    set: function (cookie) { sync('cookies.set', cookie); },
    remove: function (name, domain) { sync('cookies.remove', name == null ? null : String(name), domain == null ? null : String(domain)); },
    clear: function () { sync('cookies.remove', null, null); },
  });
  const net = freeze({
    fetch: fetch,
    cookies: cookies,
    multipart: function (fields) {
      const result = sync('multipart', fields || []);
      return freeze({ __codaMultipart: true, body: result.body, contentType: result.contentType });
    },
    upload: function (input, options) {
      options = options || {};
      return host('net.upload', [{
        url: String(input), file: String(options.file), method: String(options.method || 'POST').toUpperCase(),
        headers: headersObject(options.headers), offset: options.offset || 0, length: options.length == null ? -1 : options.length,
        timeout: options.timeout || 0, cookies: options.cookies !== false,
      }], options.onProgress).then(function (raw) { return new Response(raw); });
    },
  });
  globalThis.fetch = fetch;
  globalThis.Headers = Headers;

  // ---------- storage, secrets, files, ui, device, i18n ----------
  const storage = freeze({
    get: function (key, fallback) { const value = sync('storage.get', String(key)); return value === undefined ? (fallback === undefined ? null : fallback) : value; },
    set: function (key, value) { sync('storage.set', String(key), value === undefined ? null : JSON.stringify(value)); },
    remove: function (key) { sync('storage.set', String(key), null); },
    keys: function () { return sync('storage.keys'); },
  });
  const secrets = freeze({
    get: function (slot) { return sync('secrets.get', String(slot)); },
    set: function (slot, value) { sync('secrets.set', String(slot), value == null ? null : String(value)); },
    remove: function (slot) { sync('secrets.set', String(slot), null); },
    legacy: function (key) { return sync('secrets.legacy', String(key)); },
  });
  const files = freeze({
    pick: function (options) { return host('files.pick', [options || {}]); },
    describe: function (handle) { return host('files.describe', [String(handle)]); },
    read: function (handle, offset, length) { return host('files.read', [String(handle), offset || 0, length == null ? -1 : length]); },
  });
  const ui = freeze({
    openWebSession: function (options) { return host('ui.webSession', [options || {}]); },
    openPage: function (options) {
      return host('ui.openPage', [options || {}]).then(function (id) {
        return freeze({
          load: function () { return host('page.load', [id]); },
          evaluate: function (script, args) { return host('page.evaluate', [id, String(script), args === undefined ? {} : safeJSON(args)]); },
          runScript: function (path) { return host('page.runScript', [id, String(path)]); },
          cookies: function () { return host('page.cookies', [id]); },
          show: function (options) { return host('page.show', [id, options && options.title ? String(options.title) : null]); },
          hide: function () { return host('page.hide', [id]); },
          close: function () { return host('page.close', [id]).catch(function () {}); },
        });
      });
    },
    openExternal: function (url) { return host('ui.openExternal', [String(url)]); },
    toast: function (text) { sync('ui.toast', String(text)); },
  });
  const device = freeze(setup.device);
  const locales = setup.locales || {};
  // Most specific first: zh-Hans-CN, zh-Hans, zh, any other zh-*, then en.
  const tables = (function () {
    const parts = String(setup.language).split('-');
    const names = parts.map(function (_, i) { return parts.slice(0, parts.length - i).join('-'); });
    const related = Object.keys(locales).sort().filter(function (name) { return name.startsWith(parts[0] + '-'); });
    return names.concat(related, 'en').map(function (name) { return locales[name]; }).filter(Boolean);
  })();
  const i18n = freeze({
    language: function () { return setup.language; },
    text: function (key, values) {
      let text;
      for (const table of tables) if ((text = table[key]) !== undefined) break;
      if (text === undefined) text = String(key);
      if (values) text = text.replace(/\{(\w+)\}/g, function (all, name) { return values[name] === undefined ? all : String(values[name]); });
      return text;
    },
  });

  // ---------- coda.sources ----------
  const declared = setup.sources;
  const registered = new Map();
  function describeSource(def) {
    const capabilities = {};
    const caps = def.capabilities || {};
    for (const id of Object.keys(caps)) {
      const cap = caps[id];
      if (!cap || typeof cap !== 'object') continue;
      const members = [];
      const values = {};
      let proto = cap;
      const seen = new Set();
      while (proto && proto !== Object.prototype) {
        for (const name of Object.getOwnPropertyNames(proto)) {
          if (seen.has(name) || name === 'constructor') continue;
          seen.add(name);
          const value = cap[name];
          if (typeof value === 'function') members.push(name);
          else if (value !== undefined) values[name] = safeJSON(value);
        }
        proto = Object.getPrototypeOf(proto);
      }
      capabilities[id] = { members: members, values: values };
    }
    return {
      capabilities: capabilities,
      hasAvailability: typeof def.getAvailability === 'function',
      hasDescribeFailure: typeof def.describeFailure === 'function',
    };
  }
  const sources = freeze({
    error: function (code, message, details) { return new CodaSourceError(code, message, details); },
    register: function (def) {
      if (!def || typeof def !== 'object') throw new TypeError('register needs a source definition');
      const id = String(def.id);
      const manifest = declared[id];
      if (!manifest) throw new CodaSourceError('invalid-source', 'Source ' + id + ' is not declared in plugin.json');
      if (registered.has(id)) throw new CodaSourceError('invalid-source', 'Source ' + id + ' is already registered');
      const caps = def.capabilities || {};
      const ids = Object.keys(caps);
      if (!ids.length) throw new CodaSourceError('invalid-source', 'Source ' + id + ' has no capabilities');
      for (const cap of ids) {
        if (cap.indexOf('x.') === 0) continue;
        if (manifest.requires.indexOf(cap) < 0) throw new CodaSourceError('invalid-source', 'Capability ' + cap + ' is not listed in requires');
      }
      registered.set(id, def);
      N.sync('sources.register', [id, describeSource(def)]);
      return freeze({
        id: id,
        changed: function () { N.sync('sources.register', [id, describeSource(def)]); },
      });
    },
  });

  // ---------- host → plugin ----------
  function settleCall(id, promise) {
    Promise.resolve(promise).then(function (value) {
      let json;
      try { json = value === undefined ? 'null' : JSON.stringify(value); } catch (error) {
        N.settle(id, false, describeError(new CodaSourceError('script', 'Result is not JSON: ' + error.message)));
        return;
      }
      N.settle(id, true, json === undefined ? 'null' : json);
    }, function (error) { N.settle(id, false, describeError(error)); });
  }
  globalThis.__coda_invoke__ = function (id, sourceID, capability, member, argsJSON) {
    let result;
    try {
      const def = registered.get(sourceID);
      if (!def) throw new CodaSourceError('not-registered', 'Source ' + sourceID + ' is not registered');
      let target, fn;
      if (capability === '') {
        target = def; fn = def[member];
      } else {
        target = (def.capabilities || {})[capability];
        if (!target) throw new CodaSourceError('unsupported', 'Capability ' + capability + ' is not registered');
        fn = target[member];
      }
      if (typeof fn !== 'function') throw new CodaSourceError('unsupported', capability + '.' + member + ' is not a function');
      result = fn.apply(target, JSON.parse(argsJSON));
    } catch (error) {
      result = Promise.reject(error);
    }
    settleCall(id, result);
  };

  let dispose = null;
  globalThis.__coda_activate__ = function (id) {
    let result;
    try {
      const module = globalThis.__coda_module__ || {};
      const activate = (module.exports && (module.exports.activate || (module.exports.default && module.exports.default.activate)))
        || globalThis.activate;
      if (typeof activate !== 'function') throw new CodaSourceError('script', 'Plugin does not export activate(coda)');
      result = Promise.resolve(activate(coda)).then(function (value) {
        if (typeof value === 'function') dispose = value;
        return null;
      });
    } catch (error) {
      result = Promise.reject(error);
    }
    settleCall(id, result);
  };
  globalThis.__coda_deactivate__ = function () {
    if (typeof dispose === 'function') { try { dispose(); } catch (_) {} }
    dispose = null;
    timers.clear();
  };

  const coda = freeze({
    version: setup.hostVersion,
    plugin: freeze({ id: setup.pluginID, version: setup.pluginVersion }),
    sources: sources, net: net, crypto: crypto, codec: codec, decrypt: decrypt,
    storage: storage, secrets: secrets, files: files, ui: ui, device: device, i18n: i18n, log: log,
  });
  globalThis.module = { exports: {} };
  globalThis.exports = globalThis.module.exports;
  globalThis.__coda_module__ = globalThis.module;
})();
"""#
}
