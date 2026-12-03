import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:youtube_music_player_dart/src/api/youtube_music_api.dart';

void main() {
  test('o primeiro home() usa a sessão restaurada', () async {
    final requests = <http.Request>[];
    final httpClient = MockClient((request) async {
      requests.add(request);
      return http.Response(
        jsonEncode({'contents': <String, dynamic>{}}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final api = YouTubeMusicApi(httpClient: httpClient);

    // Simula o que main() faz antes de montar o AppShell.
    api.applySession(
      cookies: 'SAPISID=abc123; __Secure-3PAPISID=def456',
      visitorData: 'visitor',
      brandAccountId: '104463538996161958726',
      authUser: 0,
      language: 'pt',
      region: 'BR',
    );

    expect(api.isAuthenticated, isTrue);

    await api.home();

    expect(requests, isNotEmpty);
    final request = requests.first;
    expect(request.headers['Cookie'], contains('SAPISID=abc123'));
    expect(request.headers['X-Goog-PageId'], '104463538996161958726');
    expect(request.headers['X-Goog-Visitor-Id'], 'visitor');
  });
}
