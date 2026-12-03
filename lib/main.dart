import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'src/api/youtube_music_api.dart';
import 'src/auth/session_store.dart';
import 'src/player/audio_handler.dart';
import 'src/player/player_controller.dart';
import 'src/state/settings_store.dart';
import 'src/ui/app_shell.dart';
import 'src/ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Monta tudo com os valores padrão e chama runApp imediatamente.
  // No Linux o runner nativo só exibe a janela quando o Flutter desenha o
  // primeiro frame: qualquer await antes do runApp deixa o app sem janela.
  final settings = SettingsStore();
  final session = SessionStore();
  final api = YouTubeMusicApi();
  // Cookies are applied after `session.load()` in `_prepare` (and on
  // login/logout); `session.cookies` is still null at construction time.
  final handler = MusicAudioHandler();
  final player = PlayerController(
    handler: handler,
    api: api,
    settings: settings,
  );

  // Só monta o AppShell depois que as preferências e a sessão salva forem
  // aplicadas ao cliente da API. Assim o primeiro pedido do feed já vai
  // autenticado, em vez de buscar o feed anônimo e só atualizar no reload.
  final ready = _prepare(settings, session, api, handler);

  runApp(MusicApp(
    api: api,
    session: session,
    settings: settings,
    player: player,
    ready: ready,
  ));
}

/// Carrega o estado local e aplica a sessão à API antes do primeiro frame do
/// feed. Rede e áudio continuam em segundo plano, sem segurar a interface.
Future<void> _prepare(
  SettingsStore settings,
  SessionStore session,
  YouTubeMusicApi api,
  MusicAudioHandler handler,
) async {
  try {
    await settings.load();
  } catch (error) {
    debugPrint('Falha ao carregar as configurações: $error');
  }

  try {
    // Reaplica as preferências lidas do disco no motor de áudio.
    handler.updateSkipSettings(
      skipAds: settings.skipAds,
      skipIntros: settings.skipIntros,
      skipSponsor: settings.skipSponsor,
      categories: settings.sponsorCategories,
      fixedIntroSeconds: settings.fixedIntroSeconds,
      quality: settings.quality,
    );
  } catch (error) {
    debugPrint('Falha ao aplicar as preferências de áudio: $error');
  }

  try {
    await session.load();
  } catch (error) {
    debugPrint('Falha ao restaurar a sessão: $error');
  }

  // Hand the restored session to the stream resolver too: age-restricted /
  // login-required tracks need an authenticated `Cookie`, not just the API.
  handler.setSession(
    cookies: session.cookies,
    visitorData: session.visitorData,
    brandAccountId: session.brandAccountId,
    authUser: session.authUser,
  );

  // Síncrono: cookies, conta de marca, idioma e região já ficam no cliente
  // antes de qualquer requisição do feed.
  api.applySession(
    cookies: session.cookies,
    visitorData: session.visitorData,
    brandAccountId: session.brandAccountId,
    authUser: session.authUser,
    language: settings.language,
    region: settings.region,
  );

  // A partir daqui a UI já pode carregar o feed; o restante é opcional e não
  // deve atrasar o primeiro conteúdo.
  unawaited(_initializeBackground(session, api, handler));
}

Future<void> _initializeBackground(
  SessionStore session,
  YouTubeMusicApi api,
  MusicAudioHandler handler,
) async {
  try {
    await api.refreshSession();
  } catch (error) {
    debugPrint('Falha ao atualizar a sessão: $error');
  }

  try {
    await initAudioService(
      cookies: session.cookies,
      visitorData: session.visitorData,
      brandAccountId: session.brandAccountId,
      authUser: session.authUser,
      handler: handler,
    );
  } catch (error) {
    debugPrint('Falha ao iniciar o serviço de áudio: $error');
    await handler.initialize();
  }
}

class MusicApp extends StatelessWidget {
  const MusicApp({
    super.key,
    required this.api,
    required this.session,
    required this.settings,
    required this.player,
    required this.ready,
  });

  final YouTubeMusicApi api;
  final SessionStore session;
  final SettingsStore settings;
  final PlayerController player;
  final Future<void> ready;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<YouTubeMusicApi>.value(value: api),
        ChangeNotifierProvider<SessionStore>.value(value: session),
        ChangeNotifierProvider<SettingsStore>.value(value: settings),
        ChangeNotifierProvider<PlayerController>.value(value: player),
      ],
      child: MaterialApp(
        title: 'YouTube Music',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        home: FutureBuilder<void>(
          future: ready,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const _StartupScreen();
            }
            return const AppShell();
          },
        ),
      ),
    );
  }
}

/// Mostrado apenas enquanto a sessão salva é restaurada (leitura local).
class _StartupScreen extends StatelessWidget {
  const _StartupScreen();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.accent,
              ),
            ),
            SizedBox(height: 16),
            Text(
              'Carregando sua conta…',
              style: TextStyle(color: AppColors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
