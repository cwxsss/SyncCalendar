// entry/src/main/ets/common/RruleUtil.ets
// RRULE 解析、展开与待办推进：支持 DAILY / WEEKLY / MONTHLY / YEARLY
// 支持 INTERVAL、COUNT、UNTIL、BYDAY（含序号如 2SU / -1FR）、BYMONTHDAY（含负数如 -1）、BYMONTH
import { addLocalDays } from './LunarUtil';

export const DAY_MS: number = 86400000;

/** 带可选序号的 BYDAY 项（如 2TU → ord=2, weekday=2；-1FR → ord=-1, weekday=5；MO → ord=0, weekday=1） */
export class ByDaySpec {
  ord: number = 0;
  weekday: number = -1;
}

/** 结构化 RRULE 解析结果 */
export class ParsedRrule {
  freq: string = '';
  interval: number = 1;
  count: number = -1;
  until: number = 0;
  untilRaw: string = '';
  byday: string[] = [];
  bymonthday: number[] = [];
  bymonth: number[] = [];
  hasUnsupported: boolean = false;
  raw: string = '';
}

/** 循环待办推进结果 */
export class TodoAdvanceResult {
  nextBase: number = 0;
  nextRrule: string = '';
  finished: boolean = false;
}

export class RruleUtil {
  /** 解析 RRULE 字符串为结构化对象 */
  static parse(rrule: string): ParsedRrule {
    const out = new ParsedRrule();
    const trimmed: string = rrule.trim();
    out.raw = trimmed;
    if (trimmed === '') {
      return out;
    }
    const parts: string[] = trimmed.split(';');
    for (const part of parts) {
      const idx: number = part.indexOf('=');
      if (idx <= 0) {
        continue;
      }
      const key: string = part.substring(0, idx).trim().toUpperCase();
      const value: string = part.substring(idx + 1).trim();
      if (key === 'FREQ') {
        out.freq = value.toUpperCase();
      } else if (key === 'INTERVAL') {
        const iv: number = Number(value);
        out.interval = !Number.isNaN(iv) && iv >= 1 ? Math.floor(iv) : 1;
      } else if (key === 'COUNT') {
        const c: number = Number(value);
        if (!Number.isNaN(c) && c > 0) {
          out.count = Math.floor(c);
        }
      } else if (key === 'UNTIL') {
        out.untilRaw = value.toUpperCase();
        out.until = RruleUtil.parseUntil(value);
      } else if (key === 'BYDAY') {
        out.byday = value.split(',')
          .map((s: string): string => s.trim().toUpperCase())
          .filter((s: string): boolean => s !== '');
      } else if (key === 'BYMONTHDAY') {
        out.bymonthday = value.split(',')
          .map((s: string): number => Number(s.trim()))
          .filter((n: number): boolean => !Number.isNaN(n) && n !== 0 && n >= -31 && n <= 31);
      } else if (key === 'BYMONTH') {
        out.bymonth = value.split(',')
          .map((s: string): number => Number(s.trim()))
          .filter((n: number): boolean => !Number.isNaN(n) && n >= 1 && n <= 12);
      } else if (key === 'WKST') {
        // 忽略周起始日参数，不视为不支持
      } else if (key !== '') {
        out.hasUnsupported = true;
      }
    }
    return out;
  }

  /**
   * 判断 RRULE 是否属于内置简单预设：
   * 'none' | 'daily' | 'workday' | 'weekly' | 'monthly' | 'yearly' | 'custom'
   * 含 INTERVAL>1、BYMONTH、BYMONTHDAY、非工作日的 BYDAY 或未知子句时一律判为 'custom'，
   * 防止编辑界面误将其降级覆盖。
   */
  static presetMode(rrule: string): string {
    const trimmed: string = rrule.trim();
    if (trimmed === '') {
      return 'none';
    }
    const p: ParsedRrule = RruleUtil.parse(trimmed);
    if (p.freq === '' || p.hasUnsupported || p.interval > 1 ||
      p.bymonth.length > 0 || p.bymonthday.length > 0) {
      return 'custom';
    }
    if (p.byday.length > 0) {
      if (p.freq === 'WEEKLY' && RruleUtil.isWorkdayByDay(p.byday)) {
        return 'workday';
      }
      return 'custom';
    }
    if (p.freq === 'DAILY') {
      return 'daily';
    }
    if (p.freq === 'WEEKLY') {
      return 'weekly';
    }
    if (p.freq === 'MONTHLY') {
      return 'monthly';
    }
    if (p.freq === 'YEARLY') {
      return 'yearly';
    }
    return 'custom';
  }

