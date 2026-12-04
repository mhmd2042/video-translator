import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../config/server_config.dart';
import '../models/video_job.dart';
import '../models/doc_job.dart';
import '../services/subtitle_style.dart';

enum ConnectionStatus { connected, connecting, offline, error }

/// Item 6: one timed on-screen-text line read by the server's Tesseract.
class OcrLine {
  final int startMs;
  final int endMs;
  final String text;

  const OcrLine({
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  factory OcrLine.fromJson(Map<String, dynamic> json) => OcrLine(
    startMs: (json['start_ms'] as num?)?.toInt() ?? 0,
    endMs: (json['end_ms'] as num?)?.toInt() ?? 0,
    text: json['text'] as String? ?? '',
  );
}

class ApiService {
  ApiService({String? baseUrl}) : baseUrl = baseUrl ?? '';

  String baseUrl;
  ConnectionStatus _connectionStatus = ConnectionStatus.connecting;
  final _connectionController = StreamController<ConnectionStatus>.broadcast();

  ConnectionStatus get connectionStatus => _connectionStatus;
  Stream<ConnectionStatus> get connectionStream => _connectionController.stream;

  Timer? _healthTimer;
  static const _healthInterval = Duration(seconds: 10);

  static const _storageKey = 'server_base_url';
  static const _tokenStorageKey = 'auth_token';
  static const _discoveryStorageKey = 'server_discovery_url';
  String? _authToken;
  static const _secureStorage = FlutterSecureStorage();

  /// The shared access token, loaded from SharedPreferences at init.
  /// Configured by the operator through the server dialog; never compiled
  /// into the binary. Requests merely omit the header when unset (the
  /// server then returns 401 until a token is provided).
  Map<String, String> get authHeaders =>
      _authToken == null ? const {} : {'X-Auth-Token': _authToken!};

  /// The currently configured access token (or null if none set yet).
  String? get configuredAuthToken => _authToken;

  /// Persists the access token in encrypted storage
  /// (flutter_secure_storage) and applies it to subsequent requests.
  /// Any legacy plain-text copy in SharedPreferences is removed.
  /// The token is never compiled into the binary and never sent in a
  /// URL — header only.
  Future<void> setAuthToken(String token) async {
    final t = token.trim();
    _authToken = t.isEmpty ? null : t;
    if (_authToken == null) {
      await _secureStorage.delete(key: _tokenStorageKey);
    } else {
      await _secureStorage.write(key: _tokenStorageKey, value: _authToken!);
    }
    // Drop the legacy plain-text copy, if any.
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenStorageKey);
  }

  static const fallbackLanguages = <String, String>{
    'auto': 'تلقائي (كشف تلقائي)',
    'ar': 'العربية',
    'en': 'English',
    'fr': 'Français',
    'es': 'Español',
    'de': 'Deutsch',
    'pt': 'Português',
    'ru': 'Русский',
    'tr': 'Türkçe',
    'hi': 'हिन्दी',
    'ur': 'اردو',
    'fa': 'فارسی',
    'id': 'Bahasa Indonesia',
  };

  Future<void>? _initFuture;

  /// Initializes the service exactly once: loads saved URL from
  /// SharedPreferences, performs a health check, and starts periodic
  /// health polling. Safe to call any number of times.
  Future<void> init() => _initFuture ??= _initialize();

  /// Completes when initialization has finished. Idempotent — always
  /// resolves to the same in-flight/completed initialization.
  Future<void> ensureInitialized() => init();

  Future<void> _initialize() async {
    final saved = await loadBaseUrl();
    baseUrl = saved;
    // Token lives in encrypted storage; migrate a legacy plain-text
    // copy from SharedPreferences once, then delete it there.
    _authToken = await _secureStorage.read(key: _tokenStorageKey);
    if (_authToken == null) {
      final prefs = await SharedPreferences.getInstance();
      final legacy = prefs.getString(_tokenStorageKey);
      if (legacy != null && legacy.isNotEmpty) {
        _authToken = legacy;
        await _secureStorage.write(key: _tokenStorageKey, value: legacy);
        await prefs.remove(_tokenStorageKey);
      }
    }
    if (saved.isNotEmpty) {
      final ok = await checkHealth();
      if (!ok) {
        // Stale/unreachable stored address: attempt automatic discovery of
        // the current endpoint before the UI settles on its first screen.
        await autoDiscover();
      }
      _startHealthPoll();
    } else {
      _emitConnection(ConnectionStatus.offline);
    }
  }

  void _startHealthPoll() {
    _healthTimer?.cancel();
    _healthTimer = Timer.periodic(_healthInterval, (_) => checkHealth());
  }

  void startHealthPoll() => _startHealthPoll();

  /// Whether a server address has been previously saved by the user.
  static Future<bool> hasConfiguredServer() async {
    if (ServerConfig.overrideUrl.isNotEmpty) return true;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_storageKey);
    return saved != null && saved.isNotEmpty;
  }

