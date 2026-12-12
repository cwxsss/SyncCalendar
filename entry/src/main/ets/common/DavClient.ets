// entry/src/main/ets/common/DavClient.ets
// CalDAV HTTP 客户端：REPORT / PUT / DELETE
import { http } from '@kit.NetworkKit';
import { buffer, util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { LogUtil } from './LogUtil';

/** REPORT 返回的单个远端资源 */
export class RemoteItem {
  href: string = '';   // 资源完整 URL
  etag: string = '';
  ics: string = '';    // VCALENDAR 文本
}

/** PROPFIND 返回的集合颜色与写权限 */
export class DavColorEntry {
  href: string = '';   // 集合路径（服务器返回的是路径，不带域名）
  color: string = '';  // 规范化后的 #RRGGBB，可能为空
  writable: boolean = true; // current-user-privilege 是否含 write 权限（默认可写）
  privilegeKnown: boolean = false; // 服务器是否返回了 current-user-privilege-set（未返回时需要写探测）
  /**
   * ⭐ COMP_SET 该集合支持的组件类型（来自 supported-calendar-component-set）。
   *   'event'   = 纯日历本（只有 VEVENT）
   *   'todo'    = 纯待办本（只有 VTODO）
   *   'both'    = 混合本（两者都有）
   *   'unknown' = 服务器未声明该属性（老实现常见）→ 按日历对待，保持兼容
   */
  comps: string = 'unknown';

}

/** 日历本集合条目（"添加/编辑账号"页列日历本用） */
export class DavCalendarEntry {
  href: string = '';        // 完整 URL（已补全域名）
  displayName: string = ''; // 显示名（服务器未给 displayname 时回退为路径末段）
  color: string = '';       // 规范化后的 #RRGGBB，可能为空
  /** ⭐ COMP_SET 'event' 纯日历 / 'todo' 纯待办 / 'both' 混合 / 'unknown' 服务器未声明 */
  comps: string = 'unknown';
}

/**
 * 日历本发现结果。
 * 带 statusCode —— 调用方需要据此区分「401 凭据失效」与「非 207 异常」，故不能只返回列表。
 */
export class DavCalendarDiscovery {
  statusCode: number = 0;
  entries: DavCalendarEntry[] = [];
}

/**
 * 带 HTTP 状态码的 DAV 请求错误。
 * 同步引擎据此区分「404 日历本/资源在服务器上已不存在」（可降级处理：
 * 单本跳过、自动从账号移除）与其它网络/服务器故障（整个账号同步失败）。
 */
export class DavHttpError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

export class DavClient {
  /**
   * PROPFIND 拉取某路径下所有集合的 calendar-color
   * 返回「集合路径 → 颜色」列表（路径为服务器返回的原始 href）
   */
  static async propfindColors(serverUrl: string, auth: string): Promise<DavColorEntry[]> {
    const requestBody: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/" ' +
      'xmlns:ical="http://apple.com/ns/ical/"><d:prop>' +
      '<d:resourcetype/><cs:getcolor/><ical:calendar-color/>' +
      '<d:current-user-privilege-set/>' +
      // ⭐ COMP_SET 让服务器告诉我们这本是日历还是待办
      '<c:supported-calendar-component-set xmlns:c="urn:ietf:params:xml:ns:caldav"/>' +
      '</d:prop></d:propfind>';
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(serverUrl, {
        method: 'PROPFIND' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '1',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: requestBody,
        connectTimeout: 10000,
        readTimeout: 20000
      });
      console.info(`PROPFIND(颜色) 响应码: ${resp.responseCode}`);
      LogUtil.write(`HTTP PROPFIND(颜色) ${serverUrl} → ${resp.responseCode}`);
      if (resp.responseCode === 401 || resp.responseCode === 403) {
        throw new DavHttpError(resp.responseCode, `服务器拒绝凭据 (${resp.responseCode})`);
      }
      if (resp.responseCode !== 207 && resp.responseCode !== 200) {
        return [];
      }
      const xml: string = resp.result as string;
      const result: DavColorEntry[] = [];
      const blocks: string[] = xml.split(/<\/[\w-]*:?response>/i);
      for (const block of blocks) {
        if (!/<[\w-]*:?response[\s>]/i.test(block)) {
          continue;
        }
        const href: string = DavClient.extractTag(block, 'href');
        if (href === '') {
          continue;
        }
        const resourcetype: string = DavClient.extractTag(block, 'resourcetype');
        if (!/calendar/i.test(resourcetype)) {
          continue;
        }
        const entry = new DavColorEntry();
        entry.href = href;
        // 两个命名空间都试：cs:getcolor（CalendarServer）/ ical:calendar-color（Apple）
        let color: string = DavClient.normalizeHex(DavClient.extractTag(block, 'getcolor'));
        if (color === '') {
          color = DavClient.normalizeHex(DavClient.extractTag(block, 'calendar-color'));
        }
        entry.color = color;
        entry.comps = DavClient.parseComps(block);
        // 写权限：current-user-privilege-set 存在且不含任何 write 权限 → 只读
        const privSet: string = DavClient.extractTag(block, 'current-user-privilege-set');
        if (privSet !== '') {
          entry.privilegeKnown = true;
          entry.writable = /write/i.test(privSet);
          LogUtil.write(`PROPFIND ${href} 权限声明：${privSet.replace(/\s+/g, '').substring(0, 150)}`);
        }
        result.push(entry);
      }
      if (result.length > 0 && result.every((e: DavColorEntry): boolean => e.color === '')) {
        // 全部没拿到颜色时打印原始响应片段，便于诊断命名空间
        console.info(`PROPFIND(颜色) 未取到颜色，响应片段: ${xml.substring(0, 600)}`);
      }
      return result;
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * ⭐ COMP_SET 解析 supported-calendar-component-set，归一成四类：
   *   event / todo / both / unknown
   *
   * 为什么 unknown 要单独存在：很多服务器（含自研实现）压根不返回这个属性。
   * 这时不能武断判成"不是待办本"，否则用户原本能用的日历会被当成待办、
   * 或者反过来把纯日历标成待办 —— 保守按"日历"对待，不破坏既有行为。
   */
  static parseComps(block: string): string {
    const seg: string = DavClient.extractTag(block, 'supported-calendar-component-set');
    if (seg === '') {
      return 'unknown';
    }
    const event: boolean = /name\s*=\s*["']VEVENT["']/i.test(seg);
    const todo: boolean = /name\s*=\s*["']VTODO["']/i.test(seg);
    if (event && todo) {
      return 'both';
    }
    if (todo) {
      return 'todo';
    }
    if (event) {
      return 'event';
    }
    return 'unknown';
  }

  /**
   * PROPFIND 列出某账号下所有「日历集合」（resourcetype 含 calendar）。
   *
   * 供「添加账号 / 编辑账号」两页复用，取代它们各自维护的一份同逻辑拷贝 ——
   * 解析逻辑集中在此，避免多处正则各自漂移。
   * 解析用正则而非 XML 解析器（见 extractTag 的 XXE 说明）。
   * 网络/解析异常向上抛出由调用方决定提示文案；仅"HTTP 状态码非成功"经 statusCode 返回。
   */
  static async listCalendars(serverUrl: string, auth: string): Promise<DavCalendarDiscovery> {
    const requestBody: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/" ' +
      'xmlns:ical="http://apple.com/ns/ical/"><d:prop>' +
      '<d:displayname/><d:resourcetype/><cs:getcolor/><ical:calendar-color/>' +
      '<c:supported-calendar-component-set xmlns:c="urn:ietf:params:xml:ns:caldav"/>' +
      '</d:prop></d:propfind>';
    const httpRequest = http.createHttp();
    const out = new DavCalendarDiscovery();
    try {
      const resp: http.HttpResponse = await httpRequest.request(serverUrl, {
        method: 'PROPFIND' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '1',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: requestBody,
        connectTimeout: 10000,
        readTimeout: 15000
      });
      out.statusCode = resp.responseCode;
      LogUtil.write(`HTTP PROPFIND(日历本) ${serverUrl} → ${resp.responseCode}`);
      if (resp.responseCode !== 207 && resp.responseCode !== 200) {
        return out;
      }
      const xml: string = resp.result as string;
      const originMatch = /https?:\/\/[^/]+/i.exec(serverUrl);
      const origin: string = originMatch !== null ? originMatch[0] : '';
      const blocks: string[] = xml.split(/<\/[\w-]*:?response>/i);
      for (const block of blocks) {
        if (!/<[\w-]*:?response[\s>]/i.test(block)) {
          continue;
        }
        const href: string = DavClient.extractTag(block, 'href');
        if (href === '') {
          continue;
        }
        const resourcetype: string = DavClient.extractTag(block, 'resourcetype');
        if (!/calendar/i.test(resourcetype)) {
          continue;
        }
        let name: string = DavClient.extractTag(block, 'displayname');
        if (name === '') {
          // 服务器没给 displayname → 回退为 href 路径末段
          const segs: string[] = href.split('/').filter((s: string) => s !== '');
          if (segs.length > 0) {
            const last: string = segs[segs.length - 1];
            try {
              name = decodeURIComponent(last);
            } catch (err) {
              name = last;
            }
          } else {
            name = href;
          }
        }
        // 两个命名空间都试：cs:getcolor（CalendarServer）/ ical:calendar-color（Apple）
        let color: string = DavClient.normalizeHex(DavClient.extractTag(block, 'getcolor'));
        if (color === '') {
          color = DavClient.normalizeHex(DavClient.extractTag(block, 'calendar-color'));
        }
        const entry = new DavCalendarEntry();
        entry.href = href.startsWith('http') ? href : origin + href;
        entry.displayName = name;
        entry.color = color;
        entry.comps = DavClient.parseComps(block);
        // COMPS_LOG 诊断：确认服务器有没有声明组件类型
        LogUtil.write(`日历本组件类型 ${entry.displayName} → ${entry.comps}`);
        out.entries.push(entry);
      }
      return out;
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * 规范化集合 href，用于「本地保存的 calendarHrefs」与「PROPFIND 返回的 href」比对。
   *
   * 为什么需要：同一集合在不同 PROPFIND 请求/不同服务器上的写法可能不同——
   *   ① 绝对 URL（https://nas/calendars/A/） vs 纯路径（/calendars/A/）
   *   ② URL 编码差异（/calendars/%E6%96%B0/ vs /calendars/新/）
   *   ③ 末尾斜杠有无、重复斜杠
   * 直接用字符串相等比对会匹配失败 → 服务器上的颜色取不回来，界面只能退回调色板色。
   * 这里统一成「解码后的路径、无尾斜杠」再比较（路径大小写保持敏感，不转小写）。
   */
  static normalizeHref(href: string): string {
    let s: string = href.trim();
    const m = /^[a-zA-Z]+:\/\/[^/]+/i.exec(s);
    if (m !== null) {
      s = s.substring(m[0].length);
    }
    try {
      s = decodeURIComponent(s);
    } catch (err) {
      // 解码失败（如含非法 % 序列）保持原样
    }
    s = s.replace(/\/{2,}/g, '/');
    if (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  /** 颜色规范化：#RRGGBBAA → #RRGGBB */
  static normalizeHex(raw: string): string {
    const v: string = raw.trim();
    if (/^#[0-9A-Fa-f]{8}$/.test(v)) {
      return '#' + v.substring(3, 9).toUpperCase();
    }
    if (/^#[0-9A-Fa-f]{6}$/.test(v)) {
      return v.toUpperCase();
    }
    return '';
  }

  /** Basic Auth 头 */
  static authHeader(username: string, password: string): string {
    return 'Basic ' + buffer.from(`${username}:${password}`).toString('base64');
  }

  /**
   * GET 拉取单个资源原文，**失败抛错**（与 getRaw 相反）。
   *
   * 为什么需要严格版：待办写回要"先 GET 原文、改字段、再 PUT"。
   * 若 GET 失败却拿到一个 `"HTTP 404"` 之类的字符串并当 ICS 内容 PUT 回去，
   * 会把服务器上那条待办**覆盖成一句错误信息**（数据破坏）。
   * 原 getRaw 保留原行为不动（诊断用，已有调用方）。
   */
  static async getRawStrict(url: string, auth: string): Promise<string> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'Authorization': auth,
          'Content-Type': 'text/calendar; charset=utf-8',
          'User-Agent': 'SyncCalendar/1.0'
        },
        connectTimeout: 10000,
        readTimeout: 20000,
        expectDataType: http.HttpDataType.STRING
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new DavHttpError(resp.responseCode, `拉取原文失败，服务器返回 ${resp.responseCode}`);
      }
      return resp.result as string;
    } finally {
      httpRequest.destroy();
    }
  }

  /** GET 拉取单个资源的原始 ICS（调试诊断用） */
  static async getRaw(url: string, auth: string): Promise<string> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'Authorization': auth,
          'User-Agent': 'SyncCalendar/1.0'
        },
        connectTimeout: 10000,
        readTimeout: 15000
      });
      if (resp.responseCode >= 200 && resp.responseCode < 300) {
        return resp.result as string;
      }
      return `HTTP ${resp.responseCode}`;
    } finally {
      httpRequest.destroy();
    }
  }

  /** 从资源 href 提取文件名（去掉查询参数，取末段） */
  static fileNameFromHref(href: string): string {
    const q: number = href.indexOf('?');
    const clean: string = q >= 0 ? href.substring(0, q) : href;
    const idx: number = clean.lastIndexOf('/');
    return idx >= 0 ? clean.substring(idx + 1) : clean;
  }

  /** 向指定 URL PUT 一份探测 ICS 并清理；返回 HTTP 状态码，网络异常返回 -1 */
  private static async putProbe(url: string, auth: string, ics: string): Promise<number> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.PUT,
        header: {
          'Authorization': auth,
          'Content-Type': 'text/calendar; charset=utf-8',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: ics,
        connectTimeout: 10000,
        readTimeout: 15000
      });
      LogUtil.write(`HTTP PUT(探测) ${url} → ${resp.responseCode}`);
      if (resp.responseCode >= 200 && resp.responseCode < 300) {
        try {
          await DavClient.deleteRemote(url, auth);
        } catch (err) {
          // 删除失败不影响权限判定
        }
      }
      return resp.responseCode;
    } catch (err) {
      return -1;
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * 写权限探测：先尝试 PUT VEVENT；若服务端因"集合仅支持 VTODO"返回 400/403/415，
   * 再回退尝试 PUT VTODO（如群晖 Inbox 任务本 / iCloud 提醒事项）；网络异常按乐观可写。
   */
  static async probeWritable(href: string, auth: string): Promise<boolean> {
    const base: string = href.endsWith('/') ? href : `${href}/`;
    const eventIcs: string = 'BEGIN:VCALENDAR\r\n' +
      'VERSION:2.0\r\n' +
      'PRODID:-//SyncCalendar//Probe//CN\r\n' +
      'BEGIN:VEVENT\r\n' +
      'UID:syncprobe\r\n' +
      'DTSTAMP:20000101T000000Z\r\n' +
      'DTSTART:20000101T000000Z\r\n' +
      'DTEND:20000101T010000Z\r\n' +
      'SUMMARY:probe\r\n' +
      'END:VEVENT\r\n' +
      'END:VCALENDAR\r\n';
    const code: number = await DavClient.putProbe(`${base}synccalendar-probe.ics`, auth, eventIcs);
    if (code < 0 || (code >= 200 && code < 300) || code === 412 || code === 405 || code === 409) {
      return true;
    }
    if (code === 400 || code === 403 || code === 415) {
      const todoIcs: string = 'BEGIN:VCALENDAR\r\n' +
        'VERSION:2.0\r\n' +
        'PRODID:-//SyncCalendar//Probe//CN\r\n' +
        'BEGIN:VTODO\r\n' +
        'UID:syncprobe-todo\r\n' +
        'DTSTAMP:20000101T000000Z\r\n' +
        'SUMMARY:probe\r\n' +
        'STATUS:NEEDS-ACTION\r\n' +
        'END:VTODO\r\n' +
        'END:VCALENDAR\r\n';
      const todoCode: number = await DavClient.putProbe(`${base}synccalendar-probe-todo.ics`, auth, todoIcs);
      if (todoCode < 0 || (todoCode >= 200 && todoCode < 300) ||
        todoCode === 412 || todoCode === 405 || todoCode === 409) {
        return true;
      }
    }
    return false;
  }

  /** REPORT calendar-query：全量拉取某日历本内所有 VEVENT（不加时间范围，保证数据完整） */
  static async reportCalendar(href: string, auth: string): Promise<RemoteItem[]> {
    return DavClient.reportComponents(href, auth, 'VEVENT', '');
  }

  /**
   * 轻量 PROPFIND Depth:0 查询集合级变更令牌 cs:getctag。
   * 服务器不支持或未返回时返回 ''（调用方自动回退到常规 REPORT）。
   */
  static async propfindCtag(href: string, auth: string): Promise<string> {
    const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<d:propfind xmlns:d="DAV:" xmlns:cs="http://calendarserver.org/ns/">' +
      '<d:prop><cs:getctag/></d:prop></d:propfind>';
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(href, {
        method: 'PROPFIND' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '0',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: body,
        connectTimeout: 8000,
        readTimeout: 10000
      });
      if (resp.responseCode === 401 || resp.responseCode === 403 || resp.responseCode === 404) {
        throw new DavHttpError(resp.responseCode, `服务器返回状态码 ${resp.responseCode}`);
      }
      if (resp.responseCode !== 207 && resp.responseCode !== 200) {
        return '';
      }
      const xml: string = resp.result as string;
      return DavClient.extractTag(xml, 'getctag').replace(/"/g, '').trim();
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * REPORT calendar-query：仅拉取 href + getetag（不含 calendar-data）。
   * 部分服务器（如群晖）的 REPORT calendar-data 会剥离 VALARM 导致提醒丢失，
   * 因此数据改为对变更资源逐个 GET 补拉（GET 返回完整 ICS）。
   */
  static async reportEtags(href: string, auth: string): Promise<RemoteItem[]> {
    const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">' +
      '<d:prop><d:getetag/></d:prop>' +
      '<c:filter><c:comp-filter name="VCALENDAR">' +
      '<c:comp-filter name="VEVENT">' +
      '</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>';
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(href, {
        method: 'REPORT' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '1',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: body,
        connectTimeout: 10000,
        readTimeout: 30000
      });
      LogUtil.write(`HTTP REPORT(etag) ${href} → ${resp.responseCode}`);
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new DavHttpError(resp.responseCode, `服务器返回状态码 ${resp.responseCode}`);
      }
      const xml: string = resp.result as string;
      const items: RemoteItem[] = [];
      const blocks: string[] = xml.split(/<\/[\w-]*:?response>/i);
      for (const block of blocks) {
        if (!/<[\w-]*:?response[\s>]/i.test(block)) {
          continue;
        }
        const resHref: string = DavClient.extractTag(block, 'href');
        if (resHref === '') {
          continue;
        }
        const item = new RemoteItem();
        item.href = resHref;
        item.etag = DavClient.extractTag(block, 'getetag').replace(/"/g, '');
        items.push(item);
      }
      DavClient.checkReport(xml, items.length);
      return items;
    } finally {
      httpRequest.destroy();
    }
  }

  // 只在 ETag 与正文校验和吻合时使用批量结果。XML 解析可能统一换行或去掉末尾换行。
  private static verifiedIcs(ics: string, etag: string): string {
    const lf = ics.replace(/\r\n/g, '\n');
    const crlf = lf.replace(/\n/g, '\r\n');
    for (const text of [crlf + '\r\n', crlf, lf + '\n', lf]) {
      const md = cryptoFramework.createMd('MD5');
      md.updateSync({ data: new util.TextEncoder().encodeInto(text) });
      if (buffer.from(md.digestSync().data).toString('hex') === etag.toLowerCase()) {
        return text;
      }
    }
    return '';
  }

  /** 批量读取只填充已知资源；不以扩展请求的响应判断增删，未命中项仍走 GET。 */
  static async fillVerifiedBatch(href: string, auth: string, items: RemoteItem[],
    shouldStop?: () => boolean, onVerified?: (count: number) => void): Promise<void> {
    const eligible = items.filter((it: RemoteItem): boolean => /^[a-f0-9]{32}$/i.test(it.etag));
    const origin = /^https?:\/\/[^/]+/i.exec(href);
    if (eligible.length < 8 || origin === null) { return; }
    let verified = 0;
    for (let start = 0; start < eligible.length; start += 100) {
      if (shouldStop !== undefined && shouldStop()) { return; }
      const batch = eligible.slice(start, start + 100);
      const targets = new Map<string, RemoteItem>();
      let body = '<c:calendar-multiget xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:d="DAV:">' +
        '<d:prop><d:getetag/><c:calendar-data/></d:prop>';
      for (const item of batch) {
        const path = item.href.startsWith(origin[0] + '/') ? item.href.substring(origin[0].length) : item.href;
        if (!path.startsWith('/')) { continue; }
        targets.set(origin[0] + path, item);
        body += '<d:href>' + path.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;') + '</d:href>';
      }
      if (targets.size === 0) { return; }
      try {
        const rows = await DavClient.reportRaw(href, auth, body + '</c:calendar-multiget>', 'MULTIGET');
        let hits = 0;
        for (const row of rows) {
          const match = targets.get(row.href);
          if (match === undefined || row.etag !== match.etag) { continue; }
          match.ics = DavClient.verifiedIcs(row.ics, row.etag);
          if (match.ics !== '') { hits++; }
        }
        if (hits === 0) { return; }
        verified += hits;
        if (onVerified !== undefined) { onVerified(verified); }
      } catch (err) {
        if (err instanceof DavHttpError && (err.status === 401 || err.status === 429 || err.status === 503)) {
          throw err;
        }
        return;
      }
    }
  }

  /** REPORT calendar-query：拉取某日历本内所有 VTODO 待办（不限时间范围，量小） */
  static async reportTodos(href: string, auth: string): Promise<RemoteItem[]> {
    return DavClient.reportComponents(href, auth, 'VTODO', '');
  }

  /** PROPFIND Depth:1 列出某集合下所有资源的文件名（诊断用，不做组件过滤） */
  static async listNames(href: string, auth: string): Promise<string[]> {
    const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>';
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(href, {
        method: 'PROPFIND' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '1',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: body,
        connectTimeout: 10000,
        readTimeout: 30000
      });
      const xml: string = resp.result as string;
      LogUtil.write(`PROPFIND诊断 状态=${resp.responseCode} 响应体=${xml.length}字符`);
      const out: string[] = [];
      const re = /<[\w-]*:?href>([^<]+)<\/[\w-]*:?href>/gi;
      let m: RegExpExecArray | null = re.exec(xml);
      while (m !== null) {
        const h: string = m[1];
        if (h.indexOf('.ics') >= 0) {
          out.push(decodeURIComponent(h.substring(h.lastIndexOf('/') + 1)));
        }
        m = re.exec(xml);
      }
      return out;
    } finally {
      httpRequest.destroy();
    }
  }

  /** 不带 comp-filter 的全量 calendar-query（诊断用） */
  static async reportAll(href: string, auth: string): Promise<RemoteItem[]> {
    const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">' +
      '<d:prop><d:getetag/><c:calendar-data/></d:prop>' +
      '<c:filter><c:comp-filter name="VCALENDAR"/></c:filter>' +
      '</c:calendar-query>';
    return DavClient.reportRaw(href, auth, body, 'ALL');
  }

  /** 通用 REPORT：按组件类型过滤拉取 calendar-data + getetag */
  private static async reportComponents(href: string, auth: string,
    compName: string, timeRange: string): Promise<RemoteItem[]> {
    const body: string = '<?xml version="1.0" encoding="utf-8"?>' +
      '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">' +
      '<d:prop><d:getetag/><c:calendar-data/></d:prop>' +
      '<c:filter><c:comp-filter name="VCALENDAR">' +
      `<c:comp-filter name="${compName}">` +
      timeRange +
      '</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>';
    return DavClient.reportRaw(href, auth, body, compName);
  }

  /** 只有完整集合响应才能作为删除本地缺失项的依据。允许合法空集合。 */
  static checkReport(xml: string, parsed: number): void {
    const root = /<(?:[\w.-]+:)?multistatus\b[^>]*>/i.exec(xml);
    const closed = /<\/(?:[\w.-]+:)?multistatus\s*>\s*$/i.test(xml);
    const opened = xml.match(/<(?:[\w.-]+:)?response\b(?=[\s/>])/gi) ?? [];
    const ended = xml.match(/<\/(?:[\w.-]+:)?response\s*>/gi) ?? [];
    if (root === null || (!closed && !/\/>\s*$/.test(root[0])) ||
      opened.length !== ended.length || opened.length !== parsed ||
      /<(?:[\w.-]+:)?number-of-matches-within-limits\b/i.test(xml)) {
      throw new Error('服务器返回的同步列表不完整，已保留原有数据');
    }
  }

  /** 通用 REPORT 执行器：传完整 body，返回解析后的资源列表 */
  static async reportRaw(href: string, auth: string, body: string,
    compName: string): Promise<RemoteItem[]> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(href, {
        method: 'REPORT' as http.RequestMethod,
        header: {
          'Authorization': auth,
          'Content-Type': 'application/xml; charset=utf-8',
          'Depth': '1',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: body,
        connectTimeout: 10000,
        readTimeout: 60000
      });
      console.info(`REPORT(${compName}) ${href} 响应码: ${resp.responseCode}`);
      LogUtil.write(`HTTP REPORT(${compName}) ${href} → ${resp.responseCode}`);
      if (resp.responseCode === 401) {
        LogUtil.write(`HTTP REPORT(${compName}) 401 拒绝凭据`);
        throw new DavHttpError(401, '服务器拒绝凭据(401)');
      }
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        LogUtil.write(`HTTP REPORT(${compName}) 异常状态码 ${resp.responseCode}`);
        throw new DavHttpError(resp.responseCode, `服务器返回状态码 ${resp.responseCode}`);
      }
      const xml: string = resp.result as string;
      LogUtil.write(`HTTP REPORT(${compName}) 响应体 ${xml.length} 字符`);
      const originMatch = /https?:\/\/[^/]+/i.exec(href);
      const origin: string = originMatch !== null ? originMatch[0] : '';
      const items: RemoteItem[] = [];
      const blocks: string[] = xml.split(/<\/[\w-]*:?response>/i);
      for (const block of blocks) {
        if (!/<[\w-]*:?response[\s>]/i.test(block)) {
          continue;
        }
        const resHref: string = DavClient.extractTag(block, 'href');
        if (resHref === '') {
          continue;
        }
        const etag: string = DavClient.extractTag(block, 'getetag').replace(/"/g, '');
        const start: number = block.indexOf('BEGIN:VCALENDAR');
        const end: number = block.lastIndexOf('END:VCALENDAR');
        if (start < 0 || end < start) {
          continue;
        }
        const item = new RemoteItem();
        item.href = resHref.startsWith('http') ? resHref : origin + resHref;
        item.etag = etag;
        // 还原 XML 实体（日程文本里出现 < & 时同样需要）
        item.ics = DavClient.unescapeXmlEntities(
          block.substring(start, end + 'END:VCALENDAR'.length));
        items.push(item);
      }
      if (compName === 'VTODO') {
        DavClient.checkReport(xml, items.length);
      }
      return items;
    } finally {
      httpRequest.destroy();
    }
  }

  /** PUT 新建/更新远端事件，返回响应 ETag（可能为空） */
  static async putEvent(url: string, auth: string, ics: string): Promise<string> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.PUT,
        header: {
          'Authorization': auth,
          'Content-Type': 'text/calendar; charset=utf-8',
          'User-Agent': 'SyncCalendar/1.0'
        },
        extraData: ics,
        connectTimeout: 10000,
        readTimeout: 30000
      });
      console.info(`PUT ${url} 响应码: ${resp.responseCode}`);
      LogUtil.write(`HTTP PUT ${url} → ${resp.responseCode}`);
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new DavHttpError(resp.responseCode, `推送失败，服务器返回 ${resp.responseCode}`);
      }
      const headers = resp.header as Record<string, string>;
      if (headers !== undefined && headers !== null) {
        const etag = headers['ETag'] ?? headers['etag'] ?? '';
        return typeof etag === 'string' ? etag.replace(/"/g, '') : '';
      }
      return '';
    } finally {
      httpRequest.destroy();
    }
  }

  /** 原子移动，不覆盖目标资源。服务器不支持 MOVE 时保留原任务。 */
  static async moveTodo(source: string, destination: string, auth: string): Promise<void> {
    const request = http.createHttp();
    try {
      const response = await request.request(source, {
        method: 'MOVE' as http.RequestMethod,
        header: { 'Authorization': auth, 'Destination': destination, 'Overwrite': 'F' },
        connectTimeout: 10000, readTimeout: 30000
      });
      if (response.responseCode !== 201 && response.responseCode !== 204) {
        throw new DavHttpError(response.responseCode, '移动失败，请检查服务器是否支持移动或是否存在同名任务');
      }
    } finally { request.destroy(); }
  }

  /** DELETE 远端事件 */
  static async deleteRemote(url: string, auth: string): Promise<void> {
    const httpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await httpRequest.request(url, {
        method: http.RequestMethod.DELETE,
        header: {
          'Authorization': auth,
          'User-Agent': 'SyncCalendar/1.0'
        },
        connectTimeout: 10000,
        readTimeout: 30000
      });
      console.info(`DELETE ${url} 响应码: ${resp.responseCode}`);
      LogUtil.write(`HTTP DELETE ${url} → ${resp.responseCode}`);
      // 404 视为已删除，成功
      if ((resp.responseCode < 200 || resp.responseCode >= 300) && resp.responseCode !== 404) {
        throw new DavHttpError(resp.responseCode, `删除失败，服务器返回 ${resp.responseCode}`);
      }
    } finally {
      httpRequest.destroy();
    }
  }

  /**
   * 提取任意命名空间前缀标签的文本内容（如 `<d:href>` / `<cs:getcolor>`）。
   *
   * 安全说明：此处**刻意用正则而不是 XML 解析器**——DAV 响应来自用户自填的远端服务器，
   * 属不可信输入；正则提取不构建 DOM、不解析实体，从根上规避了 XXE（外部实体扩展）
   * 与「十亿笑声」实体炸弹这类解析器层面的攻击面。
   * 另外 `tag` 只由本文件内的代码常量传入，不来自远端数据，故无需防注入。
   */
  /**
   * 还原 XML 实体。
   *
   * 日程的标题与描述可能包含 XML 转义字符。
   * 只还原五个预定义实体，不引入实体解析（避开 XXE，与 extractTag 一致）。
   */
  static unescapeXmlEntities(s: string): string {
    if (s.indexOf('&') < 0) {
      return s;
    }
    return s.replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&apos;/g, "'")
      // &amp; 必须最后替换，否则 "&amp;lt;" 会被错误还原成 "<"
      .replace(/&amp;/g, '&');
  }

  private static tagRegexCache: Map<string, RegExp> = new Map();

  static extractTag(xml: string, tag: string): string {
    let regex: RegExp | undefined = DavClient.tagRegexCache.get(tag);
    if (regex === undefined) {
      const pattern: string = '<([\\w-]+:)?' + tag + '(?:\\s[^>]*)?>([\\s\\S]*?)<\\/([\\w-]+:)?' + tag + '>';
      regex = new RegExp(pattern, 'i');
      DavClient.tagRegexCache.set(tag, regex);
    }
    const match = regex.exec(xml);
    // 属性值同样是 XML 文本节点，可能带实体（如 displayname 含 & 或 <）
    return match !== null ? DavClient.unescapeXmlEntities(match[2].trim()) : '';
  }
}