  /** BYDAY 是否恰好为工作日 MO,TU,WE,TH,FR（无序比较、不含序号） */
  static isWorkdayByDay(byday: string[]): boolean {
    if (byday.length !== 5) {
      return false;
    }
    const set: Set<string> = new Set<string>(byday);
    return set.size === 5 && set.has('MO') && set.has('TU') &&
      set.has('WE') && set.has('TH') && set.has('FR');
  }

  /**
   * 展开重复规则，返回窗口内的发生时刻（毫秒时间戳）。
   * @param rrule       原始 RRULE 值（如 FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1）
   * @param dtstart     首次发生时间（毫秒）
   * @param windowStart 窗口起点（毫秒）
   * @param windowEnd   窗口终点（毫秒）
   * @param exdates     EXDATE 排除时刻列表（毫秒），按整天或精确值匹配
   * @param maxCount    结果数量上限（防止超大结果）
   */
  static expand(rrule: string, dtstart: number, windowStart: number, windowEnd: number,
    exdates: number[], maxCount: number): number[] {
    const result: number[] = [];
    if (rrule.trim() === '') {
      return result;
    }
    const p: ParsedRrule = RruleUtil.parse(rrule);
    const freq: string = p.freq;
    const interval: number = p.interval;
    const count: number = p.count;
    const until: number = p.until;
    const byday: string[] = p.byday;
    const bymonthday: number[] = p.bymonthday;
    const bymonth: number[] = p.bymonth;
    if (freq === '' || Number.isNaN(interval) || interval < 1) {
      return result;
    }

    const base = new Date(dtstart);
    const baseZero = new Date(dtstart);
    baseZero.setHours(0, 0, 0, 0);
    const baseZeroMs: number = baseZero.getTime();
    let generated: number = 0;

    // 接受一个发生：处理 COUNT/UNTIL/EXDATE/窗口过滤
    const accept = (occ: number): boolean => {
      if (occ < dtstart) {
        return true;
      }
      if (count > 0 && generated >= count) {
        return false;
      }
      if (until > 0 && occ > until) {
        return false;
      }
      generated++;
      if (occ <= windowEnd + DAY_MS - 1000 && occ >= windowStart - 40 * DAY_MS) {
        const occDay: number = RruleUtil.dayFloor(occ);
        let excluded: boolean = false;
        for (const ex of exdates) {
          if (ex === occ || RruleUtil.dayFloor(ex) === occDay) {
            excluded = true;
            break;
          }
        }
        if (!excluded && result.length < maxCount) {
          result.push(occ);
        }
      }
      return true;
    };

    if (freq === 'DAILY') {
      let occ: number = dtstart;
      let guard: number = 0;
      const bydaySet: Set<number> = new Set<number>();
      for (const code of byday) {
        const wd: number = RruleUtil.weekdayFromCode(code);
        if (wd >= 0) {
          bydaySet.add(wd);
        }
      }
      while (occ <= windowEnd + DAY_MS && guard < 5000) {
        guard++;
        const d = new Date(occ);
        const matchMonth: boolean = bymonth.length === 0 || bymonth.includes(d.getMonth() + 1);
        const matchDay: boolean = bydaySet.size === 0 || bydaySet.has(d.getDay());
        if (occ === dtstart || (matchMonth && matchDay)) {
          if (!accept(occ)) {
            break;
          }
        }
        d.setDate(d.getDate() + interval);
        occ = d.getTime();
      }
    } else if (freq === 'WEEKLY') {
      const targets: number[] = [];
      if (byday.length > 0) {
        for (const code of byday) {
          const wd: number = RruleUtil.weekdayFromCode(code);
          if (wd >= 0 && !targets.includes(wd)) {
            targets.push(wd);
          }
        }
      }
      if (targets.length === 0) {
        targets.push(base.getDay());
      }
      // RFC 5545：DTSTART 始终是第一次发生——即使它的星期不在 BYDAY 中
      if (byday.length > 0 && !targets.includes(base.getDay())) {
        if (!accept(dtstart)) {
          return result;
        }
      }
      const anchorWeek: number = RruleUtil.weekStartMs(dtstart);
      let dayMs: number = baseZeroMs;
      let guard: number = 0;
      while (dayMs <= windowEnd + DAY_MS && guard < 5000) {
        guard++;
        const curDate = new Date(dayMs);
        const wd: number = curDate.getDay();
        const monthOk: boolean = bymonth.length === 0 || bymonth.includes(curDate.getMonth() + 1);
        if (monthOk && targets.includes(wd)) {
          const weekIndex: number =
            Math.round((RruleUtil.weekStartMs(dayMs) - anchorWeek) / (7 * DAY_MS));
          if (weekIndex >= 0 && weekIndex % interval === 0) {
            const local = new Date(dayMs);
            local.setHours(base.getHours(), base.getMinutes(), base.getSeconds(), base.getMilliseconds());
            if (!accept(local.getTime())) {
              break;
            }
          }
        }
        dayMs = addLocalDays(dayMs, 1);
      }
    } else if (freq === 'MONTHLY') {
      let y: number = base.getFullYear();
      let m: number = base.getMonth();
      let guard: number = 0;
      const firstMonthDays: number[] = RruleUtil.resolveMonthDays(y, m, byday, bymonthday, base.getDate());
      const dtstartInFirst: boolean = (bymonth.length === 0 || bymonth.includes(m + 1)) &&
        firstMonthDays.includes(base.getDate());
      // RFC 5545：DTSTART 始终是第一次发生——即使它不在首月规则命中集合中
      if (!dtstartInFirst) {
        if (!accept(dtstart)) {
          return result;
        }
      }
      while (guard < 1500) {
        guard++;
        const monthFirst: number = new Date(y, m, 1).getTime();
        if (monthFirst > windowEnd + DAY_MS) {
          break;
        }
        if (bymonth.length === 0 || bymonth.includes(m + 1)) {
          const days: number[] = RruleUtil.resolveMonthDays(y, m, byday, bymonthday, base.getDate());
          let stop: boolean = false;
          for (const md of days) {
            const occ: number = new Date(y, m, md,
              base.getHours(), base.getMinutes(), base.getSeconds(), base.getMilliseconds()).getTime();
            if (occ < dtstart) {
              continue;
            }
            if (!accept(occ)) {
              stop = true;
              break;
            }
          }
          if (stop) {
            break;
          }
        }
        m += interval;
        while (m > 11) {
          m -= 12;
          y++;
        }
      }
    } else if (freq === 'YEARLY') {
      let y: number = base.getFullYear();
      let guard: number = 0;
      const targetMonths: number[] = bymonth.length > 0
        ? RruleUtil.uniqueSortedNums(bymonth)
        : [base.getMonth() + 1];
      const hasByMonthOrDay: boolean = bymonth.length > 0 || bymonthday.length > 0 || byday.length > 0;
      // 检查 DTSTART 是否在首年生成集合中
      let dtstartInFirstYear: boolean = false;
      if (!hasByMonthOrDay) {
        dtstartInFirstYear = true;
      } else if (bymonth.length === 0 && bymonthday.length === 0 && byday.length > 0) {
        const firstYearOccs: number[] = RruleUtil.resolveYearByDays(y, byday, base);
        dtstartInFirstYear = firstYearOccs.some((t: number): boolean => t === dtstart);
      } else if (targetMonths.includes(base.getMonth() + 1)) {
        const firstDays: number[] = RruleUtil.resolveMonthDays(
          y, base.getMonth(), byday, bymonthday, base.getDate());
        dtstartInFirstYear = firstDays.includes(base.getDate());
      }
      if (!dtstartInFirstYear) {
        if (!accept(dtstart)) {
          return result;
        }
      }
      while (guard < 300) {
        guard++;
        const yearStart: number = new Date(y, 0, 1).getTime();
        if (yearStart > windowEnd + DAY_MS) {
          break;
        }
        let stop: boolean = false;
        if (bymonth.length === 0 && bymonthday.length === 0 && byday.length > 0) {
          const yearOccs: number[] = RruleUtil.resolveYearByDays(y, byday, base);
          for (const occ of yearOccs) {
            if (occ < dtstart) {
              continue;
            }
            if (occ > windowEnd + DAY_MS) {
              stop = true;
              break;
            }
            if (!accept(occ)) {
              stop = true;
              break;
            }
          }
        } else {
          for (const mon1 of targetMonths) {
            const m0: number = mon1 - 1;
            const days: number[] = RruleUtil.resolveMonthDays(
              y, m0, byday, bymonthday, base.getDate());
            for (const md of days) {
              const occ: number = new Date(y, m0, md,
                base.getHours(), base.getMinutes(), base.getSeconds(), base.getMilliseconds()).getTime();
              if (occ < dtstart) {
                continue;
              }
              if (occ > windowEnd + DAY_MS) {
                stop = true;
                break;
              }
              if (!accept(occ)) {
                stop = true;
                break;
              }
            }
            if (stop) {
              break;
            }
          }
        }
        if (stop) {
          break;
        }
        y += interval;
      }
    }
    return result;
  }

