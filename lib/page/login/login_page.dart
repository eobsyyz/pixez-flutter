/*
 * Copyright (C) 2020. by perol_notsf, All rights reserved
 *
 * This program is free software: you can redistribute it and/or modify it under
 * the terms of the GNU General Public License as published by the Free Software
 * Foundation, either version 3 of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT ANY
 * WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program. If not, see <http://www.gnu.org/licenses/>.
 *
 */

import 'dart:io';

import 'package:bot_toast/bot_toast.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pixez/custom_tab_plugin.dart';
import 'package:pixez/er/hoster.dart';
import 'package:pixez/er/leader.dart';
import 'package:pixez/i18n.dart';
import 'package:pixez/main.dart';
import 'package:pixez/models/account.dart';
import 'package:pixez/net/cealer_login_proxy.dart';
import 'package:pixez/network/oauth_client.dart';
import 'package:pixez/page/about/about_page.dart';
import 'package:pixez/page/hello/setting/setting_quality_page.dart';
import 'package:pixez/page/login/token_page.dart';
import 'package:pixez/page/webview/webview_page.dart';
import 'package:pixez/weiss_plugin.dart';
import 'package:url_launcher/url_launcher_string.dart';

class LoginPage extends StatefulWidget {
  @override
  _LoginPageState createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  TextEditingController userNameController = TextEditingController();
  TextEditingController passWordController = TextEditingController();

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    userNameController.dispose();
    passWordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      bottomNavigationBar: BottomAppBar(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            IconButton(
              icon: Icon(Icons.settings),
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (context) => SettingQualityPage()),
                );
              },
            ),
            IconButton(
              icon: Icon(Icons.message),
              onPressed: () {
                Navigator.of(
                  context,
                ).push(MaterialPageRoute(builder: (context) => AboutPage()));
              },
            ),
          ],
        ),
      ),
      appBar: AppBar(elevation: 0.0, backgroundColor: Colors.transparent),
      extendBody: true,
      extendBodyBehindAppBar: true,
      body: Builder(
        builder: (context) {
          return _buildBody(context);
        },
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    return Container(
      child: Padding(
        padding: EdgeInsets.only(top: MediaQuery.of(context).padding.top),
        child: SingleChildScrollView(
          padding: EdgeInsets.all(0),
          child: Column(
            children: <Widget>[
              Container(height: 20),
              Image.asset('assets/images/icon.png', height: 80, width: 80),
              Padding(
                padding: EdgeInsets.only(bottom: 20),
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 20),
                  child: Container(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SizedBox(height: 10),
                        FilledButton(
                          child: Text(I18n.of(context).login),
                          onPressed: () async {
                            try {
                              String url =
                                  await OAuthClient.generateWebviewUrl();
                              await _launch(url);
                            } catch (e) {
                              BotToast.showText(text: e.toString());
                            }
                          },
                        ),
                        SizedBox(height: 4),
                        FilledButton(
                          onPressed: () async {
                            try {
                              String url = await OAuthClient.generateWebviewUrl(
                                create: true,
                              );
                              await _launch(url);
                            } catch (e) {
                              BotToast.showText(text: e.toString());
                            }
                          },
                          child: Text(I18n.of(context).dont_have_account),
                        ),
                        SizedBox(height: 4),
                        OutlinedButton(
                          onPressed: () async {
                            await showDialog(
                              context: context,
                              builder: (context) => TokenPage(),
                            );
                          },
                          child: Text("Token"),
                        ),
                        if (Platform.isAndroid) ...[
                          SizedBox(height: 4),
                          TextButton(
                            onPressed: _showCealerRuleDialog,
                            child: Text("直连规则 (伪造 SNI / IP)"),
                          ),
                        ],
                        SizedBox(height: 4),
                        TextButton(
                          child: Text(I18n.of(context).terms),
                          onPressed: () async {
                            final url =
                                'https://www.pixiv.net/terms/?page=term';
                            try {
                              await launchUrlString(url);
                            } catch (e) {}
                          },
                        ),
                      ],
                      mainAxisAlignment: MainAxisAlignment.start,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showCealerRuleDialog() async {
    final sniCtrl = TextEditingController(
      text: Hoster.customFakeSni() ?? Hoster.defaultPixivSni(),
    );
    final pixivIpCtrl = TextEditingController(
      text: Hoster.customPixivIp() ?? Hoster.defaultPixivIp(),
    );
    final pximgSniCtrl = TextEditingController(
      text: Hoster.customPximgSni() ?? Hoster.defaultPximgSni(),
    );
    final pximgIpCtrl = TextEditingController(
      text: Hoster.customPximgIp() ?? Hoster.defaultPximgIp(),
    );

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('免翻直连规则 (Sheas Cealer)'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '留空伪造 SNI 时将自动使用 ECH 加密 SNI / 空 SNI 直连。'
                '填写后将效仿 Sheas Cealer 发送伪造 SNI 并保留真实 Host。',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: sniCtrl,
                decoration: const InputDecoration(
                  labelText: 'Pixiv 伪造 SNI（可留空）',
                  hintText: '例如：cloudflare-ech.com',
                ),
              ),
              TextField(
                controller: pixivIpCtrl,
                decoration: const InputDecoration(
                  labelText: 'Pixiv 直连 IP',
                  hintText: '例如：104.18.10.118 或 210.140.139.155',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: pximgSniCtrl,
                decoration: const InputDecoration(
                  labelText: 'Pximg 伪造 SNI（可留空）',
                ),
              ),
              TextField(
                controller: pximgIpCtrl,
                decoration: const InputDecoration(
                  labelText: 'Pximg 直连 IP',
                  hintText: '例如：210.140.139.133',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Hoster.clearCealerOverrides();
              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
              BotToast.showText(text: '已恢复默认直连规则');
            },
            child: const Text('恢复默认'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(I18n.of(context).cancel),
          ),
          FilledButton(
            onPressed: () async {
              await Hoster.saveCealerOverrides(
                fakeSni: sniCtrl.text,
                pixivIp: pixivIpCtrl.text,
                pximgSni: pximgSniCtrl.text,
                pximgIp: pximgIpCtrl.text,
              );
              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
              BotToast.showText(text: '直连规则已保存');
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    sniCtrl.dispose();
    pixivIpCtrl.dispose();
    pximgSniCtrl.dispose();
    pximgIpCtrl.dispose();
  }

  Future<void> _completeDirectLogin(String callbackUrl) async {
    final uri = Uri.parse(callbackUrl);
    final code = uri.queryParameters['code'];
    if (code == null || code.isEmpty) {
      throw const FormatException('登录回调中缺少 code 参数');
    }

    BotToast.showText(text: '正在换取登录凭证...');
    Map<String, dynamic> tokenJson;
    try {
      final response = await oAuthClient.code2Token(code);
      tokenJson = response.data is Map<String, dynamic>
          ? response.data as Map<String, dynamic>
          : Map<String, dynamic>.from(response.data as Map);
    } catch (_) {
      tokenJson = await CealerLoginProxy.exchangeCodeFallback(code);
    }

    final accountResponse = Account.fromJson(tokenJson).response;
    final user = accountResponse.user;
    final accountProvider = AccountProvider();
    await accountProvider.open();
    final accountPersist = AccountPersist(
      userId: user.id,
      userImage: user.profileImageUrls.px170x170,
      accessToken: accountResponse.accessToken,
      refreshToken: accountResponse.refreshToken,
      deviceToken: '',
      passWord: 'no more',
      name: user.name,
      account: user.account,
      mailAddress: user.mailAddress,
      isPremium: user.isPremium ? 1 : 0,
      xRestrict: user.xRestrict,
      isMailAuthorized: user.isMailAuthorized ? 1 : 0,
    );
    await accountProvider.insert(accountPersist);
    await accountStore.fetch();
    BotToast.showText(text: 'Login Success');
    if (mounted) {
      await Leader.pushUntilHome(context);
    }
  }

  _launch(url) async {
    if (Platform.isIOS || Platform.isAndroid) {
      try {
        final callbackUrl = await CealerLoginProxy.openDirectAuthWebView(url);
        if (callbackUrl != null && callbackUrl.startsWith('pixiv://')) {
          await _completeDirectLogin(callbackUrl);
        }
      } catch (e) {
        BotToast.showText(text: e.toString());
      }
      return;
    }
    if (Platform.isMacOS) {
      try {
        CustomTabPlugin.launch(url);
      } catch (e) {
        BotToast.showText(text: e.toString());
      }
      return;
    }
    if (userSetting.oauthNetworkMode.usesCompatibleConnection) {
      await WeissPlugin.start();
      await WeissPlugin.proxy();
      Leader.push(context, WebViewPage(url: url));
    } else {
      try {
        CustomTabPlugin.launch(url);
      } catch (e) {
        BotToast.showText(text: e.toString());
      }
    }
  }
}
