import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_music_player_dart/src/player/stream_resolver.dart';

void main() {
  test('setSession applies cookies, visitorData, brand account and authUser', () {
    final r = StreamResolver();

    r.setSession(
      cookies: 'SID=a; SAPISID=b; __Secure-3PAPISID=c',
      visitorData: 'VISITOR',
      brandAccountId: '12345',
      authUser: 2,
    );

    expect(r.cookies, 'SID=a; SAPISID=b; __Secure-3PAPISID=c');
    expect(r.brandAccountId, '12345');
    expect(r.authUser, 2);

    // No session -> fully anonymous.
    r.setSession();
    expect(r.cookies, isNull);
    expect(r.brandAccountId, isNull);
    expect(r.authUser, isNull);
  });

  test('setCookies keeps brand/authUser but clears everything when null', () {
    final r = StreamResolver();
    r.setSession(cookies: 'SID=a', brandAccountId: '99', authUser: 1);

    // Updating just cookies preserves account context.
    r.setCookies('SID=b');
    expect(r.cookies, 'SID=b');
    expect(r.brandAccountId, '99');
    expect(r.authUser, 1);

    // Clearing cookies reverts to anonymous.
    r.setCookies(null);
    expect(r.cookies, isNull);
    expect(r.brandAccountId, isNull);
    expect(r.authUser, isNull);
  });

  test('empty strings are normalized to null', () {
    final r = StreamResolver(cookies: '   ');
    expect(r.cookies, isNull);
    r.setSession(cookies: 'SID=a', brandAccountId: '', authUser: 0);
    expect(r.brandAccountId, isNull);
    expect(r.authUser, 0);
  });
}
