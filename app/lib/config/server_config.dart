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
  ///
  /// C7: no default server address. The user must enter the s8 server
  /// address (Tailscale IP, port 8001); the old hard-coded LAN default
  /// pointed at a port no server listens on and made the app believe a
  /// server was always configured.
  static const String overrideUrl = String.fromEnvironment(
    'SERVER_URL',
    defaultValue: '',
  );

  static String get storageKey => _storageKey;
}
