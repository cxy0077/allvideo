import 'dart:typed_data';

/// 纯 Dart AES-128 解密 —— HLS `#EXT-X-KEY:METHOD=AES-128` 的分片解密用
/// (离线缓存把密文分片还原成明文 TS)。只做解密不做加密:本 App 没有
/// 加密需求。实现按 FIPS-197;正确性由 NIST 官方测试向量盯死
/// (见 test/aes128_test.dart),任何一处表/轮函数写错都会被测试当场抓住。
///
/// S 盒不抄 256 个常数,而是按定义现场算(GF(2^8) 乘法逆 + 仿射变换):
/// 少 512 个手抄十六进制数,就少一个抄错位的机会。
class Aes128 {
  Aes128(List<int> key) {
    if (key.length != 16) {
      throw ArgumentError('AES-128 密钥必须 16 字节,拿到 ${key.length}');
    }
    _expandKey(key);
  }

  /// 44 个 32-bit 轮密钥字。
  final List<int> _w = List<int>.filled(44, 0);

  void _expandKey(List<int> key) {
    for (var i = 0; i < 4; i++) {
      _w[i] = (key[4 * i] << 24) |
          (key[4 * i + 1] << 16) |
          (key[4 * i + 2] << 8) |
          key[4 * i + 3];
    }
    var rcon = 1;
    for (var i = 4; i < 44; i++) {
      var t = _w[i - 1];
      if (i % 4 == 0) {
        // RotWord + SubWord + 轮常数
        t = _rotl32(t, 8);
        t = (_sbox[(t >> 24) & 0xff] << 24) |
            (_sbox[(t >> 16) & 0xff] << 16) |
            (_sbox[(t >> 8) & 0xff] << 8) |
            _sbox[t & 0xff];
        t ^= rcon << 24;
        rcon = _xtime(rcon);
      }
      _w[i] = _w[i - 4] ^ t;
    }
  }

  /// CBC 解密 + PKCS7 去垫。data 长度必须是 16 的倍数;iv 16 字节。
  /// 垫格式不对就原样返回(HLS 分片是整 TS 包流,极端情况宁可多几字节
  /// 也不能把流截断)。
  Uint8List decryptCbc(List<int> data, List<int> iv) {
    if (data.isEmpty || data.length % 16 != 0) {
      throw ArgumentError('密文长度必须是 16 的倍数,拿到 ${data.length}');
    }
    if (iv.length != 16) {
      throw ArgumentError('IV 必须 16 字节');
    }
    final out = Uint8List(data.length);
    final prev = Uint8List.fromList(iv);
    final block = Uint8List(16);
    final plain = Uint8List(16);
    for (var off = 0; off < data.length; off += 16) {
      for (var i = 0; i < 16; i++) {
        block[i] = data[off + i];
      }
      _decryptBlock(block, plain);
      for (var i = 0; i < 16; i++) {
        out[off + i] = plain[i] ^ prev[i];
      }
      for (var i = 0; i < 16; i++) {
        prev[i] = data[off + i];
      }
    }
    // PKCS7:最后 n 字节都等于 n(1..16)
    final pad = out[out.length - 1];
    if (pad >= 1 && pad <= 16) {
      var ok = true;
      for (var i = out.length - pad; i < out.length; i++) {
        if (out[i] != pad) {
          ok = false;
          break;
        }
      }
      if (ok) return Uint8List.sublistView(out, 0, out.length - pad);
    }
    return out;
  }

  /// 单块解密(FIPS-197 InvCipher)。输出写进 [out],不分配新对象。
  /// 轮密钥从**最后一轮往前**用:先加 round 10 的密钥,收尾加 round 0 ——
  /// 方向反了整个解密就是乱的(NIST 测试向量盯死这条)。
  void _decryptBlock(Uint8List b, Uint8List out) {
    // 输入按列填 state:b[4c + r] = s[r][c],直接在字节数组上做,
    // 移位用下标换算,不搬动内存。
    _addRoundKey(b, 10);
    for (var round = 9; round >= 1; round--) {
      _invShiftRows(b);
      _invSubBytes(b);
      _addRoundKey(b, round);
      _invMixColumns(b);
    }
    _invShiftRows(b);
    _invSubBytes(b);
    _addRoundKey(b, 0);
    for (var i = 0; i < 16; i++) {
      out[i] = b[i];
    }
  }

