import 'dart:collection';

import 'package:lpinyin/lpinyin.dart';

/// 拼音工具类，用于解决中文字符串按首字母拼音排序的问题
class PinyinUtils {
  static const int _maxCacheEntries = 5000;
  static final LinkedHashMap<String, String> _pinyinCache = LinkedHashMap();

  /// 获取字符串的拼音排序 Key（转为小写、无声调）
  static String getPinyinSortKey(String input) {
    if (input.isEmpty) return '';
    final cached = _pinyinCache.remove(input);
    if (cached != null) {
      _pinyinCache[input] = cached;
      return cached;
    }
    String computed;
    try {
      final pinyin = PinyinHelper.getPinyinE(
        input,
        separator: '',
        defPinyin: '',
        format: PinyinFormat.WITHOUT_TONE,
      );
      computed = pinyin.toLowerCase();
    } catch (_) {
      computed = input.toLowerCase();
    }
    _pinyinCache[input] = computed;
    while (_pinyinCache.length > _maxCacheEntries) {
      _pinyinCache.remove(_pinyinCache.keys.first);
    }
    return computed;
  }

  /// 按拼音顺序比较两个字符串
  /// 优先比较拼音 Key，拼音相同（如多音字或同音字）时按原字符串兜底比较
  static int comparePinyin(String a, String b) {
    final keyA = getPinyinSortKey(a);
    final keyB = getPinyinSortKey(b);
    final cmp = keyA.compareTo(keyB);
    if (cmp != 0) return cmp;
    return a.compareTo(b);
  }
}
