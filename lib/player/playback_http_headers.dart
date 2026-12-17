import './cdn_token_headers.dart';
import '../models/remote_config_bundle.dart';
import '../services/remote_config_service.dart';

const playbackChromeUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.6723.107 Mobile Safari/537.36';

String _pageUserAgent() {
  final ua = RemoteConfigService.playerConfig.gatewayPolicy.pageUserAgent.trim();
  return ua.isNotEmpty ? ua : playbackChromeUserAgent;
}

/// Configured gateway package header for third-party embed hosts.
String playbackAppPackageMarker() {
  final pkg = RemoteConfigService.playerConfig.gatewayPolicy.appPackageHeader.trim();
  if (pkg.isEmpty || pkg.toLowerCase().contains('eamax')) return 'com.washatv';
  return pkg;
}

final _iptvPortPath = RegExp(
  r'^https?://[^/]+:\d{2,5}/(live|stream|play|hls|iptv|channel|ch)/',
  caseSensitive: false,
);
final _iptvPortTriple = RegExp(
  r'^https?://[^/]+:\d{2,5}/[^/]+/[^/]+/[^/?#]+$',
  caseSensitive: false,
);
final _iptvHostPath = RegExp(
  r'^https?://[^/]+/(live|stream|play|hls|iptv|channel|ch)/[^/?#]+',
  caseSensitive: false,
);

/// True when the URL has a clear media extension, IPTV path, or stream hint.
bool hasMediaSignature(String rawUrl) {
  final u = rawUrl.trim();
  if (u.isEmpty) return false;
  final uri = Uri.tryParse(u);
  final path = (uri?.path ?? u).toLowerCase();
  if (path.endsWith('.m3u8') ||
      path.endsWith('.m3u') ||
      path.endsWith('.mpd') ||
      path.endsWith('.mp4') ||
      path.endsWith('.m4v') ||
      path.endsWith('.ts') ||
      path.endsWith('.mkv') ||
      path.endsWith('.webm') ||
      path.endsWith('.aac') ||
      path.endsWith('.mp3')) {
    return true;
  }
  final lower = u.toLowerCase();
  if (lower.contains('.m3u8') ||
      lower.contains('.mpd') ||
      lower.contains('format=m3u8') ||
      lower.contains('format=mp4') ||
      lower.contains('type=hls') ||
      lower.contains('type=dash')) {
    return true;
  }
  return _isLikelyIptvLiveUrl(u);
}

/// Direct HLS/DASH/file URLs and plain HTTP streams.
/// Browser page headers (`Origin`, `Sec-Fetch-Dest: document`) make these
/// servers answer 403. Token CDNs and `.php` gateways still need those headers.
bool isDirectMediaUrl(String rawUrl) {
  final u = rawUrl.trim();
  if (u.isEmpty) return false;
  if (u.toLowerCase().contains('.php')) return false;
  if (CdnTokenHeaders.isTokenizedCdnUrl(u)) return false;
  final uri = Uri.tryParse(u);
  if (uri == null) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  if (hasMediaSignature(u)) return true;
  return scheme == 'http' && !_isDocumentPath(uri.path.toLowerCase());
}

/// HTML / PHP / embed pages stay in the WebView unless resolved to a direct stream.
bool isGatewayPlaybackUrl(String rawUrl) {
  final u = rawUrl.trim();
  if (u.isEmpty) return false;
  if (CdnTokenHeaders.isTokenizedCdnUrl(u) || isDirectMediaUrl(u)) return false;
  final lower = u.toLowerCase();
  if (lower.contains('.php') ||
      lower.contains('.html') ||
      lower.contains('.htm') ||
      lower.contains('/embed/') ||
      lower.contains('/player/')) {
    return true;
  }
  final uri = Uri.tryParse(u);
  return uri != null && uri.scheme == 'https';
}

bool _isDocumentPath(String path) {
  return path.endsWith('.html') ||
      path.endsWith('.htm') ||
      path.endsWith('.asp') ||
      path.endsWith('.aspx') ||
      path.endsWith('.cgi') ||
      path.endsWith('.jsp');
}