  /// b[4c + r] ^= 轮密钥第 round 轮、第 c 列的第 r 字节。
  void _addRoundKey(Uint8List b, int round) {
    for (var c = 0; c < 4; c++) {
      final word = _w[4 * round + c];
      for (var r = 0; r < 4; r++) {
        b[4 * c + r] ^= (word >> (24 - 8 * r)) & 0xff;
      }
    }
  }

  /// 行循环右移 r 位(加密 ShiftRows 是左移,逆运算):s'[r][c] = s[r][(c - r) % 4]。
  void _invShiftRows(Uint8List b) {
    final src = Uint8List.fromList(b);
    for (var r = 1; r < 4; r++) {
      for (var c = 0; c < 4; c++) {
        b[4 * c + r] = src[4 * ((c + 4 - r) % 4) + r];
      }
    }
  }

  void _invSubBytes(Uint8List b) {
    for (var i = 0; i < 16; i++) {
      b[i] = _invSbox[b[i]];
    }
  }

  /// 列混淆逆运算(系数 14/11/13/9)。
  void _invMixColumns(Uint8List b) {
    for (var c = 0; c < 4; c++) {
      final o = 4 * c;
      final a0 = b[o], a1 = b[o + 1], a2 = b[o + 2], a3 = b[o + 3];
      b[o] = _mul(a0, 14) ^ _mul(a1, 11) ^ _mul(a2, 13) ^ _mul(a3, 9);
      b[o + 1] = _mul(a0, 9) ^ _mul(a1, 14) ^ _mul(a2, 11) ^ _mul(a3, 13);
      b[o + 2] = _mul(a0, 13) ^ _mul(a1, 9) ^ _mul(a2, 14) ^ _mul(a3, 11);
      b[o + 3] = _mul(a0, 11) ^ _mul(a1, 13) ^ _mul(a2, 9) ^ _mul(a3, 14);
    }
  }

  // ------------------------------------------------------------- GF(2^8) 数学

  static int _mul(int a, int b) {
    var r = 0;
    while (b != 0) {
      if (b & 1 == 1) r ^= a;
      final hi = a & 0x80;
      a = (a << 1) & 0xff;
      if (hi != 0) a ^= 0x1b;
      b >>= 1;
    }
    return r;
  }

  static int _xtime(int a) => _mul(a, 2);

  static int _rotl32(int v, int n) => ((v << n) | (v >>> (32 - n))) & 0xffffffff;

  // --------------------------------------------------------------- S 盒

  /// 按定义现场算的 S 盒:GF(2^8) 乘法逆 + 仿射变换。
  static final List<int> _sbox = _buildSbox();
  static final List<int> _invSbox = _buildInvSbox();

  static List<int> _buildSbox() {
    final s = List<int>.filled(256, 0);
    for (var x = 0; x < 256; x++) {
      final inv = x == 0 ? 0 : _pow(x, 254); // a^254 = a^-1 (GF(2^8) 阶 255)
      final v = inv ^
          _rotl8(inv, 1) ^
          _rotl8(inv, 2) ^
          _rotl8(inv, 3) ^
          _rotl8(inv, 4) ^
          0x63;
      s[x] = v;
    }
    return s;
  }

  static List<int> _buildInvSbox() {
    final inv = List<int>.filled(256, 0);
    for (var x = 0; x < 256; x++) {
      inv[_sbox[x]] = x;
    }
    return inv;
  }

  static int _pow(int a, int n) {
    var r = 1;
    while (n > 0) {
      if (n & 1 == 1) r = _mul(r, a);
      a = _mul(a, a);
      n >>= 1;
    }
    return r;
  }

  static int _rotl8(int v, int n) => ((v << n) | (v >> (8 - n))) & 0xff;
}
