import 'package:flutter_test/flutter_test.dart';

import 'package:eamax_flutter/services/tanzania_radio_service.dart';
import 'package:eamax_flutter/theme/app_theme.dart';

void main() {
  test('parses radio-tanzania.com station cards cleanly', () {
    const sampleHtml = '''
<div class="scard" data-station-id="35938">
  <div class="scard-art" role="button" data-act="play"
    data-id="35938"
    data-stream-url="http://eu6.fastcast4u.com:5306/;"
    data-stream-id="15067"
    data-title="Clouds FM"
    data-logo="https://cdn.radoxo.com/images/tanzania/clouds-fm.webp?v=1793381956"
    data-meta="Dar es Salaam &middot; 88.5 FM"
    data-href="https://radio-tanzania.com/311-clouds-fm.html">
  </div>
</div>
<div class="scard" data-station-id="35935">
  <div class="scard-art" role="button" data-act="play"
    data-id="35935"
    data-stream-url="https://dreamsiteradiocp2.com/proxy/rmtanzania2?mp=/stream"
    data-stream-id="160043"
    data-title="Radio Maria Tanzania"
    data-logo="https://cdn.radoxo.com/images/tanzania/radio-maria.webp"
    data-meta="Dar es Salaam · 89.1 FM"
    data-href="https://radio-tanzania.com/306-radio-maria.html">
  </div>
</div>
''';

    final stations = TanzaniaRadioService.parseStationsFromHtml(sampleHtml);
    expect(stations.length, 2);

    expect(stations[0].id, '35938');
    expect(stations[0].name, 'Clouds FM');
    expect(stations[0].streamUrl, 'http://eu6.fastcast4u.com:5306/;');
    expect(stations[0].city, 'Dar es Salaam');
    expect(stations[0].frequency, '88.5 FM');

    expect(stations[1].id, '35935');
    expect(stations[1].name, 'Radio Maria Tanzania');
    expect(stations[1].category, 'dini');
    expect(stations[1].frequency, '89.1 FM');
  });

  test('AppNav preserves existing tab indices and supports Radios tab', () {
    expect(AppNav.home, 0);
    expect(AppNav.ratiba, 1);
    expect(AppNav.profile, 2);
    expect(AppNav.channels, 3);
    expect(AppNav.plans, 4);
    expect(AppNav.radios, 5);
    expect(AppNav.normalizeTab(AppNav.radios), AppNav.radios);
    expect(AppNav.normalizeTab(99), AppNav.home);
  });
}
