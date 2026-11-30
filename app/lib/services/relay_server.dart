import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Small local HTTP server inside the app. The translation server forwards
/// requests here; this relay calls Google Translate over the phone's own
/// network (e.g. mobile LTE), which keeps working when the household's public
/// IP is rate-limited by translation providers.
///
/// C2: OFF by default (no auto-start from HomeScreen) and loopback-only.
/// It used to bind 0.0.0.0:8899 with no authentication and expose /debug,
/// so any device on the same Wi-Fi could use the phone as a free
/// translator and read translated text from the debug log.
class RelayServer {
  RelayServer._();

  static final RelayServer instance = RelayServer._();

  HttpServer? _server;
  bool _googleBlocked = false;
  DateTime _blockedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastGoogleMs = 0;
  static const _paceMs = 500;
  final List<String> _debugLog = [];
  static const _maxDebug = 300;

  // ---- translation cache (avoids re-translating repeated segments) ----
  final Map<String, _CacheEntry> _cache = {};
  static const _cacheTtl = Duration(hours: 24);
  static const _maxCache = 800;

  // ---- token bucket: caps how fast we hit Google even under load ----
  double _tokens = _bucketCapacity;
  DateTime _lastRefill = DateTime.now();
  static const _bucketCapacity = 8.0;
  static const _refillPerSec = 2.0;

