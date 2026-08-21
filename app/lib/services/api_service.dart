import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/video_job.dart';
import '../models/doc_job.dart';

class ApiService {
  ApiService({String? baseUrl}) : baseUrl = baseUrl ?? _defaultBase();

  String baseUrl;

  static const _storageKey = 'server_base_url';
  static const authToken = '736008665mhmd';

  static const authHeaders = {'X-Auth-Token': authToken};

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

  static String _defaultBase() {
    if (Platform.isAndroid) return 'http://10.0.2.2:8001';
    return 'http://localhost:8001';
  }

  /// Loads a previously saved server address, otherwise falls back to defaults.
  static Future<String> loadBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_storageKey);
    if (saved != null && saved.isNotEmpty) return saved;
    return _defaultBase();
  }

  static Future<void> saveBaseUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, url);
  }

  Timer? _pollTimer;
  HttpClient? _sseClient;
  HttpClientRequest? _sseRequest;
  final _listeners = <void Function(List<VideoJob>)>[];
  final _docListeners = <void Function(List<DocJob>)>[];
  static const _pollInterval = Duration(seconds: 2);
  static const _sseRetry = Duration(seconds: 3);

  Future<Map<String, String>> fetchLanguages() async {
    final res = await http
        .get(Uri.parse('$baseUrl/languages'))
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) throw Exception('Failed to load languages');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    return decoded.map((k, v) => MapEntry(k, v.toString()));
  }

  Future<List<VideoJob>> fetchJobs() async {
    final res = await http
        .get(Uri.parse('$baseUrl/jobs'), headers: authHeaders)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) throw Exception('Failed to load jobs');
    final list = jsonDecode(res.body) as List;
    return list
        .map((j) => VideoJob.fromJson(j as Map<String, dynamic>))
        .toList();
  }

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
      req.files.add(await http.MultipartFile.fromPath(
        'files',
        f.path,
        filename: f.uri.pathSegments.last,
      ));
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

  Future<Uint8List> downloadVideo(String url) async {
    final res =
        await http.get(Uri.parse(url)).timeout(const Duration(seconds: 120));
    if (res.statusCode != 200) throw Exception('Download failed');
    return res.bodyBytes;
  }

  /// Translates a batch of subtitle segments on the server (parallel).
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

  /// Starts an async burn of an SRT into a video. Returns once the server has
  /// accepted the job; the caller polls `/jobs` for completion.
  Future<void> startBurn({
    required String jobId,
    required File video,
    required String srtText,
    required String targetLang,
    required String sourceLang,
  }) async {
    final uri = Uri.parse('$baseUrl/burn');
    final req = http.MultipartRequest('POST', uri)
      ..headers.addAll(authHeaders)
      ..fields['job_id'] = jobId
      ..fields['target_lang'] = targetLang
      ..fields['source_lang'] = sourceLang
      ..fields['srt'] = srtText;
    req.files.add(await http.MultipartFile.fromPath(
      'files',
      video.path,
      filename: video.uri.pathSegments.last,
    ));
    final streamed = await req.send().timeout(const Duration(seconds: 300));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Burn failed: ${res.statusCode}');
    }
  }

  /// Requests the server to cancel an active job.
  Future<void> cancelJob(String jobId) async {
    final res = await http
        .post(Uri.parse('$baseUrl/jobs/$jobId/cancel'), headers: authHeaders)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Cancel failed');
  }

  /// Deletes a job and its files on the server.
  Future<void> deleteJob(String jobId) async {
    final res = await http
        .delete(Uri.parse('$baseUrl/jobs/$jobId'), headers: authHeaders)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Delete failed');
  }

  Future<List<DocJob>> fetchDocJobs() async {
    final res = await http
        .get(Uri.parse('$baseUrl/doc-jobs'), headers: authHeaders)
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) throw Exception('Failed to load doc jobs');
    final list = jsonDecode(res.body) as List;
    return list
        .map((j) => DocJob.fromJson(j as Map<String, dynamic>))
        .toList();
  }

  /// Submits novels (txt/epub) for on-device translation.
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

  /// Submits manga pages (images and/or zip) for on-device translation.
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
      req.files.add(await http.MultipartFile.fromPath(
        'files',
        f.path,
        filename: f.uri.pathSegments.last,
      ));
    }
    final streamed = await req.send().timeout(const Duration(seconds: 300));
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Submission failed: ${res.statusCode}');
    }
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// Removes a doc job and its files on the server.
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

  /// Tells the server where this phone's translation relay lives.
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

  /// Asks the server for the currently registered relay (diagnostics).
  Future<Map<String, dynamic>> fetchRelay() async {
    final res = await http
        .get(Uri.parse('$baseUrl/relay'))
        .timeout(const Duration(seconds: 5));
    if (res.statusCode != 200) throw Exception('Failed to load relay info');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// Starts SSE connection for live job updates (falls back to polling).
  void connect({required void Function(List<VideoJob>) onUpdate}) {
    _listeners.add(onUpdate);
    _connectSse();
  }

  /// Starts SSE connection for live doc job updates.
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
        _sseRequest!.headers.set('X-Auth-Token', authToken);
        _sseRequest!.headers.set('Accept', 'text/event-stream');
        final response = await _sseRequest!.close();
        await for (final chunk in response.transform(utf8.decoder)) {
          _parseSseChunk(chunk);
        }
      } catch (_) {
        await Future<void>.delayed(_sseRetry);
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
          final job = VideoJob.fromJson(jsonDecode(eventData) as Map<String, dynamic>);
          for (final l in _listeners) {
            l([job]);
          }
        } catch (_) {}
      }
      if (eventType == 'doc-update' && eventData.isNotEmpty) {
        try {
          final job = DocJob.fromJson(jsonDecode(eventData) as Map<String, dynamic>);
          for (final l in _docListeners) {
            l([job]);
          }
        } catch (_) {}
      }
    }
  }

  /// Fallback polling when SSE is unavailable.
  void connectPoll({required void Function(List<VideoJob>) onUpdate}) {
    _listeners.add(onUpdate);
    if (_pollTimer != null) return;
    _poll();
    _pollTimer = Timer.periodic(_pollInterval, (_) => _poll());
  }

  Future<void> _poll() async {
    try {
      final jobs = await fetchJobs();
      if (_listeners.isNotEmpty) {
        for (final l in _listeners) {
          l(jobs);
        }
      }
    } catch (_) {
      // server unreachable: keep polling, next tick may succeed
    }
  }

  void disconnect() {
    _listeners.clear();
    _docListeners.clear();
    _pollTimer?.cancel();
    _pollTimer = null;
    _sseClient?.close();
    _sseClient = null;
  }
}
