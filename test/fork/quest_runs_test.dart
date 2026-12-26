// Fork feature test:
//  The user's own run count per quest, kept from the HTTPS import
//
// Run: flutter test test/fork --dart-define=APP_PATH=/path/to/app/data
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/models/models.dart';

import '../test_init.dart';

void main() async {
  await initiateForTest(loadData: false);

  test('run counts survive a save and load', () {
    final user = User(questRuns: {94000196: 999});
    final loaded = User.fromJson(Map<String, dynamic>.from(jsonDecode(jsonEncode(user.toJson()))));
    expect(loaded.questRuns, {94000196: 999});
  });

  test('a save from before run counts were kept loads with none', () {
    final json = User().toJson()..remove('questRuns');
    expect(User.fromJson(json).questRuns, isEmpty);
  });
}