  /** 解析单月内满足 BYDAY / BYMONTHDAY（支持负数如 -1）/ fallbackDay 的有效日期号（升序去重，1..dim） */
  private static resolveMonthDays(year: number, month0: number, byday: string[],
    bymonthday: number[], fallbackDay: number): number[] {
    const dim: number = new Date(year, month0 + 1, 0).getDate();
    let dayCandidates: number[] = [];
    if (bymonthday.length > 0) {
      for (const rawMd of bymonthday) {
        const md: number = rawMd > 0 ? rawMd : (dim + 1 + rawMd);
        if (md >= 1 && md <= dim) {
          dayCandidates.push(md);
        }
      }
      dayCandidates = RruleUtil.uniqueSortedNums(dayCandidates);
    }

    let bydayCandidates: number[] = [];
    if (byday.length > 0) {
      for (const token of byday) {
        const spec: ByDaySpec | null = RruleUtil.parseByDayToken(token);
        if (spec === null) {
          continue;
        }
        const matched: number[] = [];
        for (let d: number = 1; d <= dim; d++) {
          if (new Date(year, month0, d).getDay() === spec.weekday) {
            matched.push(d);
          }
        }
        if (spec.ord === 0) {
          for (const d of matched) {
            bydayCandidates.push(d);
          }
        } else if (spec.ord > 0 && spec.ord <= matched.length) {
          bydayCandidates.push(matched[spec.ord - 1]);
        } else if (spec.ord < 0 && -spec.ord <= matched.length) {
          bydayCandidates.push(matched[matched.length + spec.ord]);
        }
      }
      bydayCandidates = RruleUtil.uniqueSortedNums(bydayCandidates);
    }

    if (bymonthday.length > 0 && byday.length > 0) {
      // 同时指定 BYMONTHDAY 与 BYDAY 时取交集（RFC 5545，如 13 号且为周五）
      const set: Set<number> = new Set<number>(bydayCandidates);
      return dayCandidates.filter((d: number): boolean => set.has(d));
    }
    if (bymonthday.length > 0) {
      return dayCandidates;
    }
    if (byday.length > 0) {
      return bydayCandidates;
    }
    // 无 BYMONTHDAY / BYDAY 时用基准日号；不存在的日期（如平年 2/29、小月 31）按 RFC 5545 跳过而非溢出
    return fallbackDay >= 1 && fallbackDay <= dim ? [fallbackDay] : [];
  }