  Future<void> _acquireToken() async {
    while (true) {
      final now = DateTime.now();
      final dt = now.difference(_lastRefill).inMilliseconds / 1000.0;
      _lastRefill = now;
      _tokens = (_tokens + dt * _refillPerSec).clamp(0, _bucketCapacity);
      if (_tokens >= 1) {
        _tokens -= 1;
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  void _cachePut(String key, String value) {
    if (_cache.length >= _maxCache) _cache.remove(_cache.keys.first);
    _cache[key] = _CacheEntry(value, DateTime.now().add(_cacheTtl));
  }

  String? _cacheGet(String key) {
    final e = _cache[key];
    if (e == null) return null;
    if (DateTime.now().isAfter(e.expiresAt)) {
      _cache.remove(key);
      return null;
    }
    return e.value;
  }

  void _log(String s) {
    final line = '${DateTime.now().toIso8601String().substring(11, 19)} $s';
    _debugLog.add(line);
    if (_debugLog.length > _maxDebug) _debugLog.removeAt(0);
    // ignore: avoid_print
    print(line);
  }

  int get port => _server?.port ?? 0;
  bool get isRunning => _server != null;

  Future<void> start() async {
    if (_server != null) return;
    // C2: loopback only - never expose the relay on the LAN/Wi-Fi.
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8899);
    _server!.listen(_handle, onError: (_) {});
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  /// All non-loopback IPv4 addresses the phone currently has.
  Future<List<String>> localIpv4s() async {
    final out = <String>{};
    try {
      final list = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      for (final ni in list) {
        for (final addr in ni.addresses) {
          final ip = addr.address;
          if (!ip.startsWith('127.') && !ip.startsWith('::')) out.add(ip);
        }
      }
    } catch (_) {}
    return out.toList();
  }

  void _handle(HttpRequest req) {
    final path = req.uri.path;
    if (req.method == 'POST' && path == '/translate') {
      _handleTranslate(req);
    } else if (req.method == 'GET' && path == '/ping') {
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ok': true, 'port': port}));
      req.response.close();
    } else {
      // C2: the old GET /debug route (which exposed translated text from
      // the in-memory log to anyone on the network) has been removed.
      // The log is still printed to the console via _log().
      req.response.statusCode = 404;
      req.response.write('not found');
      req.response.close();
    }
  }

  Future<void> _handleTranslate(HttpRequest req) async {
    http.Response res;
    try {
      final raw = await utf8.decoder.bind(req).join();
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final src = (body['src'] ?? 'auto').toString();
      final tgt = (body['tgt'] ?? 'ar').toString();
      final text = (body['text'] ?? '').toString();
      final key = '$src|$tgt|$text';
      final cached = _cacheGet(key);
      if (cached != null) {
        _log('cache HIT src=$src tgt=$tgt');
        res = http.Response(jsonEncode({'text': cached}), 200);
      } else {
        await _acquireToken();
        final translated = await _translate(text, src, tgt);
        _cachePut(key, translated);
        res = http.Response(jsonEncode({'text': translated}), 200);
      }
    } catch (e) {
      res = http.Response(jsonEncode({'error': '$e'}), 502);
    }
    try {
      req.response
        ..statusCode = res.statusCode
        ..headers.contentType = ContentType.json
        ..write(res.body);
      await req.response.close();
    } catch (_) {}
  }

  Future<String> _translate(String text, String src, String tgt) async {
    String? lastErr;
    try {
      return await _googleTranslate(text, src, tgt);
    } catch (e) {
      lastErr = '$e';
    }
    try {
      return await _deeplTranslate(text, src, tgt);
    } catch (e) {
      lastErr = '$lastErr; deepl: $e';
    }
    try {
      return await _bingTranslate(text, src, tgt);
    } catch (e) {
      lastErr = '$lastErr; bing: $e';
    }
    try {
      return await _myMemory(text, src, tgt);
    } catch (e) {
      throw HttpException('$lastErr; mymemory: $e');
    }
  }

  Future<String> _deeplTranslate(String text, String src, String tgt) async {
    final from = src == 'auto' ? 'EN' : src.toUpperCase();
    final ts = DateTime.now().millisecondsSinceEpoch;
    final body = {
      'jsonrpc': '2.0',
      'method': 'LMT_handle_jobs',
      'params': {
        'jobs': [
          {
            'kind': 'default',
            'sentences': [
              {'text': text, 'id': 0, 'prefix': ''},
            ],
            'raw_en_context_before': [],
            'raw_en_context_after': [],
            'preferred_num_beams': 1,
            'quality': 'fast',
          },
        ],
        'lang': {
          'user_preferred_langs': ['EN-US'],
          'source_lang_user_selected': from,
          'target_lang': tgt.toUpperCase(),
        },
        'priority': 1,
        'commonJobParams': {
          'wasSpoken': false,
          'transcribe_as': '',
          'regionalVariant': tgt.toUpperCase(),
        },
        'timestamp': ts,
      },
      'id': 1,
    };
    final res = await http
        .post(
          Uri.parse('https://www2.deepl.com/jsonrpc'),
          headers: {
            'Content-Type': 'application/json',
            'User-Agent': 'DeepL/17.1.2 Mozilla/5.0',
            'Origin': 'https://www.deepl.com',
            'Referer': 'https://www.deepl.com/',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 8));
    final sn = res.body
        .replaceAll('\n', ' ')
        .substring(0, res.body.length > 100 ? 100 : res.body.length);
    _log('deepl ${res.statusCode} $sn');
    if (res.statusCode != 200) {
      throw HttpException('deepl HTTP ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    if (data.containsKey('error')) {
      throw HttpException('deepl error ${data['error']}');
    }
    final trs = (data['result'] as Map)['translations'] as List;
    final out = ((trs[0] as Map)['beams'] as List)
        .map((b) => ((b as Map)['postprocessed_sentence'] ?? '').toString())
        .join()
        .trim();
    if (out.isEmpty) throw const HttpException('deepl empty');
    _log('deepl OK $out');
    return out;
  }

  static String? _bingToken;
  static DateTime _bingTokenAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<String> _bingTranslate(String text, String src, String tgt) async {
    final now = DateTime.now();
    if (_bingToken == null ||
        now.difference(_bingTokenAt) > const Duration(minutes: 9)) {
      var tres = await http
          .post(
            Uri.parse('https://edge.microsoft.com/translate/auth'),
            headers: const {'User-Agent': 'Mozilla/5.0'},
          )
          .timeout(const Duration(seconds: 8));
      if (tres.statusCode != 200) {
        tres = await http
            .get(
              Uri.parse('https://edge.microsoft.com/translate/auth'),
              headers: const {'User-Agent': 'Mozilla/5.0'},
            )
            .timeout(const Duration(seconds: 8));
      }
      final tsn = tres.body
          .replaceAll('\n', ' ')
          .substring(0, tres.body.length > 100 ? 100 : tres.body.length);
      _log('bing auth POST/GET ${tres.statusCode} body=$tsn');
      if (tres.statusCode != 200) {
        throw HttpException('bing auth HTTP ${tres.statusCode}');
      }
      _bingToken = tres.body.trim();
      _bingTokenAt = now;
    }
    final res = await http
        .post(
          Uri.parse(
            'https://api-edge.cognitive.microsofttranslator.com/translate?api-version=3.0&to=$tgt',
          ),
          headers: {
            'Authorization': 'Bearer $_bingToken',
            'Ocp-Apim-Subscription-Key': '$_bingToken',
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            'User-Agent': 'Mozilla/5.0',
          },
          body: jsonEncode([
            {'Text': text},
          ]),
        )
        .timeout(const Duration(seconds: 8));
    final sn = res.body
        .replaceAll('\n', ' ')
        .substring(0, res.body.length > 100 ? 100 : res.body.length);
    _log('bing translate ${res.statusCode} body=$sn');
    if (res.statusCode == 429) {
      await Future<void>.delayed(const Duration(seconds: 5));
      throw HttpException('bing HTTP 429');
    }
    if (res.statusCode != 200) {
      throw HttpException('bing HTTP ${res.statusCode}');
    }
    final data = jsonDecode(res.body) as List;
    if (data.isEmpty) throw const HttpException('bing empty reply');
    final tr = (data[0] as Map)['translations'] as List;
    if (tr.isEmpty) throw const HttpException('bing empty translations');
    final out = ((tr[0] as Map)['text'] as String?)?.trim() ?? '';
    if (out.isEmpty) throw const HttpException('bing empty text');
    if (src == 'auto') return out;
    return out;
  }

  Future<String> _myMemory(String text, String src, String tgt) async {
    final langpair = '${src == 'auto' ? 'en' : src}|$tgt';
    final chunks = _chunkText(text, 480);
    final out = <String>[];
    for (var i = 0; i < chunks.length; i++) {
      final q = Uri.encodeQueryComponent(chunks[i]);
      final res = await http
          .get(
            Uri.parse(
              'https://api.mymemory.translated.net/get?q=$q&langpair=$langpair',
            ),
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 14; Mobile) '
                  'AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/126.0.0.0 Mobile Safari/537.36',
              'Referer': 'https://translate.google.com/',
            },
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        _log(
          'mymemory ${res.statusCode} ${res.body.substring(0, res.body.length > 120 ? 120 : res.body.length)}',
        );
        throw HttpException('mymemory HTTP ${res.statusCode}');
      }
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final rd = data['responseData'] as Map<String, dynamic>?;
      final tr = rd?['translatedText']?.toString() ?? '';
      if (tr.toLowerCase().contains('mymemory warning')) {
        _log('mymemory quota-warning $tr');
        throw HttpException('mymemory quota');
      }
      out.add(tr.trim());
      if (i < chunks.length - 1) {
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
    }
    return out.join('\n');
  }

  List<String> _chunkText(String text, int maxLen) {
    final chunks = <String>[];
    var cur = '';
    for (final sentence in text.split(RegExp(r'(?<=[.!?؟])\s+'))) {
      if (cur.isNotEmpty && (cur.length + sentence.length + 1 > maxLen)) {
        chunks.add(cur.trim());
        cur = '';
      }
      if (sentence.length > maxLen) {
        var rest = sentence;
        while (rest.length > maxLen) {
          chunks.add(rest.substring(0, maxLen).trim());
          rest = rest.substring(maxLen);
        }
        cur = rest;
      } else {
        cur = cur.isEmpty ? sentence : '$cur $sentence';
      }
    }
    if (cur.trim().isNotEmpty) chunks.add(cur.trim());
    return chunks;
  }

  Future<String> _googleTranslate(String text, String src, String tgt) async {
    if (_googleBlocked && DateTime.now().isBefore(_blockedUntil)) {
      throw const HttpException('google-rate-limited');
    }
    final now = DateTime.now();
    final wait = _paceMs - (now.millisecondsSinceEpoch - _lastGoogleMs);
    if (wait > 0) {
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    _lastGoogleMs = DateTime.now().millisecondsSinceEpoch;

    const ua =
        'Mozilla/5.0 (Linux; Android 14; Mobile) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/126.0.0.0 Mobile Safari/537.36';
    final base = Uri.parse(
      'https://translate.googleapis.com/translate_a/single',
    );
    final postUrl = base.replace(
      queryParameters: {
        'client': 'gtx',
        'dt': 't',
        'sl': src,
        'tl': tgt,
        'q': text,
      },
    );

    var lastErr = 'unknown error';
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        for (final useGet in [true, false]) {
          http.Response res;
          if (useGet) {
            res = await http
                .get(
                  postUrl,
                  headers: {
                    'User-Agent': ua,
                    'Referer': 'https://translate.google.com/',
                    'Accept-Language': 'en-US,en;q=0.9',
                  },
                )
                .timeout(const Duration(seconds: 8));
          } else {
            res = await http
                .post(
                  base,
                  headers: {
                    'Content-Type': 'application/x-www-form-urlencoded',
                    'User-Agent': ua,
                    'Referer': 'https://translate.google.com/',
                    'Accept-Language': 'en-US,en;q=0.9',
                  },
                  body:
                      'client=gtx&dt=t&sl=$src&tl=$tgt&q=${Uri.encodeQueryComponent(text)}',
                )
                .timeout(const Duration(seconds: 8));
          }
          final loc = res.headers['location'] ?? '';
          final snippet = res.body
              .replaceAll('\n', ' ')
              .substring(0, res.body.length > 120 ? 120 : res.body.length);
          _log(
            'google ${useGet ? 'GET' : 'POST'} ${res.statusCode} loc=${loc.isNotEmpty ? loc.substring(0, loc.length > 80 ? 80 : loc.length) : ''} body=$snippet',
          );
          if (res.statusCode == 429) {
            _googleBlocked = true;
            _blockedUntil = DateTime.now().add(const Duration(minutes: 5));
            lastErr = 'HTTP 429';
            // exponential backoff per attempt (1s, 2s, 4s) then provider cool-down
            await Future<void>.delayed(Duration(seconds: 1 << attempt));
            continue;
          }
          if (res.statusCode != 200) {
            throw HttpException('HTTP ${res.statusCode}');
          }
          final data = jsonDecode(res.body) as List;
          final segs = data[0] as List;
          final sb = StringBuffer();
          for (final s in segs) {
            if (s is List && s.isNotEmpty && s[0] != null) {
              sb.write(s[0].toString());
            }
          }
          final out = sb.toString().trim();
          if (out.isNotEmpty) {
            _googleBlocked = false;
            _log('google OK $out');
            return out;
          }
          lastErr = 'empty translation';
        }
      } on HttpException catch (e) {
        if (e.message == 'HTTP 429') continue;
        lastErr = e.message;
      } on IOException catch (e) {
        lastErr = e.toString();
        _log('google io $lastErr');
        await Future<void>.delayed(Duration(milliseconds: 1500));
      }
    }
    throw HttpException('google failed: $lastErr');
  }
}

class _CacheEntry {
  _CacheEntry(this.value, this.expiresAt);

  final String value;
  final DateTime expiresAt;
}