bool _isLikelyIptvLiveUrl(String url) {
  final base = url.split('#').first;
  return _iptvPortPath.hasMatch(base) ||
      _iptvPortTriple.hasMatch(base) ||
      _iptvHostPath.hasMatch(base);
}

/// CDNs / `.php` gateways often reject players without browser-like headers.
/// Tokenized CDN URLs (`tok_<jwt>`) require Referer/Origin from the JWT `url` field.
/// Direct media avoids browser-navigation headers, but honors explicit API/admin headers.
Map<String, String> playbackHttpHeaders(
  String rawUrl, {
  RemoteGatewayPolicy? gatewayPolicy,
}) {
  final u = rawUrl.trim();
  if (u.isEmpty) return const {};
  Uri parsed;
  try {
    parsed = Uri.parse(u);
  } catch (_) {
    return const {};
  }
  if (!parsed.hasScheme || !parsed.hasAuthority) return const {};
  if (parsed.scheme != 'http' && parsed.scheme != 'https') return const {};

  final policy = gatewayPolicy ?? RemoteConfigService.playerConfig.gatewayPolicy;
  if (isDirectMediaUrl(u)) {
    return {
      'User-Agent': _pageUserAgent(),
      'Accept': '*/*',
      'Accept-Language': 'en-US,en;q=0.9,sw;q=0.8',
      'Connection': 'keep-alive',
    };
  }

  final cdnOrigin = '${parsed.scheme}://${parsed.authority}';
  final tokenHeaders = CdnTokenHeaders.refererOriginForUrl(u);
  final referer = tokenHeaders?['referer'] ??
      (policy.referer.isNotEmpty ? policy.referer : '$cdnOrigin/');
  final origin = tokenHeaders?['origin'] ??
      (policy.origin.isNotEmpty ? policy.origin : cdnOrigin);

  final headers = <String, String>{
    'Referer': referer,
    'Origin': origin,
    'User-Agent': _pageUserAgent(),
    'Connection': 'keep-alive',
    'Accept-Language': 'en-US,en;q=0.9,sw;q=0.8',
    'Accept':
        'text/html,application/xhtml+xml,application/xml;q=0.9,application/dash+xml,application/vnd.apple.mpegurl;q=0.8,*/*;q=0.7',
    'Sec-Fetch-Dest': 'document',
    'Sec-Fetch-Mode': 'navigate',
    'Sec-Fetch-Site': 'same-origin',
    'Sec-Fetch-User': '?1',
    'Upgrade-Insecure-Requests': '1',
  };
  final lower = u.toLowerCase();
  if (_isGatewayPage(lower)) {
    final package = playbackAppPackageMarker();
    headers['X-Requested-With'] = package;
    headers['x-package-id'] = package;
    headers['x-app-package'] = package;
    headers['X-Package-Name'] = package;
  }
  return headers;
}

/// Merges API-provided headers over URL-derived defaults (explicit API headers win).
Map<String, String> mergePlaybackHeaders(
  String streamUrl, [
  Map<String, dynamic>? fromApi,
]) {
  final merged = <String, String>{};
  void put(String rawName, String rawValue) {
    final name = _canonicalHeaderName(rawName.trim());
    final value = rawValue.trim();
    if (name.isEmpty || value.isEmpty) return;
    merged.removeWhere(
      (existing, _) => existing.toLowerCase() == name.toLowerCase(),
    );
    merged[name] = value;
  }

  playbackHttpHeaders(streamUrl).forEach(put);
  if (fromApi != null) {
    fromApi.forEach((key, value) {
      put(key.toString(), value?.toString() ?? '');
    });
  }
  final direct = isDirectMediaUrl(streamUrl);
  final gatewayPage = _isGatewayPage(streamUrl.toLowerCase());
  if (gatewayPage) {
    final package = playbackAppPackageMarker();
    put('X-Requested-With', package);
    put('x-package-id', package);
    put('x-app-package', package);
    put('X-Package-Name', package);
  }

  if (direct) {
    merged.removeWhere(
      (key, _) =>
          _browserOnlyHeader(key) ||
          key.toLowerCase() == 'x-requested-with' ||
          key.toLowerCase() == 'x-package-id' ||
          key.toLowerCase() == 'x-app-package' ||
          key.toLowerCase() == 'x-package-name',
    );
    final host = Uri.tryParse(streamUrl.trim())?.host.toLowerCase() ?? '';
    final isBareIp = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(host);
    if (host.isNotEmpty && !isBareIp) {
      final apiHeaderNames =
          fromApi?.keys.map((key) => key.trim().toLowerCase()).toSet() ??
              const <String>{};
      final origin = merged['Origin'];
      final referer = merged['Referer'];
      if (!apiHeaderNames.contains('origin') &&
          origin != null &&
          origin.toLowerCase().contains(host)) {
        merged.remove('Origin');
      }
      if (!apiHeaderNames.contains('referer') &&
          referer != null &&
          referer.toLowerCase().contains(host)) {
        merged.remove('Referer');
      }
    }
    merged['Accept'] = '*/*';
  }
  return merged;
}