  /** FREQ=YEARLY 且未指定 BYMONTH、仅指定 BYDAY（如 1MO / -1SU）时，按整年展开 */
  private static resolveYearByDays(year: number, byday: string[], base: Date): number[] {
    const out: number[] = [];
    const daysInYear: number = (year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0)) ? 366 : 365;
    for (const token of byday) {
      const spec: ByDaySpec | null = RruleUtil.parseByDayToken(token);
      if (spec === null) {
        continue;
      }
      const matched: number[] = [];
      for (let i: number = 0; i < daysInYear; i++) {
        const d = new Date(year, 0, 1 + i, base.getHours(), base.getMinutes(),
          base.getSeconds(), base.getMilliseconds());
        if (d.getDay() === spec.weekday) {
          matched.push(d.getTime());
        }
      }
      if (spec.ord === 0) {
        for (const t of matched) {
          out.push(t);
        }
      } else if (spec.ord > 0 && spec.ord <= matched.length) {
        out.push(matched[spec.ord - 1]);
      } else if (spec.ord < 0 && -spec.ord <= matched.length) {
        out.push(matched[matched.length + spec.ord]);
      }
    }
    return RruleUtil.uniqueSortedNums(out);
  }

  private static uniqueSortedNums(arr: number[]): number[] {
    const set: Set<number> = new Set<number>(arr);
    return Array.from(set).sort((a: number, b: number): number => a - b);
  }

  /** 当天 0 点 */
  static dayFloor(ms: number): number {
    const d = new Date(ms);
    d.setHours(0, 0, 0, 0);
    return d.getTime();
  }

  /** 所在周的周一 0 点 */
  static weekStartMs(ms: number): number {
    const d = new Date(ms);
    d.setHours(0, 0, 0, 0);
    const offset: number = (d.getDay() + 6) % 7;
    return addLocalDays(ms, -offset);
  }

  /** 解析带可选正负序号的 BYDAY token（如 2TU / -1FR / MO） */
  static parseByDayToken(token: string): ByDaySpec | null {
    const v: string = token.trim().toUpperCase();
    const m = /^([+-]?\d+)?(SU|MO|TU|WE|TH|FR|SA)$/.exec(v);
    if (m === null) {
      return null;
    }
    const spec = new ByDaySpec();
    spec.ord = m[1] !== undefined && m[1] !== '' ? Number(m[1]) : 0;
    const code: string = m[2];
    if (code === 'SU') { spec.weekday = 0; }
    else if (code === 'MO') { spec.weekday = 1; }
    else if (code === 'TU') { spec.weekday = 2; }
    else if (code === 'WE') { spec.weekday = 3; }
    else if (code === 'TH') { spec.weekday = 4; }
    else if (code === 'FR') { spec.weekday = 5; }
    else if (code === 'SA') { spec.weekday = 6; }
    return spec;
  }

  /** BYDAY 代码 → getDay() 星期值（0=周日）；2TU / -1FR 等带序号的取后两位 */
  static weekdayFromCode(code: string): number {
    const spec: ByDaySpec | null = RruleUtil.parseByDayToken(code);
    return spec !== null ? spec.weekday : -1;
  }

  /** UNTIL 值：20260913T235959Z / 20260913T235959 / 20260913 */
  static parseUntil(value: string): number {
    const v: string = value.trim().toUpperCase();
    if (/^\d{8}$/.test(v)) {
      return new Date(Number(v.substring(0, 4)), Number(v.substring(4, 6)) - 1,
        Number(v.substring(6, 8)), 23, 59, 59, 999).getTime();
    }
    const m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z?$/.exec(v);
    if (m === null) {
      return 0;
    }
    if (v.endsWith('Z')) {
      return Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3]),
        Number(m[4]), Number(m[5]), Number(m[6]));
    }
    return new Date(Number(m[1]), Number(m[2]) - 1, Number(m[3]),
      Number(m[4]), Number(m[5]), Number(m[6])).getTime();
  }

  /** 去掉 RRULE 中的 COUNT 子句（供计算下一次发生时避免被 COUNT=1 截断） */
  private static stripCount(rrule: string): string {
    return rrule.split(';')
      .filter((part: string): boolean => part.split('=')[0].trim().toUpperCase() !== 'COUNT')
      .join(';');
  }

  /** 将 RRULE 中的 COUNT 替换为指定剩余次数 */
  static withCount(rrule: string, newCount: number): string {
    const out: string[] = [];
    let replaced: boolean = false;
    for (const part of rrule.split(';')) {
      if (part.trim() === '') {
        continue;
      }
      if (part.split('=')[0].trim().toUpperCase() === 'COUNT') {
        out.push(`COUNT=${newCount}`);
        replaced = true;
      } else {
        out.push(part);
      }
    }
    if (!replaced) {
      out.push(`COUNT=${newCount}`);
    }
    return out.join(';');
  }

  /**
   * 计算指定规则在基准时间之后的下一次发生时刻（毫秒）。
   * 窗口长度按 FREQ 与 INTERVAL 动态放大，确保每 N 年（如 INTERVAL=5）也能准确命中。
   */
  static nextOccurrence(rrule: string, currentMs: number): number {
    if (rrule.trim() === '' || currentMs <= 0) {
      return 0;
    }
    const p: ParsedRrule = RruleUtil.parse(rrule);
    if (p.freq === '') {
      return 0;
    }
    let spanDays: number = 730;
    if (p.freq === 'YEARLY') {
      spanDays = Math.max(730, (p.interval * 5 + 2) * 366);
    } else if (p.freq === 'MONTHLY') {
      spanDays = Math.max(730, (p.interval * 13 + 2) * 32);
    } else if (p.freq === 'WEEKLY') {
      spanDays = Math.max(730, (p.interval * 8 + 2) * 7);
    } else if (p.freq === 'DAILY') {
      spanDays = Math.max(730, p.interval * 10 + 30);
    }
    const winEnd: number = currentMs + spanDays * DAY_MS;
    const occs: number[] = RruleUtil.expand(rrule, currentMs, currentMs, winEnd, [], 20);
    for (const occ of occs) {
      if (occ > currentMs) {
        return occ;
      }
    }
    return 0;
  }

  /**
   * 循环待办「完成本轮」推进计算：
   * - 支持 INTERVAL / BYDAY / BYMONTHDAY / BYMONTH / COUNT / UNTIL
   * - 若已达 COUNT=1 或下一次超过 UNTIL，返回 finished=true（调用方应置 COMPLETED 结束系列）
   * - 若含 COUNT>1，返回递减后的 nextRrule（COUNT=N-1）以保持剩余次数准确
   * - 简单按月/按年无 BY* 规则保留月末/闰年钳制（1/31→2/28，2/29→2/28），符合待办直觉
   */
  static advanceTodoRecurrence(rrule: string, baseMs: number, isAllDay: boolean = false): TodoAdvanceResult {
    const res = new TodoAdvanceResult();
    const trimmed: string = rrule.trim();
    if (trimmed === '' || baseMs <= 0) {
      res.finished = true;
      return res;
    }
    const p: ParsedRrule = RruleUtil.parse(trimmed);
    if (p.freq === '') {
      res.finished = true;
      return res;
    }
    if (p.count === 1) {
      res.finished = true;
      return res;
    }

    let nextBase: number = 0;
    const hasComplexBy: boolean = p.byday.length > 0 || p.bymonthday.length > 0 || p.bymonth.length > 0;
    if (!hasComplexBy) {
      const d = new Date(baseMs);
      if (p.freq === 'DAILY') {
        nextBase = new Date(d.getFullYear(), d.getMonth(), d.getDate() + p.interval,
          d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds()).getTime();
      } else if (p.freq === 'WEEKLY') {
        nextBase = new Date(d.getFullYear(), d.getMonth(), d.getDate() + 7 * p.interval,
          d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds()).getTime();
      } else if (p.freq === 'MONTHLY') {
        const totalM: number = d.getFullYear() * 12 + d.getMonth() + p.interval;
        const ny: number = Math.floor(totalM / 12);
        const nm: number = totalM % 12;
        const lastDay: number = new Date(ny, nm + 1, 0).getDate();
        nextBase = new Date(ny, nm, Math.min(d.getDate(), lastDay),
          d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds()).getTime();
      } else if (p.freq === 'YEARLY') {
        const ny: number = d.getFullYear() + p.interval;
        const nm: number = d.getMonth();
        const lastDay: number = new Date(ny, nm + 1, 0).getDate();
        nextBase = new Date(ny, nm, Math.min(d.getDate(), lastDay),
          d.getHours(), d.getMinutes(), d.getSeconds(), d.getMilliseconds()).getTime();
      }
    } else {
      nextBase = RruleUtil.nextOccurrence(RruleUtil.stripCount(trimmed), baseMs);
    }

    if (nextBase <= baseMs) {
      res.finished = true;
      return res;
    }
    if (p.until > 0) {
      const overUntil: boolean = isAllDay
        ? RruleUtil.dayFloor(nextBase) > RruleUtil.dayFloor(p.until)
        : nextBase > p.until;
      if (overUntil) {
        res.finished = true;
        return res;
      }
    }
    res.nextBase = nextBase;
    res.nextRrule = p.count > 1 ? RruleUtil.withCount(trimmed, p.count - 1) : trimmed;
    res.finished = false;
    return res;
  }

  /** 将 BYDAY 列表转为中文星期描述（如 周一、三、五 或 第2个周日 / 最后一个周五） */
  private static formatByDayZh(byday: string[]): string {
    const names: string[] = ['日', '一', '二', '三', '四', '五', '六'];
    const plainDays: string[] = [];
    const ordParts: string[] = [];
    for (const token of byday) {
      const spec: ByDaySpec | null = RruleUtil.parseByDayToken(token);
      if (spec === null || spec.weekday < 0) {
        continue;
      }
      if (spec.ord === 0) {
        plainDays.push(names[spec.weekday]);
      } else if (spec.ord === -1) {
        ordParts.push(`最后一个周${names[spec.weekday]}`);
      } else if (spec.ord < 0) {
        ordParts.push(`倒数第${-spec.ord}个周${names[spec.weekday]}`);
      } else {
        ordParts.push(`第${spec.ord}个周${names[spec.weekday]}`);
      }
    }
    const segs: string[] = [];
    if (plainDays.length > 0) {
      segs.push('周' + plainDays.join('、'));
    }
    for (const op of ordParts) {
      segs.push(op);
    }
    return segs.join('、');
  }

  /** 短标签（用于日程列表/待办行 ↻ 徽标） */
  static describeShort(rrule: string): string {
    const trimmed: string = rrule.trim();
    if (trimmed === '') {
      return '';
    }
    const p: ParsedRrule = RruleUtil.parse(trimmed);
    if (p.freq === '') {
      return '自定义循环';
    }
    if (p.freq === 'WEEKLY' && p.interval === 1 && p.bymonth.length === 0 &&
      p.bymonthday.length === 0 && RruleUtil.isWorkdayByDay(p.byday)) {
      return '工作日';
    }
    let head: string = '';
    if (p.freq === 'DAILY') {
      head = p.interval > 1 ? `每${p.interval}天` : '每天';
    } else if (p.freq === 'WEEKLY') {
      head = p.interval > 1 ? `每${p.interval}周` : '每周';
      if (p.byday.length > 0) {
        const wdStr: string = RruleUtil.formatByDayZh(p.byday);
        if (wdStr !== '') {
          head += wdStr.startsWith('周') ? wdStr.substring(1) : wdStr;
        }
      }
    } else if (p.freq === 'MONTHLY') {
      head = p.interval > 1 ? `每${p.interval}个月` : '每月';
      if (p.bymonthday.length === 1 && p.bymonthday[0] === -1) {
        head += '最后一天';
      } else if (p.bymonthday.length > 0) {
        head += p.bymonthday.map((d: number): string => d < 0 ? `倒数第${-d}天` : `${d}日`).join('、');
      } else if (p.byday.length > 0) {
        head += RruleUtil.formatByDayZh(p.byday);
      }
    } else if (p.freq === 'YEARLY') {
      head = p.interval > 1 ? `每${p.interval}年` : '每年';
      if (p.bymonth.length > 0) {
        head += p.bymonth.map((m: number): string => `${m}月`).join('、');
      }
      if (p.bymonthday.length === 1 && p.bymonthday[0] === -1) {
        head += '最后一天';
      } else if (p.bymonthday.length > 0) {
        head += p.bymonthday.map((d: number): string => d < 0 ? `倒数第${-d}天` : `${d}日`).join('、');
      } else if (p.byday.length > 0) {
        head += RruleUtil.formatByDayZh(p.byday);
      }
    } else {
      head = '自定义循环';
    }
    return head;
  }

  /** 完整中文描述（含结束条件，供编辑页与自定义弹窗实时预览） */
  static describe(rrule: string): string {
    const shortStr: string = RruleUtil.describeShort(rrule);
    if (shortStr === '') {
      return '不重复';
    }
    const p: ParsedRrule = RruleUtil.parse(rrule);
    if (p.count > 0) {
      return `${shortStr} · 共${p.count}次`;
    }
    if (p.until > 0) {
      const d = new Date(p.until);
      const pad = (n: number): string => n < 10 ? '0' + n : String(n);
      return `${shortStr} · 截至 ${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
    }
    return shortStr;
  }
}
