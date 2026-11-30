/// Compile-time server configuration.
///
/// The server address is resolved at runtime by [ApiService], which checks:
/// 1. Build-time override ([overrideUrl])
/// 2. Persisted user address (SharedPreferences)
/// 3. Future: mDNS/NSD local network discovery
/// 4. Future: QR code setup
/// 5. Future: cloud/public server endpoint
class ServerConfig {
  ServerConfig._();

  static const _storageKey = 'server_base_url';

  /// Build-time override via `-DSERVER_URL=...` flag.
  static const String overrideUrl = String.fromEnvironment(
    'SERVER_URL',
    defaultValue: 'http://192.168.1.15:8080',
  );

  static String get storageKey => _storageKey;
}
