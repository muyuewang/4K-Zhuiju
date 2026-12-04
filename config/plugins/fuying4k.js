// 4K路线（福盈解析）插件。
//
// ============================================================
// 这个源和别的源的本质区别：详情给的是「平台播放页」，不是视频地址
// ============================================================
//
// 采集接口 `https://kuyingju.cc/api/fuyingapi.php?fy=4k` 本身是标准
// MacCMS JSON，但 `vod_play_url` 里装的全是平台网页：
//
//     第1集$https://www.bilibili.com/bangumi/play/ep733316
//     第2集$https://v.youku.com/v_show/id_XNjU4NDQ4ODU2OA==.html
//
// 这些地址扔给播放器必然放不出来（是 HTML 页面）。真正的视频地址要靠
// 同一个文件的另一个接口现算：
//
//     GET /api/fuyingapi.php?fy=4k&url=<播放页地址>
//     → {"code":200,"url":"https://…/index.m3u8","type":"m3u8",
//        "quality":"臻彩视听MAX 4K 60帧","msg":"解析成功"}
//
// 所以清单里配了 `resolve`，宿主在用户点播放时把 `{url}` 换成
// `video.path`（也就是这里的播放页地址）再发一次。脚本只负责
// 「把应答里的 url 摘出来」。
//
// 这也是为什么本源的每一集 `url` 都是网页地址：它不是给播放器用的，
// 它是给解析接口用的**入参**。`needsResolve` 由清单的 resolve 自动置真，
// 不会有人拿它去直接播放。
//
// ============================================================
// 实测要点（2026-12-04）
// ============================================================
//
// 1. **解析结果是带签名、会过期的临时地址**。每次点播放都要重新解析，
//    缓存下来第二天必然 403。宿主本来也不缓存，无需特殊处理。
//
// 2. **上游是「边解析边缓存」的，第一次打某一集常常失败**：
//    返回 `code:404`、`msg:"拿不到 m3u8：headers 梯子全试过了都没成功"`，
//    耗时 12~20 秒。隔几秒重试同一集就成功了。这不是线路坏了，
//    用户重试一次即可，所以这里把这句话翻译成能指导动作的提示。
//
// 3. **画质按平台差异巨大**：腾讯/芒果常见 4K（臻彩视听、4K HDR 50帧），
//    优酷/爱奇艺多为 720P，B 站番剧是 mpd 480P（未登录的上限）。
//    所以线路排序把 B 站压到最后，避免用户默认点到最差的那条。
//
// 4. `ac=list` 不返回封面（`vod_pic` 全空），`ac=detail` 才有。
//    清单里 list / search 都用了 `ac=detail`，代价是响应大一些
//    （20 条约 30~300KB），换来的是列表有海报而不是一排灰块。

/**
 * 任意值安全转字符串。
 */
function s(v) {
  if (v === null || v === undefined) return '';
  return String(v);
}

/**
 * 任意值转整数，失败给 0。
 */
function i(v) {
  var n = parseInt(v, 10);
  return isNaN(n) ? 0 : n;
}

/**
 * 补全相对地址（封面用）。
 */
function abs(url, base) {
  var u = s(url).trim();
  if (u === '') return '';
  if (u.indexOf('http://') === 0 || u.indexOf('https://') === 0) return u;
  if (u.indexOf('//') === 0) return 'https:' + u;
  if (u.charAt(0) === '/') {
    var m = s(base).match(/^(https?:\/\/[^\/]+)/);
    return m ? m[1] + u : u;
  }
  return u;
}

/**
 * 线路排序权重：越小越靠前。
 *
 * 实测画质：腾讯/芒果能出 4K，优酷/爱奇艺 720P，B 站番剧 mpd 只有 480P。
 * 未列出的平台（人人、搜狐、咪咕…）排在中间，不猜好坏。
 */
var RANK = {
  qq: 0,
  mgtv: 1,
  youku: 2,
  qiyi: 3,
  migu: 4,
  sohu: 5,
  letv: 6,
  '1905': 7,
  ixigua: 8,
  xigua: 8,
  wasu: 9,
  cctv: 10,
  // B 站番剧的解析结果是 mpd/DASH，常见 480P，放最后。
  bilibili: 90
};

function rankOf(flag) {
  var k = s(flag).trim().toLowerCase();
  if (RANK.hasOwnProperty(k)) return RANK[k];
  return 50;
}

/**
 * 列表 / 搜索的解析入口。JSON 取自 `ac=detail`，字段齐全。
 */
function parseList(body, ctx) {
  var data;
  try {
    data = JSON.parse(body);
  } catch (e) {
    // 非 JSON 一般是上游限流返回的 HTML 错误页，给空列表让界面走空态
    return { items: [] };
  }

  var arr = [];
  if (data && data.list && Array.isArray(data.list)) {
    arr = data.list;
  } else if (data && data.data && Array.isArray(data.data)) {
    arr = data.data;
  } else if (Array.isArray(data)) {
    arr = data;
  }

  var items = [];
  for (var n = 0; n < arr.length; n++) {
    var it = arr[n];
    if (!it || typeof it !== 'object') continue;

    var id = s(it.vod_id);
    var name = s(it.vod_name).trim();
    if (id === '' || name === '') continue;

    items.push({
      id: id,
      name: name,
      pic: abs(it.vod_pic, ctx.baseUrl),
      remark: s(it.vod_remarks),
      brief: s(it.vod_blurb || it.vod_remarks),
      area: s(it.vod_area),
      year: i(it.vod_year),
      type: s(it.type_name)
    });
  }
  return { items: items };
}

