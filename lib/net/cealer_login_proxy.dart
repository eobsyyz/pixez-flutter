import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:pixez/constants.dart';
import 'package:pixez/er/hoster.dart';
import 'package:pixez/er/lprinter.dart';
import 'package:rhttp/rhttp.dart' as r;

enum CealerUpstreamStrategy {
  fakeSni,
  ech,
  emptySni,
}

class CealerHttpRequest {
  final String method;
  final String target;
  final List<(String, String)> headers;
  final Uint8List body;

  const CealerHttpRequest({
    required this.method,
    required this.target,
    required this.headers,
    required this.body,
  });
}

class CealerHttpResponse {
  final int statusCode;
  final String reasonPhrase;
  final List<(String, String)> headers;
  final Uint8List body;

  const CealerHttpResponse({
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
    required this.body,
  });
}

class CealerLoginProxy {
  static const List<String> _cfCandidates = [
    '104.18.10.118',
    '104.18.11.118',
    '104.18.42.239',
    '172.64.145.17',
    '104.18.30.199',
    '172.64.157.57',
  ];

  static const List<String> _pximgCandidates = [
    '210.140.139.133',
    '210.140.139.136',
    '210.140.139.130',
  ];

  static const Set<String> _hopByHopHeaders = {
    'connection',
    'keep-alive',
    'proxy-authenticate',
    'proxy-authorization',
    'proxy-connection',
    'te',
    'trailer',
    'transfer-encoding',
    'upgrade',
  };

  static const String _oauthClientId = 'MOBrBDS8blbauoSck0ZfDbtuzpyT';
  static const String _oauthClientSecret =
      'lsACyCD94FhDUtGTXi3QzcFE2uU1hqtDaKeqrdwj';

  static ServerSocket? _fakeSniServer;
  static int _fakeSniPort = 0;

  static ServerSocket? _splitServer;
  static int _splitPort = 0;

  static SecurityContext? _serverTlsContext;
  static String? _certSha256;

  static String _bestCfIp = _cfCandidates.first;
  static String _bestPximgIp = _pximgCandidates.first;

  static final Map<String, CealerUpstreamStrategy> _preferredStrategy = {};
  static final Map<String, r.RhttpClient> _rhttpClients = {};

  static bool isIpv4(String s) => RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(s);

  static bool isCealerDomain(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    return host == 'pixiv.net' ||
        host.endsWith('.pixiv.net') ||
        host == 'pximg.net' ||
        host.endsWith('.pximg.net') ||
        host == 'fanbox.cc' ||
        host.endsWith('.fanbox.cc');
  }

  static String hostGroup(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    if (host == 'pximg.net' || host.endsWith('.pximg.net')) {
      return 'pximg';
    }
    return 'pixiv';
  }

