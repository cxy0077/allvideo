import 'package:flutter_test/flutter_test.dart';

import 'package:allvideo/data/source_health.dart';

/// 健康度纯逻辑:计数、均值滚动、30 次后的减半衰减、人话文案。
void main() {
  test('首次记录:计数从 0 开始,均值 = 本次耗时', () {
    const prev = SourceHealth(ok: 0, fail: 0, avgMs: 0, lastAt: 0);
    final h = SourceHealthStore.merge(prev, ok: true, elapsedMs: 1200);
    expect(h.ok, 1);
    expect(h.fail, 0);
    expect(h.avgMs, 1200);
  });

  test('均值滚动:两次记录后是加权平均', () {
    const prev = SourceHealth(ok: 1, fail: 0, avgMs: 1000, lastAt: 0);
    final h = SourceHealthStore.merge(prev, ok: true, elapsedMs: 2000);
    expect(h.ok, 2);
    expect(h.avgMs, 1500);
  });

  test('失败计数与成功率', () {
    var h = const SourceHealth(ok: 0, fail: 0, avgMs: 0, lastAt: 0);
    h = SourceHealthStore.merge(h, ok: false, elapsedMs: 500);
    h = SourceHealthStore.merge(h, ok: false, elapsedMs: 500);
    h = SourceHealthStore.merge(h, ok: true, elapsedMs: 500);
    expect(h.ok, 1);
    expect(h.fail, 2);
    expect(h.okRate, closeTo(1 / 3, 1e-9));
  });

  test('总量过 30 触发减半衰减:老历史淡出', () {
    // 30 次全成功 + 1 次:先减半成 15,再 +1 = 16 成功
    const prev = SourceHealth(ok: 30, fail: 0, avgMs: 800, lastAt: 0);
    final h = SourceHealthStore.merge(prev, ok: true, elapsedMs: 800);
    expect(h.ok, 16);
    expect(h.fail, 0);
  });

  test('衰减对 ok/fail 同时生效', () {
    const prev = SourceHealth(ok: 20, fail: 10, avgMs: 800, lastAt: 0);
    final h = SourceHealthStore.merge(prev, ok: false, elapsedMs: 800);
    expect(h.ok, 10);
    expect(h.fail, 6);
  });

  test('label:还没用过/全成功/全失败/混合', () {
    expect(const SourceHealth(ok: 0, fail: 0, avgMs: 0, lastAt: 0).label, '还没用过');
    expect(const SourceHealth(ok: 5, fail: 0, avgMs: 1200, lastAt: 0).label,
        '近 5 次全成功 · 平均 1.2s');
    expect(const SourceHealth(ok: 0, fail: 4, avgMs: 900, lastAt: 0).label, '近 4 次全失败');
    expect(
        const SourceHealth(ok: 9, fail: 1, avgMs: 2500, lastAt: 0).label,
        contains('90%'));
  });
}
