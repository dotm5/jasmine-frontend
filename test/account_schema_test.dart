import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/basic/entities.dart';

void main() {
  test('account accepts mixed v1.8.2 fields and preserves badge data', () {
    final user = SelfInfo.fromJson({
      'uid': '42',
      'username': 'fixture',
      'email': null,
      'emailverified': 1,
      'coin': '9.0',
      'album_favorites': '3',
      'level': '4',
      'nextLevelExp': '123',
      'exp': 20,
      'expPercent': '16.25',
      'badges': [
        {'id': 3},
        'new',
      ],
    });
    expect(user.uid, 42);
    expect(user.username, 'fixture');
    expect(user.emailverified, '1');
    expect(user.email, isEmpty);
    expect(user.coin, 9);
    expect(user.albumFavorites, 3);
    expect(user.level, 4);
    expect(user.nextLevelExp, 123);
    expect(user.exp, '20');
    expect(user.expPercent, 16.25);
    expect(user.badges.last, 'new');
    expect(SelfInfo.fromJson(user.toJson()).toJson(), user.toJson());
  });

  test('pre-login tolerates absent and non-finite profile values', () {
    final account =
        PreLoginResponse.fromJson({
          'pre_set': true,
          'pre_login': true,
          'self_info': {
            'uid': 42,
            'coin': 'NaN',
            'expPercent': 'Infinity',
            'badges': {},
          },
        }).selfInfo!;
    expect(account.coin, 0);
    expect(account.expPercent, 0);
    expect(account.badges, isEmpty);
  });

  test('missing or malformed identity cannot create a signed-in user', () {
    for (final uid in [null, '', 'unknown', 0, -1, 1.5]) {
      expect(() => SelfInfo.fromJson({'uid': uid}), throwsFormatException);
    }
  });
}
