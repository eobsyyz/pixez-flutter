import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:dio_compatibility_layer/dio_compatibility_layer.dart';
import 'package:pixez/component/pixiv_image.dart';
import 'package:pixez/er/lprinter.dart';
import 'package:pixez/er/prefer.dart';
import 'package:pixez/main.dart';
import 'package:pixez/models/onezero_response.dart';
import 'package:rhttp/rhttp.dart' as r;

class Hoster {
  static Map<String, dynamic> _map = Map();
  static Map<String, dynamic> _constMap = {
    "app-api.pixiv.net": "210.140.139.155",
    "oauth.secure.pixiv.net": "210.140.139.155",
    "accounts.pixiv.net": "210.140.139.155",
    "www.pixiv.net": "210.140.139.155",
    "i.pximg.net": "210.140.139.133",
    "s.pximg.net": "210.140.139.133",
    "doh": "doh.dns.sb",
  };
  static Map<String, String> _constSniMap = {
    "pixiv": "",
    "pximg": "",
  };
  static const String CEALER_FAKE_SNI_KEY = 'cealer_fake_sni';
  static const String CEALER_PIXIV_IP_KEY = 'cealer_pixiv_ip';
  static const String CEALER_PXIMG_IP_KEY = 'cealer_pximg_ip';
  static const String CEALER_PXIMG_SNI_KEY = 'cealer_pximg_sni';

  static String? _customFakeSni;
  static String? _customPixivIp;
  static String? _customPximgIp;
  static String? _customPximgSni;

  static Map<String, dynamic> hardMap() {
    return _map.isEmpty ? _constMap : _map;
  }

  static final List<String> QUERY_HOST = [
    ImageHost,
    ImageSHost,
    'app-api.pixiv.net',
    'oauth.secure.pixiv.net',
    'accounts.pixiv.net',
    'www.pixiv.net',
  ];

  static Dio httpClient = Dio(BaseOptions(baseUrl: 'https://1dot1dot1dot1.cloudflare-dns.com'));

  static Future<Dio> createDioClient() async {
    final compatibleClient = await r.RhttpCompatibleClient.create(
      settings: r.ClientSettings(
        dnsSettings: r.DnsSettings.static(
          overrides: {
            "1dot1dot1dot1.cloudflare-dns.com": ['104.16.248.249', '104.16.249.249'],
          },
        ),
        tlsSettings: r.TlsSettings(verifyCertificates: true, sni: false),
      )
    );
    httpClient.httpClientAdapter = ConversionLayerAdapter(compatibleClient);
    return httpClient;
  }

  static Future<void> dnsQueryAll() async {
    for (var key in [ImageHost, ImageSHost]) {
      await dnsQuery(key);
    }
  }

  static Future<void> dnsQueryFetcher() async {
    for (var key in [ImageHost, ImageSHost]) {
      await dnsQuery(key);
    }
  }

  static Future<void> initMap() async {
    try {
      for (var key in QUERY_HOST) {
        final value = Prefer.getString('h_hoster_$key');
        if (value != null) {
          _map[key] = value;
        }
      }
      _customFakeSni = _nonEmptyOrNull(Prefer.getString(CEALER_FAKE_SNI_KEY));
      _customPixivIp = _nonEmptyOrNull(Prefer.getString(CEALER_PIXIV_IP_KEY));
      _customPximgIp = _nonEmptyOrNull(Prefer.getString(CEALER_PXIMG_IP_KEY));
      _customPximgSni = _nonEmptyOrNull(Prefer.getString(CEALER_PXIMG_SNI_KEY));
    } catch (e) {
      LPrinter.d(e);
    }
  }

