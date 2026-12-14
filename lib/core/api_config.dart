import 'package:shared_preferences/shared_preferences.dart';

class ApiConfig {
  static const _storageKey = 'configured_api_url';
  // static const _localTestUrl = 'http://192.168.1.16/horaexactaapp/web/api';
  static final _serverPattern = RegExp(
    r'^https://controldeasistenciastec\.com/[a-zA-Z0-9_-]+/web/api$',
  );
  static String? _baseUrl;

  static String get baseUrl =>
      _baseUrl ?? (throw StateError('Escanea el QR de configuración.'));

  static String get siteName => siteNameForUrl(baseUrl);

  static String siteNameForUrl(String url) {
    // if (url == _localTestUrl) return 'Prueba local';
    final site = Uri.parse(url).pathSegments.first;
    return site == 'cdvictoria' ? 'Ciudad Victoria' : site;
  }

  static String? parseServerUrl(String? value) {
    final url = value?.trim();
    if (url == null) return null;
    final base = url.endsWith('/') ? url.substring(0, url.length - 1) : url;
    // return base == _localTestUrl || _serverPattern.hasMatch(base) ? base : null;
    return _serverPattern.hasMatch(base) ? base : null;
  }

  static bool restore(SharedPreferences preferences) {
    final saved = preferences.get(_storageKey);
    _baseUrl = parseServerUrl(saved is String ? saved : null);
    return _baseUrl != null;
  }

  static Future<bool> save(SharedPreferences preferences, String value) async {
    final url = parseServerUrl(value);
    if (url == null || !await preferences.setString(_storageKey, url)) {
      return false;
    }
    _baseUrl = url;
    return true;
  }

  static Uri endpoint(String path) => Uri.parse('$baseUrl/$path');
}
