import 'package:flutter_test/flutter_test.dart';

import 'package:allvideo/core/aes128.dart';

/// NIST FIPS-197 附录 B 的 AES-128 已知答案(KAT):
/// key = 000102…0f,plaintext = 00112233…ff,ciphertext = 69c4e0d8…c55a。
/// S 盒/密钥扩展/十轮结构任何一处写错,这个测试当场红。
/// CBC 的正确性用「IV=0 时第一块等于 ECB 解密」这个性质连带覆盖。
void main() {
  final key = List<int>.generate(16, (i) => i);
  const cipherHex = '69c4e0d86a7b0430d8cdb78070b4c55a';
  const plainHex = '00112233445566778899aabbccddeeff';

  test('FIPS-197 单块解密 KAT(IV=0 时 CBC 第一块 = ECB 解密)', () {
    final aes = Aes128(key);
    final out = aes.decryptCbc(hexToBytes(cipherHex), List<int>.filled(16, 0));
    expect(toHex(out), plainHex);
  });

  test('CBC 链接:第二块 = ECB 解密 ^ 前一密文块', () {
    final aes = Aes128(key);
    final c = hexToBytes(cipherHex);
    final p = hexToBytes(plainHex);
    final out = aes.decryptCbc([...c, ...c], List<int>.filled(16, 0));
    expect(toHex(out.sublist(0, 16)), plainHex);
    final second = <int>[
      for (var i = 0; i < 16; i++) p[i] ^ c[i],
    ];
    expect(toHex(out.sublist(16, 32)), toHex(second));
  });

  test('IV 非 0 时第一块整体异或 IV', () {
    final aes = Aes128(key);
    final c = hexToBytes(cipherHex);
    final iv = List<int>.generate(16, (i) => i + 1);
    final out = aes.decryptCbc(c, iv);
    final p = hexToBytes(plainHex);
    final expected = <int>[
      for (var i = 0; i < 16; i++) p[i] ^ iv[i],
    ];
    expect(toHex(out), toHex(expected));
  });

  test('密文长度不是 16 的倍数要抛', () {
    final aes = Aes128(key);
    expect(() => aes.decryptCbc([1, 2, 3], List<int>.filled(16, 0)),
        throwsArgumentError);
  });

  test('密钥长度不对要抛', () {
    expect(() => Aes128(List<int>.filled(15, 0)), throwsArgumentError);
  });
}

List<int> hexToBytes(String hex) {
  final out = <int>[];
  for (var i = 0; i < hex.length; i += 2) {
    out.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out;
}

String toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
