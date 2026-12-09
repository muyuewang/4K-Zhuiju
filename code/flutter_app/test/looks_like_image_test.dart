/// 「换回来的地址其实是图片」这条判据。
///
/// 背景（2026-12-09 用户反馈）：kanju 网页上《现在就出发 第4季》能播，
/// App 点进同一集只得到「网络异常，请重试」。
///
/// App 自己的 `[PLAY]` 日志给出了答案：
///   src=1080P-官方V url=https://p6-volc-community-sign.byteimg.com/…/xxx.jpg~tplv-…-image.image?…
/// 站方对 `1080P-官方V` / `1080P-官方Z` 换票返回的是**封面图**，而同一响应
/// 里 `url_kind` 仍写着 `"mp4"`；网页端默认选的 `1080P-官方S` 才是真视频。
///
/// 这里只钉判据本身：宁可漏判（交给播放器报错），不可误判 ——
/// 把一个正常的 m3u8/mp4 地址当成图片，等于把能播的线路判死。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/models.dart';

void main() {
  group('图片地址识别', () {
    test('实测踩到的那三条都是图片', () {
      const urls = [
        // 1080P-官方V：字节社区 CDN + 图片处理串
        'https://p6-volc-community-sign.byteimg.com/tos-cn-i-tlddhu82om/'
            '15b50a232f8943f9b049ec50d367c01c.jpg~tplv-tlddhu82om-image.image'
            '?=&rk3s=8031ce6d&x-expires=1796899105&x-signature=pMt4wVps',
        // 1080P-官方Z：另一套图片域名与处理串
        'https://p9-heycan-sign.byteimg.com/tos-cn-i-3jr8j4ixpe/'
            '74309d2b22804575b00d25d3172a74f1~tplv-q356p4ooq1-image.image'
            '?rk3s=1aee4fd7&x-expires=1796821363',
        // 普通图片后缀
        'https://cdn.example.com/cover/abc.png',
      ];
      for (final u in urls) {
        expect(looksLikeImageUrl(u), isTrue, reason: u);
      }
    });

    test('真视频地址一个都不能误判', () {
      const urls = [
        'https://lf3-csp-sign.bytetos.com/tos-cn-v-5f73e7/ocCBvCyHVnaD5PiDo7O1f6'
            'fXaKAF86EqgIoI5q?x-expires=1796821362&x-signature=Eqlq',
        'https://hn.bfvvs.com/play/b2kGK8Ad/index.m3u8',
        'https://110.42.52.12/doapi/m3u8/U0NEMuLlKq-mL1fsLidFN9EoGqRlVfKcJ3WR'
            '?auth_key=1792733408151693775.m3u8',
        'https://v3-xg-aweme-vod.bdxiguavod.com/1e9d7ac4593cbf529f210166c39f36ca'
            '/6b1950e5/video/tos/cn/tos-cn-v-672a0a/oc5IgErqpQVQqJ0fJAmptO2V4Q',
        'https://play.xluuss.com/play/erkgApEa/index.m3u8',
      ];
      for (final u in urls) {
        expect(looksLikeImageUrl(u), isFalse, reason: u);
      }
    });

    test('域名里带 jpg 字样不算（只看路径扩展名）', () {
      // 这条容易被写错的实现误伤：`/\/[^/]*\.jpg/` 会命中域名或目录名
      expect(
        looksLikeImageUrl('https://jpg-cdn.example.com/v/index.m3u8'),
        isFalse,
      );
      // query 里带 jpg 也不算 —— 有的源会回传文件名作参数
      expect(
        looksLikeImageUrl('https://a.example.com/v?id=1&name=x.jpg'),
        isFalse,
      );
    });

    test('空串不炸', () {
      expect(looksLikeImageUrl(''), isFalse);
    });
  });
}