/**
 * 从一段 `第1集$https://页/地址#第2集$https://…` 里拆集。
 *
 * 用 indexOf 只切第一个 `$`：播放页地址里可能还有 `$`（B 站某些
 * 带参数的链接），split 会把地址切碎。
 */
function parseEpisodes(raw) {
  var out = [];
  var segs = s(raw).split('#');
  for (var k = 0; k < segs.length; k++) {
    var seg = segs[k];
    if (!seg) continue;
    var idx = seg.indexOf('$');
    var name, url;
    if (idx >= 0) {
      name = seg.substring(0, idx);
      url = seg.substring(idx + 1);
    } else {
      name = '';
      url = seg;
    }
    url = url.trim();
    if (url.indexOf('http') !== 0) continue;
    out.push({
      name: s(name).trim() || ('第' + (k + 1) + '集'),
      url: url,
      // token 也放页面地址：宿主取址时用 `{url}`，脚本侧若要用
      // 还能从 ctx.token 拿到同一个值，省得再从 url 里抠。
      token: url
    });
  }
  return out;
}

/**
 * 详情的解析入口。
 */
function parseDetail(body, ctx) {
  var data;
  try {
    data = JSON.parse(body);
  } catch (e) {
    return { lines: [] };
  }

  var arr = [];
  if (data && data.list && Array.isArray(data.list)) {
    arr = data.list;
  } else if (Array.isArray(data)) {
    arr = data;
  }
  if (arr.length === 0) return { lines: [] };

  var it = arr[0];
  // 这条接口的 from 用**逗号**分隔（`qiyi,bilibili,youku`），
  // 而 play_url 用 `$$$` —— 和通用 MacCMS 约定（两边都是 `$$$`）不一样。
  // 按 `$$$` 拆 from 会得到「一整串当一条线路名」，线路面板里就会
  // 显示成 `qiyi,bilibili,youku` 并配上 lineNameCn 缺失的原样代号。
  var froms = s(it.vod_play_from).split(',');
  var urls = s(it.vod_play_url).split('$$$');

  var lines = [];
  for (var n = 0; n < urls.length; n++) {
    var eps = parseEpisodes(urls[n]);
    if (eps.length === 0) continue;
    var flag = n < froms.length ? s(froms[n]).trim() : '';
    if (flag === '') flag = 'line' + (n + 1);
    lines.push({ line: flag, episodes: eps });
  }

  // 按画质权重排序。稳态排序（同权重保持站点原顺序），
  // 不依赖 Array.sort 稳定性判断——这里显式比较下标。
  var indexed = [];
  for (var q = 0; q < lines.length; q++) {
    indexed.push({ idx: q, rank: rankOf(lines[q].line), line: lines[q] });
  }
  indexed.sort(function (a, b) {
    if (a.rank !== b.rank) return a.rank - b.rank;
    return a.idx - b.idx;
  });

  var ordered = [];
  for (var r = 0; r < indexed.length; r++) ordered.push(indexed[r].line);

  return {
    id: s(it.vod_id),
    name: s(it.vod_name),
    pic: abs(it.vod_pic, ctx.baseUrl),
    content: s(it.vod_content),
    brief: s(it.vod_blurb),
    area: s(it.vod_area),
    year: i(it.vod_year),
    remark: s(it.vod_remarks),
    director: s(it.vod_director),
    actor: s(it.vod_actor),
    lines: ordered
  };
}

/**
 * 取播放地址：解析接口的应答。
 *
 * 成功：`{code:200, url:"https://…m3u8", type:"m3u8", quality:"4K"}`
 * 失败：`{code:404, msg:"拿不到 m3u8：…"}`
 *
 * 注意 `code:200` 但 `type` 为 null 的情况也真实存在（腾讯的某些片子），
 * 那只是没标注类型，地址本身是好的，照样返回。
 */
function parseResolve(body, ctx) {
  var text = s(body);
  var j = null;
  try {
    j = JSON.parse(text);
  } catch (e) {
    j = null;
  }
  if (!j || typeof j !== 'object') {
    return { error: '4K路线 解析接口返回了非 JSON，可能被上游限流了，稍后再试' };
  }

  var url = s(j.url);
  if (url.indexOf('http') === 0) {
    return { url: url, type: s(j.type), quality: s(j.quality) };
  }

  var msg = s(j.msg || j.message);

  // 上游「边解析边缓存」，冷门集第一次打经常失败，几秒后重试就成。
  // 原话是「拿不到 m3u8：headers 梯子全试过了都没成功」，
  // 对用户没有任何指导意义，翻译成能照做的动作。
  if (msg.indexOf('拿不到') >= 0 || msg.indexOf('梯子') >= 0) {
    return {
      error: '4K路线 这一集上游还没缓存好，等几秒再点一次（或换一条线路）'
    };
  }
  if (msg.indexOf('缺少URL') >= 0 || msg.indexOf('缺少') >= 0) {
    return { error: '4K路线 这一集给的页面地址无效，换一条线路试试' };
  }

  return { error: msg || '4K路线 没能解析出播放地址' };
}