  static String? _nonEmptyOrNull(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  static Future<void> saveCealerOverrides({
    String? fakeSni,
    String? pixivIp,
    String? pximgIp,
    String? pximgSni,
  }) async {
    _customFakeSni = _nonEmptyOrNull(fakeSni);
    _customPixivIp = _nonEmptyOrNull(pixivIp);
    _customPximgIp = _nonEmptyOrNull(pximgIp);
    _customPximgSni = _nonEmptyOrNull(pximgSni);
    await _persistOrRemove(CEALER_FAKE_SNI_KEY, _customFakeSni);
    await _persistOrRemove(CEALER_PIXIV_IP_KEY, _customPixivIp);
    await _persistOrRemove(CEALER_PXIMG_IP_KEY, _customPximgIp);
    await _persistOrRemove(CEALER_PXIMG_SNI_KEY, _customPximgSni);
  }

  static Future<void> clearCealerOverrides() async {
    await saveCealerOverrides();
  }

  static Future<void> _persistOrRemove(String key, String? value) async {
    if (value == null) {
      await Prefer.remove(key);
    } else {
      await Prefer.setString(key, value);
    }
  }

  static String? customFakeSni() => _customFakeSni;
  static String? customPixivIp() => _customPixivIp;
  static String? customPximgIp() => _customPximgIp;
  static String? customPximgSni() => _customPximgSni;

  static Future<void> dnsQuery(String name) async {
    try {
      await createDioClient();
      Response response = await httpClient.get(
        '/dns-query',
        options: Options(headers: {'accept': 'application/dns-json'}),
        queryParameters: {'name': name},
      );
      OnezeroResponse model = OnezeroResponse.fromJson(
        jsonDecode(response.data),
      );
      final answer = model.answer.toList();
      answer.sort((l, r) => r.ttl.compareTo(l.ttl));
      final host = answer.first.data;
      if (host.contains('.')) {
        final num = host.split('.');
        bool allNum = num.every((element) => int.tryParse(element) != null);
        if (allNum) {
          _map[name] = host;
          Prefer.setString('h_hoster_$name', host);
        }
      }
      LPrinter.d(host);
    } catch (e) {
      LPrinter.d(e);
    }
  }

  static String iPximgNet() {
    if (_customPximgIp != null) return _customPximgIp!;
    final key = "i.pximg.net";
    final result = _map[key];
    if (result == null) return _constMap[key];
    return result;
  }

  static String sPximgNet() {
    if (_customPximgIp != null) return _customPximgIp!;
    final key = "s.pximg.net";
    final result = _map[key];
    if (result == null) return _constMap[key];
    return result;
  }

  static String doh() {
    final key = "doh";
    final result = _map[key];
    if (result == null) return _constMap[key];
    return result;
  }

  static String oauth() {
    if (_customPixivIp != null) return _customPixivIp!;
    final key = "oauth.secure.pixiv.net";
    final result = _map[key];
    if (result == null) return _constMap[key];
    return result;
  }

  static String api() {
    if (_customPixivIp != null) return _customPixivIp!;
    final key = "app-api.pixiv.net";
    final result = _map[key];
    if (result == null) return _constMap[key];
    return result;
  }

  static String accounts() {
    if (_customPixivIp != null) return _customPixivIp!;
    final key = "accounts.pixiv.net";
    final result = _map[key];
    if (result == null) return _constMap[key] ?? api();
    return result;
  }

  static String www() {
    if (_customPixivIp != null) return _customPixivIp!;
    final key = "www.pixiv.net";
    final result = _map[key];
    if (result == null) return _constMap[key] ?? api();
    return result;
  }

  static String ipFor(String host) {
    final h = host.toLowerCase();
    if (h == 'pximg.net' || h.endsWith('.pximg.net')) {
      return h == 's.pximg.net' ? sPximgNet() : iPximgNet();
    }
    if (h == 'accounts.pixiv.net') return accounts();
    if (h == 'www.pixiv.net') return www();
    if (h == 'oauth.secure.pixiv.net') return oauth();
    return api();
  }

  static String sniFor(String host) {
    final h = host.toLowerCase();
    if (h == 'pximg.net' || h.endsWith('.pximg.net')) {
      return _customPximgSni ?? _constSniMap['pximg'] ?? '';
    }
    return _customFakeSni ?? _constSniMap['pixiv'] ?? '';
  }

  static String defaultPixivSni() => _constSniMap['pixiv'] ?? '';
  static String defaultPximgSni() => _constSniMap['pximg'] ?? '';
  static String defaultPixivIp() =>
      (_constMap['accounts.pixiv.net'] ?? _constMap['app-api.pixiv.net'] ?? '')
          .toString();
  static String defaultPximgIp() => (_constMap['i.pximg.net'] ?? '').toString();

  static String host(String url) {
    return splashStore.host;
  }

  static Map<String, String> header({String? url}) {
    Map<String, String> map = {
      "referer": "https://app-api.pixiv.net/",
      "User-Agent": "PixivIOSApp/5.8.0",
    };
    return map;
  }
}