bool _isGatewayPage(String lowerUrl) {
  return lowerUrl.contains('.php') ||
      lowerUrl.contains('.html') ||
      lowerUrl.contains('.htm') ||
      lowerUrl.contains('.asp') ||
      lowerUrl.contains('.aspx') ||
      lowerUrl.contains('.cgi') ||
      lowerUrl.contains('.jsp') ||
      lowerUrl.contains('/embed/') ||
      lowerUrl.contains('/gateway/') ||
      lowerUrl.contains('/player/') ||
      lowerUrl.contains('/play/');
}

bool _browserOnlyHeader(String key) {
  switch (key.toLowerCase()) {
    case 'sec-fetch-dest':
    case 'sec-fetch-mode':
    case 'sec-fetch-site':
    case 'sec-fetch-user':
    case 'upgrade-insecure-requests':
    case 'sec-ch-ua':
    case 'sec-ch-ua-mobile':
    case 'sec-ch-ua-platform':
      return true;
    default:
      return false;
  }
}

String _canonicalHeaderName(String name) {
  switch (name.toLowerCase()) {
    case 'referer':
      return 'Referer';
    case 'origin':
      return 'Origin';
    case 'user-agent':
      return 'User-Agent';
    case 'accept':
      return 'Accept';
    case 'accept-language':
      return 'Accept-Language';
    case 'authorization':
      return 'Authorization';
    case 'nv-authorizations':
      return 'nv-authorizations';
    case 'content-type':
      return 'Content-Type';
    case 'connection':
      return 'Connection';
    case 'x-requested-with':
      return 'X-Requested-With';
    case 'x-package-id':
      return 'x-package-id';
    case 'x-app-package':
      return 'x-app-package';
    case 'x-package-name':
      return 'X-Package-Name';
    case 'sec-fetch-dest':
      return 'Sec-Fetch-Dest';
    case 'sec-fetch-mode':
      return 'Sec-Fetch-Mode';
    case 'sec-fetch-site':
      return 'Sec-Fetch-Site';
    case 'sec-fetch-user':
      return 'Sec-Fetch-User';
    case 'upgrade-insecure-requests':
      return 'Upgrade-Insecure-Requests';
    case 'range':
      return 'Range';
    default:
      return name;
  }
}

class ParsedStreamUrl {
  const ParsedStreamUrl(this.url, this.inlineHeaders);

  final String url;
  final Map<String, String> inlineHeaders;
}

ParsedStreamUrl parseInlineHeaders(String rawUrl) {
  final parts = rawUrl.trim().split('|');
  if (parts.length < 2) return ParsedStreamUrl(rawUrl.trim(), const {});
  final headers = <String, String>{};
  for (final segment in parts.skip(1)) {
    for (final pair in segment.split('&')) {
      final separator = pair.indexOf('=');
      if (separator <= 0) continue;
      final name = pair.substring(0, separator).trim();
      final value = pair.substring(separator + 1).trim();
      if (name.isNotEmpty && value.isNotEmpty) {
        headers[name] = value;
      }
    }
  }
  return ParsedStreamUrl(parts.first.trim(), headers);
}
