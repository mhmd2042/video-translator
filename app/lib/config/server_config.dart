class ServerConfig {
  ServerConfig._();

  static const _prodUrl = 'https://videotranslate.app';

  static const String overrideUrl = String.fromEnvironment(
    'SERVER_URL',
    defaultValue: '',
  );

  static String get baseUrl {
    if (overrideUrl.isNotEmpty) return overrideUrl;
    return _prodUrl;
  }
}
