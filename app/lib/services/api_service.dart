import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/video_job.dart';

class ApiService {
  ApiService({String? baseUrl}) : baseUrl = baseUrl ?? _defaultBase();

  String baseUrl;

  static const _storageKey = 'server_base_url';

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

  WebSocketChannel? _channel;
  final _listeners = <void Function(List<VideoJob>)>[];

  String get wsUrl =>
      '${baseUrl.replaceFirst('http://', 'ws://').replaceFirst('https://', 'wss://')}/ws';

  Future<Map<String, String>> fetchLanguages() async {
    final res = await http.get(Uri.parse('$baseUrl/languages'));
    if (res.statusCode != 200) throw Exception('Failed to load languages');
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    return decoded.map((k, v) => MapEntry(k, v.toString()));
  }

  Future<List<VideoJob>> fetchJobs() async {
    final res = await http.get(Uri.parse('$baseUrl/jobs'));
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

    final streamed = await req.send();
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
    final res = await http.get(Uri.parse(url));
    if (res.statusCode != 200) throw Exception('Download failed');
    return res.bodyBytes;
  }

  /// Translates a batch of subtitle segments on the server (parallel).
  Future<Map<int, String>> translateBatch({
    required List<Map<String, dynamic>> segments,
    required String sourceLang,
    required String targetLang,
  }) async {
    final res = await http.post(
      Uri.parse('$baseUrl/translate-batch'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'source_lang': sourceLang,
        'target_lang': targetLang,
        'segments': segments,
      }),
    );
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

  /// Burns an SRT into a video on the server (VAAPI) and returns the output URL.
  Future<String> burnVideo({
    required File video,
    required String srtText,
    required String targetLang,
  }) async {
    final uri = Uri.parse('$baseUrl/burn');
    final req = http.MultipartRequest('POST', uri)
      ..fields['target_lang'] = targetLang
      ..fields['srt'] = srtText;
    req.files.add(await http.MultipartFile.fromPath(
      'files',
      video.path,
      filename: video.uri.pathSegments.last,
    ));
    final streamed = await req.send();
    final res = await http.Response.fromStream(streamed);
    if (res.statusCode != 200) {
      throw Exception('Burn failed: ${res.statusCode}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return body['url'] as String;
  }

  /// Requests the server to cancel an active job.
  Future<void> cancelJob(String jobId) async {
    final res = await http.post(Uri.parse('$baseUrl/jobs/$jobId/cancel'));
    if (res.statusCode != 200) throw Exception('Cancel failed');
  }

  /// Deletes a job and its files on the server.
  Future<void> deleteJob(String jobId) async {
    final res = await http.delete(Uri.parse('$baseUrl/jobs/$jobId'));
    if (res.statusCode != 200) throw Exception('Delete failed');
  }

  /// Connects to the WebSocket for live progress updates.
  void connect({required void Function(List<VideoJob>) onUpdate}) {
    _listeners.add(onUpdate);
    if (_channel != null) return;

    _channel = WebSocketChannel.connect(Uri.parse(wsUrl));
    _channel!.stream.listen(
      (data) {
        final msg = jsonDecode(data as String) as Map<String, dynamic>;
        if (msg['type'] == 'snapshot') {
          final jobs = (msg['jobs'] as List)
              .map((j) => VideoJob.fromJson(j as Map<String, dynamic>))
              .toList();
          for (final l in _listeners) {
            l(jobs);
          }
        } else if (msg['type'] == 'job_update') {
          final job = VideoJob.fromJson(msg['job'] as Map<String, dynamic>);
          for (final l in _listeners) {
            l([job]);
          }
        }
      },
      onDone: () => _channel = null,
      onError: (_) => _channel = null,
    );
  }

  void disconnect() {
    _listeners.clear();
    _channel?.sink.close();
    _channel = null;
  }
}