  static Future<String> loadBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_storageKey);
    if (saved != null && saved.isNotEmpty) return saved;
    if (ServerConfig.overrideUrl.isNotEmpty) return ServerConfig.overrideUrl;
    return '';
  }

  static Future<void> saveBaseUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, url);
  }

  /// The "anchor" address the operator entered during setup / manual link.
  /// A stable way to reach the S8 (for example its LAN address); consulted
  /// by [autoDiscover] to learn the CURRENT public tunnel URL when the
  /// stored operational address has gone stale. Never contains a token,
  /// never a hardcoded value — it is whatever the user configured.
  static Future<String> loadDiscoveryUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_discoveryStorageKey) ?? '';
  }

  static Future<void> saveDiscoveryUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_discoveryStorageKey, url);
  }

  /// Records the operator-entered server address as the discovery anchor.
  /// Called from the setup screen / server dialog whenever the user manually
  /// configures a server. Automatic discovery never overwrites this value.
  Future<void> setDiscoveryAnchor(String url) async {
    final u = url.trim().replaceAll(RegExp(r'/$'), '');
    if (u.isEmpty) return;
    await saveDiscoveryUrl(u);
  }

  /// Tests whether [url] is a reachable server (quick health check).
  /// Does NOT change [baseUrl] — caller must do that explicitly.
  static Future<bool> testServerUrl(String url) async {
    try {
      final res = await http
          .get(Uri.parse('$url/health'))
          .timeout(const Duration(seconds: 5));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Performs a real health check against [baseUrl].
  /// Returns true if server responds with status OK.
  /// Emits status changes on [connectionStream].
  Future<bool> checkHealth() async {
    _connectionStatus = ConnectionStatus.connecting;
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        _emitConnection(ConnectionStatus.connected);
        return true;
      }
      _emitConnection(ConnectionStatus.error);
      unawaited(_maybeRecover());
      return false;
    } on SocketException {
      _emitConnection(ConnectionStatus.offline);
      unawaited(_maybeRecover());
      return false;
    } on TimeoutException {
      _emitConnection(ConnectionStatus.offline);
      unawaited(_maybeRecover());
      return false;
    } catch (_) {
      _emitConnection(ConnectionStatus.error);
      unawaited(_maybeRecover());
      return false;
    }
  }

  void _emitConnection(ConnectionStatus status) {
    if (_connectionStatus == status) return;
    _connectionStatus = status;
    if (!_connectionController.isClosed) {
      _connectionController.add(status);
    }
  }

  bool _discoverRunning = false;
  DateTime _lastDiscoveryAttempt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _discoveryCooldown = Duration(seconds: 20);

  /// Automatically recovers the current operational server URL without any
  /// user interaction, reusing the existing S8 infrastructure only:
  ///   1. `GET {anchor}/tunnel-url` — the live public Quick Tunnel URL that
  ///      tunnel_watchdog.sh records in tunnel_url.txt (the server's single
  ///      source of truth for the tunnel).
  ///   2. `GET http://{host}:8002/status` — the token-gated control server,
  ///      tried only for non-tunnel anchors that expose port 8002 on the LAN.
  /// Authentication stays header-only ([authHeaders]); nothing ever travels
  /// in a URL and no hardcoded address is used — [baseUrl] and the saved
  /// discovery anchor are the only candidates. Rate-limited by
  /// [_discoveryCooldown] to avoid hammering a down server.
  /// Returns true when a healthy, different URL was adopted.
   Future<bool> autoDiscover() async {
     if (_discoverRunning) return false;
     final now = DateTime.now();
     if (now.difference(_lastDiscoveryAttempt) < _discoveryCooldown) return false;
     _lastDiscoveryAttempt = now;
     _discoverRunning = true;
     try {
       return false; // Disabled: S8 relay/tunnel endpoints not used in Docker
     } finally {
       _discoverRunning = false;
     }
   }

   Future<bool> _recoverFromAnchor(String anchor) async {
     return false; // Disabled: S8 relay/tunnel endpoints not used in Docker
   }

  bool _isUsableTunnel(String url) {
    if (url.isEmpty || url == baseUrl) return false;
    final u = Uri.tryParse(url);
    return u != null &&
        (u.scheme == 'https' || u.scheme == 'http') &&
        u.host.isNotEmpty;
  }

  Future<bool> _probeHealth(String url) async {
    try {
      final res = await http
          .get(Uri.parse('$url/health'), headers: authHeaders)
          .timeout(const Duration(seconds: 6));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Adopts [url] as the operational address and persists it WITHOUT tearing
  /// down live listeners/timers (unlike [reconnect]); SSE and polling keep
  /// running and naturally move to the new address on their existing cadence.
  Future<void> _switchUrl(String url) async {
    await saveBaseUrl(url);
    baseUrl = url;
    await checkHealth();
  }

  Future<void> _maybeRecover() async {
    if (baseUrl.isEmpty) return;
    try {
      await autoDiscover();
    } catch (_) {}
  }

  Timer? _pollTimer;
  HttpClient? _sseClient;
  HttpClientRequest? _sseRequest;
  final _listeners = <void Function(List<VideoJob>)>[];
  final _docListeners = <void Function(List<DocJob>)>[];
  static const _pollInterval = Duration(seconds: 3);
  // SSE reconnect backoff: starts at 3 s and doubles to a 30 s cap.
  // The old code only delayed inside `catch`, so an HTTP error status
  // (401/429) — which does NOT throw — reconnected with zero delay and
  // hammered the server with thousands of GET /events.
  int _sseBackoffSeconds = 3;
  // True while the SSE stream is open; /jobs polling is skipped then
  // because SSE already pushes job updates live.
  bool _sseConnected = false;
  // Polling pauses until this instant after the server answers 429.
  DateTime? _pollPausedUntil;

  Future<Map<String, String>> fetchLanguages() async {
    await ensureInitialized();
    final res = await http
        .get(Uri.parse('$baseUrl/languages'), headers: authHeaders)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode != 200) throw Exception('Failed to load languages');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    return decoded.map((k, v) => MapEntry(k, v.toString()));
  }

  Future<List<VideoJob>> fetchJobs() async {
    await ensureInitialized();
    final res = await http
        .get(Uri.parse('$baseUrl/jobs'), headers: authHeaders)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode != 200) {
      throw Exception('Failed to load jobs: ${res.statusCode}');
    }
    final list = jsonDecode(res.body) as List;
    return list
        .map((j) => VideoJob.fromJson(j as Map<String, dynamic>))
        .toList();
  }

  // C3: uploadVideos is DISABLED. The s8 server's POST /upload now
  // answers 501 (not implemented) instead of a false-success empty
  // jobs list, and the working flow is on-device transcription, then
  // translate-batch, then burn. The old implementation is kept below,
  // commented out, for reference if a real upload pipeline is built.
  /*
  Future<List<VideoJob>> uploadVideos({
    required List<File> files,
    required String sourceLang,
    required String targetLang,
    required String quality,
  }) async {
    final uri = Uri.parse('$baseUrl/upload');
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(authHeaders)
      ..fields['source_lang'] = sourceLang
      ..fields['target_lang'] = targetLang
      ..fields['quality'] = quality;
    for (final f in files) {
      req.files.add(
        await http.MultipartFile.fromPath(
          'files',
          f.path,
          filename: f.uri.pathSegments.last,
        ),
      );
    }
    final streamed = await req.send().timeout(const Duration(seconds: 300));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Upload failed: ${res.statusCode}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final list = body['jobs'] as List;
    return list
        .map((j) => VideoJob.fromJson(j as Map<String, dynamic>))
        .toList();
  }
  */

  Future<Uint8List> downloadVideo(String url) async {
    final res = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 120));
    if (res.statusCode != 200) throw Exception('Download failed');
    return res.bodyBytes;
  }

  Future<Map<int, String>> translateBatch({
    required List<Map<String, dynamic>> segments,
    required String sourceLang,
    required String targetLang,
  }) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/translate-batch'),
          headers: {'Content-Type': 'application/json', ...authHeaders},
          body: jsonEncode({
            'source_lang': sourceLang,
            'target_lang': targetLang,
            'segments': segments,
          }),
        )
        .timeout(const Duration(seconds: 120));
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode == 429) {
      final retry = res.headers['retry-after'];
      throw Exception(
        'Translation failed: 429${retry != null ? ' (retry after ${retry}s)' : ''}',
      );
    }
    if (res.statusCode != 200) {
      throw Exception('Translation failed: ${res.statusCode}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final list = (body['translations'] as List).cast<Map<String, dynamic>>();
    final result = <int, String>{};
    for (final t in list) {
      final id = (t['id'] as num?)?.toInt() ?? -1;
      result[id] = t['text'] as String? ?? '';
    }
    return result;
  }

  /// Item 3: translate the same segments into several languages in one
  /// request (POST /translate-batch with `target_langs`). One transcription
  /// serves every language — no re-transcription. Returns
  /// {lang: {segmentId: text}}. Timeout scales with the language count
  /// (120 s per language) because the server translates sequentially.
  Future<Map<String, Map<int, String>>> translateBatchMulti({
    required List<Map<String, dynamic>> segments,
    required String sourceLang,
    required List<String> targetLangs,
  }) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/translate-batch'),
          headers: {'Content-Type': 'application/json', ...authHeaders},
          body: jsonEncode({
            'source_lang': sourceLang,
            'target_langs': targetLangs,
            'segments': segments,
          }),
        )
        .timeout(Duration(seconds: 120 * targetLangs.length));
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode == 429) {
      final retry = res.headers['retry-after'];
      throw Exception(
        'Translation failed: 429${retry != null ? ' (retry after ${retry}s)' : ''}',
      );
    }
    if (res.statusCode != 200) {
      throw Exception('Translation failed: ${res.statusCode}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final byLang = body['translations_by_lang'] as Map<String, dynamic>? ?? {};
    final result = <String, Map<int, String>>{};
    for (final entry in byLang.entries) {
      final list = (entry.value as List).cast<Map<String, dynamic>>();
      final map = <int, String>{};
      for (final t in list) {
        final id = (t['id'] as num?)?.toInt() ?? -1;
        map[id] = t['text'] as String? ?? '';
      }
      result[entry.key] = map;
    }
    return result;
  }

  /// Item 6: read burned-in on-screen text (captions / titles) with the
  /// server's Tesseract. [langs] is a tesseract list like 'eng+ara'.
  /// Returns timed OCR lines. Timeout is 10 minutes: on the S8 a frame
  /// costs ~1-4 s of CPU, so a long video is slow by nature.
  Future<List<OcrLine>> videoOcr({
    required File video,
    required String langs,
    double intervalSec = 3,
    int maxFrames = 120,
  }) async {
    final uri = Uri.parse('$baseUrl/video-ocr');
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(authHeaders)
      ..fields['interval_sec'] = intervalSec.toString()
      ..fields['langs'] = langs
      ..fields['max_frames'] = maxFrames.toString();
    req.files.add(
      await http.MultipartFile.fromPath(
        'video',
        video.path,
        filename: video.uri.pathSegments.last,
      ),
    );
    final streamed = await req.send().timeout(const Duration(seconds: 600));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode != 200) {
      throw Exception('Video OCR failed: ${res.statusCode} ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final list = (body['segments'] as List? ?? [])
        .cast<Map<String, dynamic>>();
    return list.map(OcrLine.fromJson).toList();
  }

  /// Starts a burn. [subtitleStyle] (when set) is sent as the
  /// `subtitle_style` field so the server applies the user's font size /
  /// colour / outline / background / position via ffmpeg `force_style`.
  /// Omitted (null) keeps the server's per-language default style.
  Future<void> startBurn({
    required String jobId,
    required File video,
    required String srtText,
    required String targetLang,
    required String sourceLang,
    SubtitleStyle? subtitleStyle,
  }) async {
    final uri = Uri.parse('$baseUrl/burn');
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(authHeaders)
      ..fields['job_id'] = jobId
      ..fields['target_lang'] = targetLang
      ..fields['source_lang'] = sourceLang
      ..fields['srt'] = srtText;
    if (subtitleStyle != null) {
      req.fields['subtitle_style'] = jsonEncode(subtitleStyle.toJson());
    }
    req.files.add(
      await http.MultipartFile.fromPath(
        'files',
        video.path,
        filename: video.uri.pathSegments.last,
      ),
    );
    final streamed = await req.send().timeout(const Duration(seconds: 300));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Burn failed: ${res.statusCode}');
    }
  }

  Future<void> cancelJob(String jobId) async {
    final res = await http
        .post(Uri.parse('$baseUrl/jobs/$jobId/cancel'), headers: authHeaders)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Cancel failed');
  }

  Future<void> deleteJob(String jobId) async {
    final res = await http
        .delete(Uri.parse('$baseUrl/jobs/$jobId'), headers: authHeaders)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Delete failed');
  }

  Future<List<DocJob>> fetchDocJobs() async {
    await ensureInitialized();
    final res = await http
        .get(Uri.parse('$baseUrl/doc-jobs'), headers: authHeaders)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) throw Exception('Failed to load doc jobs');
    final list = jsonDecode(res.body) as List;
    return list.map((j) => DocJob.fromJson(j as Map<String, dynamic>)).toList();
  }

  Future<Map<String, dynamic>> translateNovel({
    required List<File> files,
    required String sourceLang,
    required String targetLang,
  }) async {
    return _postDocFiles(
      path: '/translate-novel',
      files: files,
      sourceLang: sourceLang,
      targetLang: targetLang,
    );
  }

  Future<Map<String, dynamic>> translateManga({
    required List<File> files,
    required String sourceLang,
    required String targetLang,
  }) async {
    return _postDocFiles(
      path: '/translate-manga',
      files: files,
      sourceLang: sourceLang,
      targetLang: targetLang,
    );
  }

  Future<Map<String, dynamic>> _postDocFiles({
    required String path,
    required List<File> files,
    required String sourceLang,
    required String targetLang,
  }) async {
    final uri = Uri.parse('$baseUrl$path');
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(authHeaders)
      ..fields['source_lang'] = sourceLang
      ..fields['target_lang'] = targetLang;
    for (final f in files) {
      req.files.add(
        await http.MultipartFile.fromPath(
          'files',
          f.path,
          filename: f.uri.pathSegments.last,
        ),
      );
    }
    final streamed = await req.send().timeout(const Duration(seconds: 300));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Submission failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  Future<void> deleteDocJob(String id) async {
    final res = await http
        .post(
          Uri.parse('$baseUrl/doc-delete'),
          headers: {'Content-Type': 'application/json', ...authHeaders},
          body: jsonEncode({'id': id}),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Delete failed');
  }

  Future<void> registerRelay({
    required List<String> hosts,
    required int port,
  }) async {
    if (hosts.isEmpty) return;
    final res = await http
        .post(
          Uri.parse('$baseUrl/set-relay'),
          headers: {'Content-Type': 'application/json', ...authHeaders},
          body: jsonEncode({'hosts': hosts, 'port': port}),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      throw Exception('Relay register failed: ${res.statusCode}');
    }
  }

  Future<Map<String, dynamic>> fetchRelay() async {
    await ensureInitialized();
    final res = await http
        .get(Uri.parse('$baseUrl/relay'), headers: authHeaders)
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 401) {
      throw Exception(
        'غير مصرّح (401): تحقق من مفتاح الوصول في إعدادات الخادم',
      );
    }
    if (res.statusCode != 200) throw Exception('Failed to load relay info');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  void connect({required void Function(List<VideoJob>) onUpdate}) {
    _listeners.add(onUpdate);
    _connectSse();
  }

  void connectDoc({required void Function(List<DocJob>) onUpdate}) {
    _docListeners.add(onUpdate);
    _connectSse();
  }

  void _connectSse() {
    _sseClient?.close();
    _sseClient = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    _connectSseStream();
  }

  Future<void> _connectSseStream() async {
    while (_listeners.isNotEmpty || _docListeners.isNotEmpty) {
      try {
        final uri = Uri.parse('$baseUrl/events');
        _sseRequest = await _sseClient!.getUrl(uri);
        if (_authToken != null) {
          _sseRequest!.headers.set('X-Auth-Token', _authToken!);
        }
        _sseRequest!.headers.set('Accept', 'text/event-stream');
        final response = await _sseRequest!.close();
        if (response.statusCode != 200) {
          // HTTP error (401/429/...): the stream body ends immediately,
          // so without this branch the loop would spin with ZERO delay
          // and flood the server with GET /events. Back off instead.
          _sseConnected = false;
          await response.drain();
          await Future<void>.delayed(
            Duration(seconds: _sseBackoffSeconds),
          );
          _sseBackoffSeconds = (_sseBackoffSeconds * 2).clamp(3, 30);
          continue;
        }
        _sseConnected = true;
        _sseBackoffSeconds = 3;
        await for (final chunk in response.transform(utf8.decoder)) {
          _parseSseChunk(chunk);
        }
        // Stream ended without an error (server closed it): back off
        // before reconnecting instead of reconnecting immediately.
        _sseConnected = false;
        await Future<void>.delayed(Duration(seconds: _sseBackoffSeconds));
        _sseBackoffSeconds = (_sseBackoffSeconds * 2).clamp(3, 30);
      } catch (_) {
        _sseConnected = false;
        await Future<void>.delayed(Duration(seconds: _sseBackoffSeconds));
        _sseBackoffSeconds = (_sseBackoffSeconds * 2).clamp(3, 30);
      }
    }
  }

  final _sseBuffer = StringBuffer();

  void _parseSseChunk(String chunk) {
    _sseBuffer.write(chunk);
    final raw = _sseBuffer.toString();
    final events = raw.split('\n\n');
    _sseBuffer.clear();
    if (events.isNotEmpty) _sseBuffer.write(events.last);
    for (var i = 0; i < events.length - 1; i++) {
      final event = events[i];
      if (event.trim().isEmpty || event.startsWith(':')) continue;
      String eventType = 'message';
      String eventData = '';
      for (final line in event.split('\n')) {
        if (line.startsWith('event: ')) {
          eventType = line.substring(7);
        } else if (line.startsWith('data: ')) {
          eventData = line.substring(6);
        }
      }
      if (eventType == 'job-update' && eventData.isNotEmpty) {
        try {
          final job = VideoJob.fromJson(
            jsonDecode(eventData) as Map<String, dynamic>,
          );
          for (final l in _listeners) {
            l([job]);
          }
        } catch (_) {}
      }
      if (eventType == 'doc-update' && eventData.isNotEmpty) {
        try {
          final job = DocJob.fromJson(
            jsonDecode(eventData) as Map<String, dynamic>,
          );
          for (final l in _docListeners) {
            l([job]);
          }
        } catch (_) {}
      }
    }
  }

  void connectPoll({required void Function(List<VideoJob>) onUpdate}) {
    _listeners.add(onUpdate);
    if (_pollTimer != null) return;
    _poll();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _poll());
  }

  Future<void> _poll() async {
    // SSE already pushes job updates live; polling on top of it only
    // doubles the read traffic. Poll only as a fallback while SSE is down.
    if (_sseConnected) return;
    if (_pollPausedUntil != null &&
        DateTime.now().isBefore(_pollPausedUntil!)) {
      return;
    }
    try {
      final jobs = await fetchJobs();
      if (_listeners.isNotEmpty) {
        for (final l in _listeners) {
          l(jobs);
        }
      }
    } catch (e) {
      // A 429 means the server is throttling us: stop polling for a
      // while instead of hammering it on the next tick.
      if (e.toString().contains('429')) {
        _pollPausedUntil =
            DateTime.now().add(const Duration(seconds: 10));
      }
    }
  }

  void disconnect() {
    _listeners.clear();
    _docListeners.clear();
    _pollTimer?.cancel();
    _pollTimer = null;
    _healthTimer?.cancel();
    _healthTimer = null;
    _sseClient?.close();
    _sseClient = null;
  }

  /// Changes server URL, persists it, and reconnects.
  Future<void> reconnect(String newUrl) async {
    disconnect();
    await saveBaseUrl(newUrl);
    baseUrl = newUrl;
    await checkHealth();
    _startHealthPoll();
  }
}
