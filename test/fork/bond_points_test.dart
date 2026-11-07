import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/models/userdata/userdata.dart';

void main() {
  test('SvtStatus keeps exact bond points through json', () {
    final status = SvtStatus(bond: 12, bondValue: 4321000);
    final copy = SvtStatus.fromJson(status.toJson());
    expect(copy.bond, 12);
    expect(copy.bondValue, 4321000);
  });

  test('exact points saved by older fork versions as bondPoints are kept', () {
    expect(SvtStatus.fromJson({'bond': 12, 'bondPoints': 4321000}).bondValue, 4321000);
    expect(SvtStatus.fromJson({'bond': 12, 'bondPoints': null}).bondValue, 0);
    // upstream's field wins once it is saved
    expect(SvtStatus.fromJson({'bond': 12, 'bondValue': 5000000, 'bondPoints': 4321000}).bondValue, 5000000);
  });
}