  static (String host, int port)? parseConnectTarget(String target) {
    final trimmed = target.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('[')) {
      final closeIdx = trimmed.indexOf(']');
      if (closeIdx <= 1) return null;
      final host = trimmed.substring(1, closeIdx);
      final rest = trimmed.substring(closeIdx + 1);
      final port = rest.startsWith(':')
          ? int.tryParse(rest.substring(1)) ?? 443
          : 443;
      return (host.toLowerCase(), port);
    }
    final colonIdx = trimmed.lastIndexOf(':');
    if (colonIdx == -1) return (trimmed.toLowerCase(), 443);
    final host = trimmed.substring(0, colonIdx).toLowerCase();
    final port = int.tryParse(trimmed.substring(colonIdx + 1)) ?? 443;
    return (host, port);
  }

  static List<CealerUpstreamStrategy> buildStrategyOrder({
    required String group,
    required String fakeSni,
    CealerUpstreamStrategy? preferred,
  }) {
    final base = <CealerUpstreamStrategy>[
      if (fakeSni.trim().isNotEmpty) CealerUpstreamStrategy.fakeSni,
      if (group == 'pixiv') CealerUpstreamStrategy.ech,
      CealerUpstreamStrategy.emptySni,
    ];
    if (preferred != null && base.contains(preferred)) {
      return [preferred, ...base.where((s) => s != preferred)];
    }
    return base;
  }

  /// Detects Cloudflare / edge rejections typical when a fake SNI is refused
  /// for cross-host routing so the pipeline can transparently fall back.
  static bool isFakeSniRejection(CealerHttpResponse response) {
    if (response.statusCode == 421) return true;
    if (response.statusCode == 403 || response.statusCode == 400) {
      final preview = utf8.decode(
        response.body.length > 512
            ? response.body.sublist(0, 512)
            : response.body,
        allowMalformed: true,
      );
      if (preview.contains('error code: 1001') ||
          preview.contains('error code: 1003') ||
          preview.contains('Direct IP access not allowed') ||
          preview.contains('Cloudflare')) {
        return true;
      }
    }
    return false;
  }

  static String _strategyLabel(String pixivFakeSni) {
    if (pixivFakeSni.isNotEmpty) {
      return '伪造SNI: $pixivFakeSni';
    }
    return 'ECH / 空SNI 直连';
  }

  static List<String> _candidateIpsForHost(String host) {
    final configured = Hoster.ipFor(host);
    final group = hostGroup(host);
    final list = <String>[
      if (isIpv4(configured)) configured,
      ...(group == 'pximg' ? _pximgCandidates : _cfCandidates),
    ];
    final seen = <String>{};
    return [for (final ip in list) if (seen.add(ip)) ip];
  }

  static Future<String> _pickFastestIp(
    List<String> candidates,
    String fallback,
  ) async {
    if (candidates.isEmpty) return fallback;
    final completer = Completer<String>();
    int remaining = candidates.length;
    for (final ip in candidates) {
      Socket.connect(ip, 443, timeout: const Duration(seconds: 3)).then((sock) {
        sock.destroy();
        if (!completer.isCompleted) completer.complete(ip);
      }).catchError((_) {
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          completer.complete(fallback);
        }
      });
    }
    return completer.future;
  }

  static Future<void> _refreshBestIps() async {
    final cfCandidates = <String>{
      if (isIpv4(Hoster.accounts())) Hoster.accounts(),
      if (isIpv4(Hoster.api())) Hoster.api(),
      ..._cfCandidates,
    }.toList();
    final pximgCandidates = <String>{
      if (isIpv4(Hoster.iPximgNet())) Hoster.iPximgNet(),
      ..._pximgCandidates,
    }.toList();

    final picked = await Future.wait([
      _pickFastestIp(cfCandidates, cfCandidates.first),
      _pickFastestIp(pximgCandidates, _pximgCandidates.first),
    ]);
    _bestCfIp = picked[0];
    _bestPximgIp = picked[1];
  }

  static Future<int> start() async {
    if (_splitServer != null) return _splitPort;
    await _refreshBestIps();
    _splitServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _splitPort = _splitServer!.port;
    _splitServer!.listen(_handleSplitClient);
    return _splitPort;
  }

  static Future<({int fakeSniPort, int splitPort, String certSha256})>
      _startDualAndroid() async {
    await stop();
    await _refreshBestIps();

    const channel = MethodChannel('pixez/ios_share');
    final certMap = await channel.invokeMapMethod<String, String>(
      'generateCealerCert',
    );
    if (certMap == null ||
        certMap['certPem'] == null ||
        certMap['keyPem'] == null ||
        certMap['sha256'] == null) {
      throw StateError('无法生成会话 TLS 证书');
    }

    _certSha256 = certMap['sha256'];
    _serverTlsContext = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(certMap['certPem']!))
      ..usePrivateKeyBytes(utf8.encode(certMap['keyPem']!));

    _fakeSniServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _fakeSniPort = _fakeSniServer!.port;
    _fakeSniServer!.listen((client) {
      _handleFakeSniClient(client, _serverTlsContext!);
    });

    _splitServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _splitPort = _splitServer!.port;
    _splitServer!.listen(_handleSplitClient);

    return (
      fakeSniPort: _fakeSniPort,
      splitPort: _splitPort,
      certSha256: _certSha256!,
    );
  }

  static Future<void> stop() async {
    final fakeSrv = _fakeSniServer;
    final splitSrv = _splitServer;
    _fakeSniServer = null;
    _splitServer = null;
    _fakeSniPort = 0;
    _splitPort = 0;
    _serverTlsContext = null;
    _certSha256 = null;
    _preferredStrategy.clear();

    for (final client in _rhttpClients.values) {
      client.dispose(cancelRunningRequests: true);
    }
    _rhttpClients.clear();

    await fakeSrv?.close();
    await splitSrv?.close();
  }

  /// 一键呼出内置免翻登录/注册窗口，返回 pixiv://account/login?code=... 回调链接
  static Future<String?> openDirectAuthWebView(String authUrl) async {
    const channel = MethodChannel('pixez/ios_share');
    if (Platform.isAndroid) {
      final started = await _startDualAndroid();
      final pixivFakeSni = Hoster.sniFor('accounts.pixiv.net').trim();
      try {
        final callbackUrl = await channel.invokeMethod<String>(
          'openCealerLogin',
          {
            'port': started.fakeSniPort,
            'splitPort': started.splitPort,
            'url': authUrl,
            'certSha256': started.certSha256,
            'strategyLabel': _strategyLabel(pixivFakeSni),
          },
        );
        return callbackUrl;
      } finally {
        await stop();
      }
    }

    final port = await start();
    try {
      final callbackUrl = await channel.invokeMethod<String>(
        'openCealerLogin',
        {
          'port': port,
          'url': authUrl,
        },
      );
      return callbackUrl;
    } finally {
      await stop();
    }
  }

  /// Fallback OAuth code -> token exchange using the exact same
  /// Fake SNI -> ECH -> Empty SNI pipeline when `oAuthClient.code2Token` fails.
  static Future<Map<String, dynamic>> exchangeCodeFallback(String code) async {
    await _refreshBestIps();
    final formBody = Uri(
      queryParameters: {
        'code': code,
        'redirect_uri':
            'https://app-api.pixiv.net/web/v1/users/auth/pixiv/callback',
        'grant_type': 'authorization_code',
        'include_policy': 'true',
        'client_id': _oauthClientId,
        'code_verifier': Constants.code_verifier,
        'client_secret': _oauthClientSecret,
      },
    ).query;
    final bodyBytes = Uint8List.fromList(utf8.encode(formBody));
    try {
      final resp = await _forwardWithStrategyFallback(
        host: 'oauth.secure.pixiv.net',
        port: 443,
        method: 'POST',
        target: '/auth/token',
        headers: const [
          ('content-type', 'application/x-www-form-urlencoded'),
          ('user-agent', 'PixivAndroidApp/5.0.166 (Android 14; Pixel 8)'),
          ('app-os', 'Android'),
          ('app-os-version', 'Android 14'),
          ('app-version', '5.0.166'),
          ('accept-language', 'zh-CN'),
        ],
        body: bodyBytes,
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException(
          'OAuth token exchange failed (${resp.statusCode}): '
          '${utf8.decode(resp.body, allowMalformed: true)}',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.body));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Unexpected OAuth token response');
      }
      return decoded;
    } finally {
      if (_fakeSniServer == null && _splitServer == null) {
        await stop();
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Hop 1 (Android): Loopback TLS termination for Pixiv domains + raw HTTP/1.1
  // ---------------------------------------------------------------------------

  static Future<void> _handleFakeSniClient(
    Socket client,
    SecurityContext serverCtx,
  ) async {
    try {
      final headerRead = await _readConnectRequest(client);
      if (headerRead == null) {
        client.destroy();
        return;
      }
      final parsed = parseConnectTarget(headerRead.target);
      if (parsed == null) {
        client.destroy();
        return;
      }
      final (host, port) = parsed;

      if (!isCealerDomain(host)) {
        // Non-Pixiv domains (reCAPTCHA, gstatic, Turnstile, etc.):
        // transparent end-to-end TCP passthrough with real WebView TLS check.
        final upstream = await Socket.connect(
          host,
          port,
          timeout: const Duration(seconds: 10),
        );
        upstream.setOption(SocketOption.tcpNoDelay, true);
        client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
        await client.flush();
        if (headerRead.trailing.isNotEmpty) {
          upstream.add(headerRead.trailing);
        }
        _pipeSockets(client, upstream);
        return;
      }

      client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      await client.flush();

      final tlsClient = await SecureSocket.secureServer(
        client,
        serverCtx,
        supportedProtocols: const ['http/1.1'],
      );
      try {
        final req = await readHttpRequest(tlsClient);
        if (req == null) {
          tlsClient.destroy();
          return;
        }
        final target = _normalizeOriginTarget(req.target);
        final resp = await _forwardWithStrategyFallback(
          host: host,
          port: port,
          method: req.method,
          target: target,
          headers: req.headers,
          body: req.body,
        );
        await writeHttpResponse(tlsClient, resp, isHead: req.method == 'HEAD');
        await tlsClient.flush();
      } catch (e) {
        LPrinter.d('CealerLoginProxy forward error for $host: $e');
        final errBytes = utf8.encode('Cealer proxy error for $host: $e');
        try {
          await writeHttpResponse(
            tlsClient,
            CealerHttpResponse(
              statusCode: 502,
              reasonPhrase: 'Bad Gateway',
              headers: const [('content-type', 'text/plain; charset=utf-8')],
              body: Uint8List.fromList(errBytes),
            ),
            isHead: false,
          );
          await tlsClient.flush();
        } catch (_) {}
      } finally {
        try {
          await tlsClient.close();
        } catch (_) {
          tlsClient.destroy();
        }
      }
    } catch (_) {
      try {
        client.destroy();
      } catch (_) {}
    }
  }

  static String _normalizeOriginTarget(String rawTarget) {
    if (rawTarget.startsWith('http://') || rawTarget.startsWith('https://')) {
      final uri = Uri.tryParse(rawTarget);
      if (uri != null) {
        final path = uri.path.isEmpty ? '/' : uri.path;
        return uri.hasQuery ? '$path?${uri.query}' : path;
      }
    }
    return rawTarget.isEmpty ? '/' : rawTarget;
  }

  // ---------------------------------------------------------------------------
  // Hop 2: Fake SNI (Sheas Cealer) -> ECH (rhttp) -> Empty SNI (rhttp)
  // ---------------------------------------------------------------------------

  static Future<CealerHttpResponse> _forwardWithStrategyFallback({
    required String host,
    required int port,
    required String method,
    required String target,
    required List<(String, String)> headers,
    required Uint8List body,
  }) async {
    final group = hostGroup(host);
    final fakeSni = Hoster.sniFor(host).trim();
    final order = buildStrategyOrder(
      group: group,
      fakeSni: fakeSni,
      preferred: _preferredStrategy[group],
    );

    Object? lastError;
    CealerHttpResponse? lastRejected;

    for (final strategy in order) {
      try {
        final CealerHttpResponse response;
        switch (strategy) {
          case CealerUpstreamStrategy.fakeSni:
            response = await sendViaFakeSni(
              connectIps: _candidateIpsForHost(host),
              port: port,
              fakeSni: fakeSni,
              realHost: host,
              method: method,
              target: target,
              headers: headers,
              body: body,
            );
            if (isFakeSniRejection(response)) {
              lastRejected = response;
              LPrinter.d(
                'CealerLoginProxy fakeSni($fakeSni) rejected by $host (${response.statusCode}), falling back',
              );
              continue;
            }
            break;
          case CealerUpstreamStrategy.ech:
            response = await _sendViaRhttp(
              strategy: strategy,
              group: group,
              host: host,
              port: port,
              method: method,
              target: target,
              headers: headers,
              body: body,
            );
            break;
          case CealerUpstreamStrategy.emptySni:
            response = await _sendViaRhttp(
              strategy: strategy,
              group: group,
              host: host,
              port: port,
              method: method,
              target: target,
              headers: headers,
              body: body,
            );
            break;
        }
        _preferredStrategy[group] = strategy;
        return response;
      } catch (e) {
        lastError = e;
        LPrinter.d(
          'CealerLoginProxy strategy ${strategy.name} failed for $host: $e',
        );
      }
    }

    if (lastRejected != null) return lastRejected;
    throw lastError ?? StateError('All Cealer strategies failed for $host');
  }

  /// Sends an HTTPS/1.1 request using a forged TLS SNI (`fakeSni`) while
  /// verifying the server's certificate against `fakeSni` via system CAs and
  /// forwarding the real `Host: $realHost` inside the encrypted TLS tunnel.
  static Future<CealerHttpResponse> sendViaFakeSni({
    required List<String> connectIps,
    required int port,
    required String fakeSni,
    required String realHost,
    required String method,
    required String target,
    required List<(String, String)> headers,
    required Uint8List body,
  }) async {
    Object? lastError;
    for (final ip in connectIps) {
      Socket? raw;
      SecureSocket? tls;
      try {
        raw = await Socket.connect(
          ip,
          port,
          timeout: const Duration(seconds: 6),
        );
        raw.setOption(SocketOption.tcpNoDelay, true);
        tls = await SecureSocket.secure(
          raw,
          host: fakeSni,
          supportedProtocols: const ['http/1.1'],
        ).timeout(const Duration(seconds: 8));
        raw = null; // owned by tls now

        final reqBuf = BytesBuilder(copy: false);
        reqBuf.add(ascii.encode('$method $target HTTP/1.1\r\n'));
        final hostHeader = port == 443 ? realHost : '$realHost:$port';
        reqBuf.add(ascii.encode('Host: $hostHeader\r\n'));
        for (final (name, value) in headers) {
          final lower = name.toLowerCase();
          if (lower == 'host' ||
              lower == 'content-length' ||
              _hopByHopHeaders.contains(lower)) {
            continue;
          }
          reqBuf.add(utf8.encode('$name: $value\r\n'));
        }
        if (body.isNotEmpty) {
          reqBuf.add(ascii.encode('Content-Length: ${body.length}\r\n'));
        }
        reqBuf.add(ascii.encode('Connection: close\r\n\r\n'));
        if (body.isNotEmpty) {
          reqBuf.add(body);
        }

        tls.add(reqBuf.takeBytes());
        await tls.flush();
        final resp = await readHttpResponse(
          tls,
          isHead: method.toUpperCase() == 'HEAD',
        );
        return resp;
      } catch (e) {
        lastError = e;
      } finally {
        try {
          tls?.destroy();
        } catch (_) {}
        try {
          raw?.destroy();
        } catch (_) {}
      }
    }
    throw lastError ?? StateError('No reachable IP for fake SNI $fakeSni');
  }

  static Future<r.RhttpClient> _getOrCreateRhttpClient(
    CealerUpstreamStrategy strategy,
    String group,
    String host,
  ) async {
    final ips = _candidateIpsForHost(host);
    final key = '${strategy.name}:$group:${ips.join(',')}';
    final existing = _rhttpClients[key];
    if (existing != null) return existing;

    final overrides = group == 'pximg'
        ? <String, List<String>>{
            'i.pximg.net': ips,
            's.pximg.net': ips,
            host: ips,
          }
        : <String, List<String>>{
            'app-api.pixiv.net': ips,
            'oauth.secure.pixiv.net': ips,
            'accounts.pixiv.net': ips,
            'www.pixiv.net': ips,
            host: ips,
          };

    final settings = strategy == CealerUpstreamStrategy.ech
        ? r.ClientSettings(
            enableEch: true,
            requireEch: true,
            throwOnStatusCode: false,
            redirectSettings: const r.RedirectSettings.none(),
            cookieSettings: const r.CookieSettings.none(),
            timeoutSettings: const r.TimeoutSettings(
              connectTimeout: Duration(seconds: 6),
              timeout: Duration(seconds: 15),
            ),
            tlsSettings: const r.TlsSettings(
              verifyCertificates: true,
              rootCertSource: r.RootCertSource.webpki,
              sni: true,
            ),
            dnsSettings: r.DnsSettings.static(
              overrides: overrides,
              fallback: ips.first,
            ),
          )
        : r.ClientSettings(
            throwOnStatusCode: false,
            redirectSettings: const r.RedirectSettings.none(),
            cookieSettings: const r.CookieSettings.none(),
            timeoutSettings: const r.TimeoutSettings(
              connectTimeout: Duration(seconds: 6),
              timeout: Duration(seconds: 15),
            ),
            tlsSettings: const r.TlsSettings(
              verifyCertificates: true,
              rootCertSource: r.RootCertSource.webpki,
              sni: false,
            ),
            dnsSettings: r.DnsSettings.static(
              overrides: overrides,
              fallback: ips.first,
            ),
          );

    final client = await r.RhttpClient.create(settings: settings);
    _rhttpClients[key] = client;
    return client;
  }

  static Future<CealerHttpResponse> _sendViaRhttp({
    required CealerUpstreamStrategy strategy,
    required String group,
    required String host,
    required int port,
    required String method,
    required String target,
    required List<(String, String)> headers,
    required Uint8List body,
  }) async {
    final client = await _getOrCreateRhttpClient(strategy, group, host);
    final url = port == 443
        ? 'https://$host$target'
        : 'https://$host:$port$target';

    final outHeaders = <(String, String)>[];
    for (final (name, value) in headers) {
      final lower = name.toLowerCase();
      if (lower == 'host' ||
          lower == 'content-length' ||
          lower == 'accept-encoding' ||
          _hopByHopHeaders.contains(lower)) {
        continue;
      }
      outHeaders.add((name, value));
    }
    // Avoid double-decompression mismatch with reqwest automatic decoding.
    outHeaders.add(('accept-encoding', 'identity'));

    final rhttpMethod = _parseRhttpMethod(method);
    final resp = await client.requestBytes(
      method: rhttpMethod,
      url: url,
      headers: r.HttpHeaders.list(outHeaders),
      body: body.isNotEmpty ? r.HttpBody.bytes(body) : null,
    );

    final respHeaders = <(String, String)>[];
    for (final (name, value) in resp.headers) {
      final lower = name.toLowerCase();
      if (lower == 'content-encoding' ||
          lower == 'content-length' ||
          _hopByHopHeaders.contains(lower)) {
        continue;
      }
      respHeaders.add((name, value));
    }

    return CealerHttpResponse(
      statusCode: resp.statusCode,
      reasonPhrase: _reasonPhrase(resp.statusCode),
      headers: respHeaders,
      body: resp.body,
    );
  }

  static r.HttpMethod _parseRhttpMethod(String method) {
    switch (method.toUpperCase()) {
      case 'GET':
        return r.HttpMethod.get;
      case 'POST':
        return r.HttpMethod.post;
      case 'PUT':
        return r.HttpMethod.put;
      case 'DELETE':
        return r.HttpMethod.delete;
      case 'PATCH':
        return r.HttpMethod.patch;
      case 'HEAD':
        return r.HttpMethod.head;
      case 'OPTIONS':
        return r.HttpMethod.options;
      default:
        return r.HttpMethod.get;
    }
  }

  // ---------------------------------------------------------------------------
  // HTTP/1.1 Parsing & Serialization Helpers (pure & testable)
  // ---------------------------------------------------------------------------

  static Future<({String target, List<int> trailing})?> _readConnectRequest(
    Socket socket,
  ) async {
    final buf = <int>[];
    final completer = Completer<({String target, List<int> trailing})?>();
    late StreamSubscription<Uint8List> sub;

    sub = socket.listen(
      (chunk) {
        if (completer.isCompleted) return;
        buf.addAll(chunk);
        final headerEnd = _indexOfBytes(buf, const [13, 10, 13, 10]);
        if (headerEnd != -1) {
          final headerText = latin1.decode(buf.sublist(0, headerEnd));
          final trailing = buf.sublist(headerEnd + 4);
          final firstLine = headerText.split('\r\n').first;
          final parts = firstLine.split(' ');
          sub.cancel();
          if (parts.length < 2 || parts[0].toUpperCase() != 'CONNECT') {
            completer.complete(null);
          } else {
            completer.complete((target: parts[1], trailing: trailing));
          }
        } else if (buf.length > 16384) {
          sub.cancel();
          completer.complete(null);
        }
      },
      onError: (_) {
        if (!completer.isCompleted) completer.complete(null);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
      cancelOnError: true,
    );
    return completer.future;
  }

  static Future<CealerHttpRequest?> readHttpRequest(
    Stream<Uint8List> stream,
  ) async {
    final reader = _BufferedStreamReader(stream);
    final headBytes = await reader.readUntilHeaderEnd();
    if (headBytes == null) return null;

    final headText = latin1.decode(headBytes);
    final lines = headText.split('\r\n');
    if (lines.isEmpty) return null;
    final reqParts = lines.first.split(' ');
    if (reqParts.length < 2) return null;

    final headers = <(String, String)>[];
    int? contentLength;
    bool chunked = false;
    for (int i = 1; i < lines.length; i++) {
      final line = lines[i];
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim();
      final value = line.substring(colon + 1).trim();
      headers.add((name, value));
      final lower = name.toLowerCase();
      if (lower == 'content-length') {
        contentLength = int.tryParse(value);
      } else if (lower == 'transfer-encoding' &&
          value.toLowerCase().contains('chunked')) {
        chunked = true;
      }
    }

    Uint8List body;
    if (chunked) {
      body = await reader.readChunkedBody();
    } else if (contentLength != null && contentLength > 0) {
      body = await reader.readExact(contentLength);
    } else {
      body = Uint8List(0);
    }

    return CealerHttpRequest(
      method: reqParts[0].toUpperCase(),
      target: reqParts[1],
      headers: headers,
      body: body,
    );
  }

  static Future<CealerHttpResponse> readHttpResponse(
    Stream<Uint8List> stream, {
    required bool isHead,
  }) async {
    final reader = _BufferedStreamReader(stream);
    final headBytes = await reader.readUntilHeaderEnd();
    if (headBytes == null) {
      throw const HttpException('Upstream closed before sending HTTP headers');
    }

    final headText = latin1.decode(headBytes);
    final lines = headText.split('\r\n');
    if (lines.isEmpty) {
      throw const HttpException('Empty HTTP status line');
    }
    final statusLine = lines.first;
    final firstSpace = statusLine.indexOf(' ');
    if (firstSpace == -1) {
      throw HttpException('Malformed HTTP status line: $statusLine');
    }
    final rest = statusLine.substring(firstSpace + 1).trim();
    final secondSpace = rest.indexOf(' ');
    final codeStr = secondSpace == -1 ? rest : rest.substring(0, secondSpace);
    final statusCode = int.tryParse(codeStr) ?? 502;
    final reasonPhrase = secondSpace == -1
        ? _reasonPhrase(statusCode)
        : rest.substring(secondSpace + 1).trim();

    final headers = <(String, String)>[];
    int? contentLength;
    bool chunked = false;
    for (int i = 1; i < lines.length; i++) {
      final line = lines[i];
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim();
      final value = line.substring(colon + 1).trim();
      final lower = name.toLowerCase();
      if (lower == 'transfer-encoding' &&
          value.toLowerCase().contains('chunked')) {
        chunked = true;
        continue;
      }
      if (lower == 'content-length') {
        contentLength = int.tryParse(value);
        continue;
      }
      if (_hopByHopHeaders.contains(lower)) continue;
      headers.add((name, value));
    }

    final bool noBody =
        isHead ||
        statusCode == 204 ||
        statusCode == 304 ||
        (statusCode >= 100 && statusCode < 200);
    Uint8List body;
    if (noBody) {
      body = Uint8List(0);
    } else if (chunked) {
      body = await reader.readChunkedBody();
    } else if (contentLength != null) {
      body = contentLength > 0
          ? await reader.readExact(contentLength)
          : Uint8List(0);
    } else {
      body = await reader.readAll();
    }

    return CealerHttpResponse(
      statusCode: statusCode,
      reasonPhrase: reasonPhrase,
      headers: headers,
      body: body,
    );
  }

  static Future<void> writeHttpResponse(
    IOSink sink,
    CealerHttpResponse response, {
    required bool isHead,
  }) async {
    final buf = BytesBuilder(copy: false);
    final reason = response.reasonPhrase.isEmpty
        ? _reasonPhrase(response.statusCode)
        : response.reasonPhrase;
    buf.add(ascii.encode('HTTP/1.1 ${response.statusCode} $reason\r\n'));

    for (final (name, value) in response.headers) {
      final lower = name.toLowerCase();
      if (lower == 'content-length' || _hopByHopHeaders.contains(lower)) {
        continue;
      }
      buf.add(latin1.encode('$name: $value\r\n'));
    }
    final bool noBody =
        response.statusCode == 204 ||
        response.statusCode == 304 ||
        (response.statusCode >= 100 && response.statusCode < 200);
    if (!noBody) {
      buf.add(ascii.encode('Content-Length: ${response.body.length}\r\n'));
    }
    buf.add(ascii.encode('Connection: close\r\n\r\n'));
    if (!isHead && !noBody && response.body.isNotEmpty) {
      buf.add(response.body);
    }
    sink.add(buf.takeBytes());
  }

  static Uint8List decodeChunkedBytes(List<int> input) {
    final out = BytesBuilder(copy: false);
    int pos = 0;
    while (pos < input.length) {
      final lineEnd = _indexOfBytes(input, const [13, 10], start: pos);
      if (lineEnd == -1) break;
      final sizeLine = ascii.decode(input.sublist(pos, lineEnd)).split(';').first.trim();
      final size = int.tryParse(sizeLine, radix: 16);
      if (size == null) {
        throw FormatException('Invalid chunk size: $sizeLine');
      }
      pos = lineEnd + 2;
      if (size == 0) break;
      if (pos + size > input.length) {
        throw const FormatException('Truncated chunked body');
      }
      out.add(input.sublist(pos, pos + size));
      pos += size + 2;
    }
    return out.takeBytes();
  }

  static String _reasonPhrase(int code) {
    switch (code) {
      case 200:
        return 'OK';
      case 201:
        return 'Created';
      case 204:
        return 'No Content';
      case 301:
        return 'Moved Permanently';
      case 302:
        return 'Found';
      case 303:
        return 'See Other';
      case 304:
        return 'Not Modified';
      case 307:
        return 'Temporary Redirect';
      case 308:
        return 'Permanent Redirect';
      case 400:
        return 'Bad Request';
      case 401:
        return 'Unauthorized';
      case 403:
        return 'Forbidden';
      case 404:
        return 'Not Found';
      case 421:
        return 'Misdirected Request';
      case 429:
        return 'Too Many Requests';
      case 500:
        return 'Internal Server Error';
      case 502:
        return 'Bad Gateway';
      case 503:
        return 'Service Unavailable';
      default:
        return 'Status $code';
    }
  }

  // ---------------------------------------------------------------------------
  // Split ClientHello mode (no local TLS termination; iOS + Android fallback)
  // ---------------------------------------------------------------------------

  static int _indexOfBytes(
    List<int> haystack,
    List<int> needle, {
    int start = 0,
  }) {
    if (needle.isEmpty || haystack.length - start < needle.length) return -1;
    for (int i = start; i <= haystack.length - needle.length; i++) {
      bool ok = true;
      for (int j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  static List<List<int>> splitClientHelloRecords(List<int> data) {
    if (data.length >= 5 && data[0] == 0x16 && data[1] == 0x03) {
      final recLen = (data[3] << 8) | data[4];
      if (data.length >= 5 + recLen && recLen > 10) {
        final payload = data.sublist(5, 5 + recLen);
        final tail = data.sublist(5 + recLen);

        int splitAt = payload.length ~/ 2;
        for (final kw in ['pixiv', 'pximg', 'fanbox']) {
          final pos = _indexOfBytes(payload, ascii.encode(kw));
          if (pos > 0 && pos + 2 < payload.length) {
            splitAt = pos + 2;
            break;
          }
        }

        final part1 = payload.sublist(0, splitAt);
        final part2 = payload.sublist(splitAt);
        return [
          <int>[0x16, 0x03, 0x01, (part1.length >> 8) & 0xff, part1.length & 0xff, ...part1],
          <int>[0x16, 0x03, 0x01, (part2.length >> 8) & 0xff, part2.length & 0xff, ...part2],
          if (tail.isNotEmpty) tail,
        ];
      }
    }
    return [data];
  }

  static Future<void> _sendTwoPartClientHello(
    Socket upstream,
    List<int> data,
  ) async {
    final records = splitClientHelloRecords(data);
    for (int i = 0; i < records.length; i++) {
      upstream.add(records[i]);
      await upstream.flush();
      if (i == 0 && records.length > 1) {
        await Future.delayed(const Duration(milliseconds: 10));
      }
    }
  }

  static Future<void> _handleSplitClient(Socket client) async {
    try {
      final headerBytes = <int>[];
      final completer = Completer<void>();
      late StreamSubscription<List<int>> sub;
      final helloBuf = <int>[];

      sub = client.listen(
        (chunk) {
          if (!completer.isCompleted) {
            headerBytes.addAll(chunk);
            final text = latin1.decode(headerBytes);
            final idx = text.indexOf('\r\n\r\n');
            if (idx != -1) {
              if (headerBytes.length > idx + 4) {
                helloBuf.addAll(headerBytes.sublist(idx + 4));
              }
              sub.pause();
              completer.complete();
            }
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.completeError('err');
        },
        onDone: () {
          if (!completer.isCompleted) completer.completeError('eof');
        },
      );

      await completer.future;
      final firstLine = latin1.decode(headerBytes).split('\r\n').first;
      final parts = firstLine.split(' ');
      if (parts.length < 2 || parts[0].toUpperCase() != 'CONNECT') {
        await sub.cancel();
        client.destroy();
        return;
      }

      final parsed = parseConnectTarget(parts[1]);
      if (parsed == null) {
        await sub.cancel();
        client.destroy();
        return;
      }
      final (host, port) = parsed;

      bool needSplit = false;
      String connectHost = host;
      if (isCealerDomain(host)) {
        connectHost = hostGroup(host) == 'pximg' ? _bestPximgIp : _bestCfIp;
        needSplit = true;
      }

      final upstream = await Socket.connect(
        connectHost,
        port,
        timeout: const Duration(seconds: 10),
      );
      upstream.setOption(SocketOption.tcpNoDelay, true);

      client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      await client.flush();

      bool helloDone = !needSplit;
      Future<void> processHelloIfReady() async {
        if (helloDone || helloBuf.isEmpty) return;
        if (helloBuf[0] != 0x16) {
          helloDone = true;
          upstream.add(List<int>.from(helloBuf));
          helloBuf.clear();
          return;
        }
        if (helloBuf.length < 5) return;
        final expectedTotal = 5 + ((helloBuf[3] << 8) | helloBuf[4]);
        if (helloBuf.length >= expectedTotal || expectedTotal > 16384) {
          helloDone = true;
          final fullHello = List<int>.from(helloBuf);
          helloBuf.clear();
          sub.pause();
          await _sendTwoPartClientHello(upstream, fullHello);
          sub.resume();
        }
      }

      if (helloBuf.isNotEmpty) {
        if (helloDone) {
          upstream.add(List<int>.from(helloBuf));
          helloBuf.clear();
        } else {
          await processHelloIfReady();
        }
      }

      sub.onData((data) async {
        try {
          if (!helloDone) {
            helloBuf.addAll(data);
            await processHelloIfReady();
          } else {
            upstream.add(data);
          }
        } catch (_) {}
      });
      sub.onDone(() {
        try {
          upstream.destroy();
        } catch (_) {}
      });
      sub.onError((_) {
        try {
          upstream.destroy();
        } catch (_) {}
      });
      sub.resume();

      upstream.listen(
        (data) {
          try {
            client.add(data);
          } catch (_) {}
        },
        onDone: () {
          try {
            client.destroy();
          } catch (_) {}
        },
        onError: (_) {
          try {
            client.destroy();
          } catch (_) {}
        },
        cancelOnError: true,
      );
    } catch (_) {
      try {
        client.destroy();
      } catch (_) {}
    }
  }

  static void _pipeSockets(Socket a, Socket b) {
    a.listen(
      (data) {
        try {
          b.add(data);
        } catch (_) {}
      },
      onDone: () {
        try {
          b.destroy();
        } catch (_) {}
      },
      onError: (_) {
        try {
          b.destroy();
        } catch (_) {}
      },
      cancelOnError: true,
    );
    b.listen(
      (data) {
        try {
          a.add(data);
        } catch (_) {}
      },
      onDone: () {
        try {
          a.destroy();
        } catch (_) {}
      },
      onError: (_) {
        try {
          a.destroy();
        } catch (_) {}
      },
      cancelOnError: true,
    );
  }
}

class _BufferedStreamReader {
  final StreamIterator<Uint8List> _it;
  final List<int> _buf = [];
  bool _eof = false;

  _BufferedStreamReader(Stream<Uint8List> stream) : _it = StreamIterator(stream);

  Future<bool> _fill() async {
    if (_eof) return false;
    final hasNext = await _it.moveNext();
    if (!hasNext) {
      _eof = true;
      return false;
    }
    _buf.addAll(_it.current);
    return true;
  }

  Future<List<int>?> readUntilHeaderEnd() async {
    while (true) {
      final idx = CealerLoginProxy._indexOfBytes(_buf, const [13, 10, 13, 10]);
      if (idx != -1) {
        final head = _buf.sublist(0, idx);
        _buf.removeRange(0, idx + 4);
        return head;
      }
      if (_buf.length > 65536) {
        throw const HttpException('HTTP header section too large');
      }
      if (!await _fill()) {
        return null;
      }
    }
  }

  Future<Uint8List> readExact(int length) async {
    while (_buf.length < length) {
      if (!await _fill()) break;
    }
    final take = length < _buf.length ? length : _buf.length;
    final out = Uint8List.fromList(_buf.sublist(0, take));
    _buf.removeRange(0, take);
    return out;
  }

  Future<Uint8List> readChunkedBody() async {
    final out = BytesBuilder(copy: false);
    while (true) {
      final line = await _readLine();
      if (line == null) break;
      final sizeStr = line.split(';').first.trim();
      if (sizeStr.isEmpty) continue;
      final size = int.tryParse(sizeStr, radix: 16);
      if (size == null) {
        throw FormatException('Invalid chunk size: $sizeStr');
      }
      if (size == 0) {
        // Consume optional trailers until empty line.
        while (true) {
          final trailer = await _readLine();
          if (trailer == null || trailer.isEmpty) break;
        }
        break;
      }
      final chunk = await readExact(size);
      out.add(chunk);
      await _readLine(); // trailing CRLF
    }
    return out.takeBytes();
  }

  Future<String?> _readLine() async {
    while (true) {
      final idx = CealerLoginProxy._indexOfBytes(_buf, const [13, 10]);
      if (idx != -1) {
        final line = ascii.decode(_buf.sublist(0, idx));
        _buf.removeRange(0, idx + 2);
        return line;
      }
      if (!await _fill()) {
        if (_buf.isEmpty) return null;
        final line = ascii.decode(_buf);
        _buf.clear();
        return line;
      }
    }
  }

  Future<Uint8List> readAll() async {
    while (await _fill()) {}
    final out = Uint8List.fromList(_buf);
    _buf.clear();
    return out;
  }
}
