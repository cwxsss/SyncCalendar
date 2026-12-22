// entry/src/main/ets/common/CardDataService.ets
// 服务卡片数据：从本地库取"今天起"的日程（含 RRULE 展开），输出 JSON 给卡片渲染
import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { CalSource } from './AccountStore';
import { preferences } from '@kit.ArkData';
import { CalendarDataService, DisplayEvent } from './CalendarDataService';
import { AppSettings } from './AppSettings';
import { LunarUtil, addLocalDays, dayStartMs, normalizeSingleDayIfFestival } from './LunarUtil';
import { LogUtil } from './LogUtil';
import { TimelineUtil, DayTimeline, TimelineBlock } from './TimelineUtil';

/** 卡片单条日程（按天分组：组内全天事件在前、有时间的按开始时间排序） */
export class CardItem {
  title: string = '';
  time: string = '';      // 开始时间 '08:30' / '全天'
  endTime: string = '';   // 结束时间 '10:00'（全天事件为空）
  date: string = '';      // '9月15日'
  calName: string = '';   // 所属日历本名称（列表模式卡片右侧展示，颜色同日历本）
  showDate: boolean = false; // 是否为当天分组的第一条（卡片上渲染日期头）
  color: string = '#007DFF';
  // 当前时间红线：start/end 为日程实际起止毫秒（用于定位"现在"位置）；
  // showNowLine 表示该日程上方应绘制红线，isNow 表示该日程正在进行中
  startMs: number = 0;
  endMs: number = 0;
  showNowLine: boolean = false; // 红线画在该日程上方
  isNow: boolean = false;       // 该日程正在进行中
  nowLineBelow: boolean = false; // 今天所有有时间日程已结束：红线画在最后一条下方
  location: string = '';        // 地点
  dateTag: string = '';         // '今天' | '明天' | '后天' | '10/31' (多日显示用)
}

/** 卡片按天分组数据（3天 / 7天 多日日历卡片使用） */
export class CardDayGroup {
  dateKey: number = 0;          // 当天 0 点毫秒
  dateLabel: string = '';       // '今天 · 10月30日' / '明天 · 10月31日'
  shortDate: string = '';       // '10月30日'
  weekday: string = '';         // '周五'
  lunar: string = '';           // '九月三十'
  isToday: boolean = false;
  count: number = 0;            // 当天日程数
  items: CardItem[] = [];       // 当天日程列表（全天在前、时间升序）
}

/** 当前月份卡片格子。day=0 表示月初前的空位。 */
export class MonthCell {
  day: number = 0;
  dateMs: number = 0;
  eventCount: number = 0;
  todoCount: number = 0;
  isToday: boolean = false;
}

/** 卡片「全天/跨天」日程（**必须带 eventKey**，否则卡片侧 ForEach 的 key 会重复 → 只渲染出第一条） */
export class CardAllDay {
  eventKey: string = '';
  title: string = '';
  color: string = '#007DFF';
  isAllDay: boolean = true;
}

/** 待办卡片单条（4x4 / 6x4 列表用，带 localId 以支持卡片内直接打勾） */
export class TodoCardItem {
  /** 本地库主键 —— 卡片"打勾完成"时靠它定位要改哪一行 */
  id: number = 0;
  title: string = '';
  /** 截止时间文字：'今天 18:00' / '明天' / '无日期' */
  dueText: string = '';
  /**
   * 副行文字：截止时间 · 日历本（与 App 内 todoSubtitle 同款呈现）。
   * 在数据侧拼好，卡片侧直接显示，避免各卡片各拼一遍导致不一致。
   */
  subText: string = '';
  color: string = '#007DFF';
  calName: string = '';
  /** 是否已完成（已完成的不出现在待办卡片列表里，此字段留作扩展） */
  completed: boolean = false;
}

/** 卡片整体数据 */
export class CardData {
  eventsJson: string = '[]';
  dateText: string = '';
  lunarText: string = '';
  // 2x2 卡片强化：月-日（x月x日，年份冗余故省略）/ 星期 / 今日日程条数
  dateMd: string = '';
  weekday: string = '';
  todayCount: number = 0;
  ongoingCount: number = 0; // 此刻正在进行的日程条数（2x2 卡片红点提示用）
  /** 下一项日程的轻量倒计时文案，供小尺寸卡片直接展示 */
  nextEventText: string = '';
  monthTitle: string = '';
  monthGridJson: string = '[]';
  // 2x4 卡片右侧「正在进行」列表：与 eventsJson 同结构（CardItem[]），只含此刻进行中/下一个日程
  ongoingJson: string = '[]';
  // 4x4 / 6x4 卡片：今日 0-23 时间轴（TimelineBlock[] JSON）与当前时间纵向比例
  timelineJson: string = '[]';
  nowRatio: number = 0;    // 当前时间在当天时间轴上的比例（0~1），卡片画红线用
  nowLabel: string = '';   // 当前时间文字（如 '14:05'）
  allDayJson: string = '[]'; // 全天/跨天日程（CardAllDay[] JSON，卡片画在最上方）
  // 列表模式：当前显示日的"行"式日程（CardItem[]，按全天在前、时间升序；无红线）
  listJson: string = '[]';
  // 日程显示方式：'timeline' | 'list'（与 App 内设置联动；列表模式卡片不画红线）
  displayStyle: string = 'timeline';
  // ===== 卡片翻页（上一天 / 下一天 / 回到今天）=====
  dayOffset: number = 0;    // 相对今天的天数偏移（0=今天）
  isToday: boolean = true;  // 当前显示的是否为今天（非今天不画红线）
  selectedDate: number = 0; // 当前卡片显示的那一天 0 点毫秒（点卡片进入日历时定位到这一天）
  dayCount: number = 0;     // 当前显示日的日程条数（含全天）
  // ===== 3天 / 7天 多日卡片 =====
  cardDays: number = 1;      // 1 | 3 | 7
  daysRangeText: string = ''; // '10月30日 - 11月1日' / '未来3天'
  rangeCount: number = 0;    // 当前所选天数范围内的全部日程总数
  multiDayJson: string = '[]'; // CardDayGroup[] JSON（供多日列表渲染）
  nextRefreshMinutes: number = 30; // 智能计算的下次最佳刷新间隔（分钟，紧贴下一日程起止时刻）
  // ===== 待办卡片专用字段（isTodoCard=true 时才有效）=====
  /** 待办卡片列表：TodoCardItem[] JSON（按截止时间升序，未完成在前） */
  todoListJson: string = '[]';
  /** 未完成待办总数（2x2 / 2x4 卡片大数字） */
  todoCount: number = 0;
  /** 今日到期待办数（卡片副标题用） */
  todoTodayCount: number = 0;
  /** 已逾期待办数（卡片提醒用） */
  todoOverdueCount: number = 0;
  /** 是否待办卡片（卡片侧据此切换渲染分支） */
  isTodoCard: boolean = false;
}

interface FormOffsetInfo {
  offset: number;
  setAt: number;
  dayStartMs: number;
}

export class CardDataService {
  private static readonly MAX_ITEMS: number = 50;
  // 已添加卡片的 formId 注册表（同进程内有效）
  private static formIds: string[] = [];
  // formIds 持久化（App 重启后内存注册表会清空，从 preferences 恢复，保证推送不丢卡片）
  private static readonly PREF_STORE: string = 'card_form_ids';
  private static readonly PREF_KEY: string = 'form_ids';
  // 每张卡片的"翻页偏移"（formId → 相对今天的天数）。带时间戳与所属日期，防跨天滞留显示昨天。
  private static offsetMap: Map<string, FormOffsetInfo> = new Map<string, FormOffsetInfo>();

  static setDayOffset(formId: string, off: number): void {
    if (off === 0) {
      CardDataService.offsetMap.delete(formId);
      return;
    }
    const now = Date.now();
    CardDataService.offsetMap.set(formId, {
      offset: off,
      setAt: now,
      dayStartMs: CardDataService.startOfDay(now)
    });
  }

  static getDayOffset(formId: string): number {
    const info = CardDataService.offsetMap.get(formId);
    if (info === undefined) {
      return 0;
    }
    const now = Date.now();
    const todayStart = CardDataService.startOfDay(now);
    // 1. 如果已跨天，翻页偏移自动失效，重置回今天（避免隔天打开仍然显示"昨天"）
    if (info.dayStartMs !== todayStart) {
      CardDataService.offsetMap.delete(formId);
      return 0;
    }
    // 2. 如果翻页不是今天（offset !== 0），超过 15 分钟无操作，自动归位回今天
    if (now - info.setAt > 15 * 60 * 1000) {
      CardDataService.offsetMap.delete(formId);
      return 0;
    }
    return info.offset;
  }

  static clearDayOffset(formId: string): void {
    CardDataService.offsetMap.delete(formId);
  }

  /** 计算卡片下一次应当刷新的时间间隔（分钟）：紧贴下一个日程的开始、结束时刻或保底 30 分钟 / 跨天午夜 */
  static calcNextRefreshMinutes(events: DisplayEvent[], todos: DisplayEvent[] = []): number {
    const now = Date.now();
    const dNow = new Date(now);
    // 次日凌晨 00:00:30
    const tomorrowMidnight = new Date(dNow.getFullYear(), dNow.getMonth(), dNow.getDate() + 1, 0, 0, 30).getTime();

    // 默认保底：30 分钟后或午夜
    let targetMs = Math.min(now + 30 * 60 * 1000, tomorrowMidnight);

    for (const e of events) {
      if (e.isAllDay) {
        continue;
      }
      // 临近开始或正在进行时刷新倒计时和时间轴，空闲时仍采用较长周期。
      if (e.endTime > now && e.startTime <= now + 15 * 60000) {
        targetMs = Math.min(targetMs, now + 5 * 60000);
      }
      // 任何定时日程的开始时刻（即将变为"进行中"）
      if (e.startTime > now && e.startTime < targetMs) {
        targetMs = e.startTime;
      }
      // 任何定时日程的结束时刻（即将结束"进行中"）
      if (e.endTime > now && e.endTime < targetMs) {
        targetMs = e.endTime;
      }
    }

    // 待办可能不在日历内显示，仍需在到期后重算逾期计数。
    for (const todo of todos) {
      if (!todo.completed && !todo.isAllDay && todo.endTime > now) {
        targetMs = Math.min(targetMs, todo.endTime);
      }
    }
    const diffMs = targetMs - now;
    // 鸿蒙系统限制：formProvider.setFormNextRefreshTime 要求 waitMinutes >= 5
    return Math.max(5, Math.ceil(diffMs / 60000));
  }

  /**
   * 智能预约下一次卡片刷新时间点，确保在日程开始、日程结束、跨天或保底周期触发
   */
  static scheduleNextRefresh(formId: string, minutes: number = 30): void {
    if (!formId) {
      return;
    }
    const waitMinutes = Math.max(5, minutes);
    const now = Date.now();
    const deadline = now + waitMinutes * 60000;
    const scheduled = CardDataService.scheduledAt.get(formId) ?? 0;
    if (scheduled > now && scheduled <= deadline) { return; }
    try {
      formProvider.setFormNextRefreshTime(formId, waitMinutes).then((): void => {
        CardDataService.scheduledAt.set(formId, deadline);
        LogUtil.write(`卡片 ${formId} 已预约智能刷新：${waitMinutes} 分钟后（预计 ${new Date(Date.now() + waitMinutes * 60000).toLocaleTimeString()}）`);
      }).catch((err: BusinessError): void => {
        LogUtil.write(`卡片 ${formId} 预约刷新异常: code=${err.code ?? ''} message=${err.message}`);
      });
    } catch (err) {
      // 容错
    }
  }

  // 每张卡片的日程显示天数跨度（formId → 1 | 3 | 7）
  private static formDays: Map<string, number> = new Map<string, number>();

  static setCardDays(formId: string, days: number): void {
    CardDataService.formDays.set(formId, days);
  }
  static getCardDays(formId: string): number {
    return CardDataService.formDays.get(formId) ?? 0;
  }
  static clearCardDays(formId: string): void {
    CardDataService.formDays.delete(formId);
  }

  // 卡片扩展和主应用是不同进程。翻页由扩展写，主应用推送时读取各自的视图。
  private static viewPath(context: common.Context, id: string): string {
    return context.filesDir + '/card_view_' + encodeURIComponent(id);
  }

  static saveView(context: common.Context, id: string): void {
    try {
      const path = CardDataService.viewPath(context, id);
      const info = CardDataService.offsetMap.get(id);
      const file = fs.openSync(path + '.tmp', fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify([CardDataService.getCardDays(id), info?.offset ?? 0,
          info?.setAt ?? 0, info?.dayStartMs ?? 0]));
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(path + '.tmp', path);
    } catch (_) { LogUtil.write('保存卡片视图失败'); }
  }

  static restoreView(context: common.Context, id: string): void {
    try {
      const path = CardDataService.viewPath(context, id);
      if (!fs.accessSync(path)) { return; }
      const values = JSON.parse(fs.readTextSync(path)) as number[];
      if (values.length !== 4) { return; }
      CardDataService.formDays.set(id, values[0]);
      CardDataService.offsetMap.set(id, { offset: values[1], setAt: values[2], dayStartMs: values[3] });
    } catch (_) { LogUtil.write('读取卡片视图失败'); }
  }

  /** 注册表只作为系统查询不可用、预览和刚添加卡片时的补充。 */
  private static registryQueue: Promise<void> = Promise.resolve();

  private static changeRegistration(context: common.Context, id: string, add: boolean): Promise<void> {
    const task = CardDataService.registryQueue.then(async (): Promise<void> => {
      await CardDataService.loadPersistedFormIds(context);
      if (add === CardDataService.formIds.includes(id)) { return; }
      if (add) { CardDataService.formIds.push(id); }
      else { CardDataService.formIds = CardDataService.formIds.filter((x: string): boolean => x !== id); }
      await CardDataService.saveFormIds(context);
    });
    CardDataService.registryQueue = task.catch((): void => {});
    return task;
  }
  static async registerForm(context: common.Context, formId: string): Promise<void> {
    if (formId !== '') { await CardDataService.changeRegistration(context, formId, true); }
  }

  /** 注销卡片：内存 + 持久化 */
  static async unregisterForm(context: common.Context, formId: string): Promise<void> {
    CardDataService.scheduledAt.delete(formId);
    CardDataService.clearDayOffset(formId);
    CardDataService.clearCardDays(formId);
    try {
      const path = CardDataService.viewPath(context, formId);
      if (fs.accessSync(path)) { fs.unlinkSync(path); }
    } catch (_) {}
    await CardDataService.changeRegistration(context, formId, false);
  }

  private static async saveFormIds(context: common.Context): Promise<void> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, CardDataService.PREF_STORE);
      await store.put(CardDataService.PREF_KEY, CardDataService.formIds.join(','));
      await store.flush();
    } catch (err) {
      const e = err as BusinessError;
      console.error(`保存 formIds 失败: ${e.message}`);
    }
  }

  private static async loadPersistedFormIds(context: common.Context): Promise<void> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, CardDataService.PREF_STORE);
      const raw: string = await store.get(CardDataService.PREF_KEY, '') as string;
      for (const id of raw.split(',')) {
        if (id !== '' && !CardDataService.formIds.includes(id)) {
          CardDataService.formIds.push(id);
        }
      }
    } catch (err) {
      // 读取失败则仅用内存注册表
    }
  }

  private static scheduledAt: Map<string, number> = new Map();
  private static pendingTodos: Map<number, boolean> = new Map();
  private static requestedIds: Set<string> = new Set();
  private static allRequested: boolean = false;
  private static draining: Promise<void> | undefined = undefined;

  static setPendingTodo(id: number, done?: boolean): void {
    if (done === undefined) { CardDataService.pendingTodos.delete(id); }
    else { CardDataService.pendingTodos.set(id, done); }
  }

  // 大账号连续写入时限制整月重算频率，最终刷新不受节流影响。
  private static lastBookPush: number = 0;

  static onBookSaved(context: common.Context): void {
    if (Date.now() - CardDataService.lastBookPush < 3000) { return; }
    CardDataService.lastBookPush = Date.now();
    CardDataService.pushToAllForms(context);
  }

  static onSystemUpdate(context: common.Context, id: string): Promise<void> {
    CardDataService.scheduledAt.delete(id);
    CardDataService.requestedIds.add(id);
    return CardDataService.pushToAllForms(context);
  }

  static pushToAllForms(context: common.Context): Promise<void> {
    CardDataService.allRequested = true;
    return CardDataService.enqueue(context);
  }

  static pushForm(context: common.Context, id: string): Promise<void> {
    CardDataService.requestedIds.add(id);
    return CardDataService.enqueue(context);
  }

  // 合并同一时刻的请求；读取或发送途中再出变更时，下一轮一定重新查库。
  private static enqueue(context: common.Context): Promise<void> {
    if (CardDataService.draining === undefined) {
      CardDataService.draining = Promise.resolve().then(async (): Promise<void> => {
        try {
          while (CardDataService.allRequested || CardDataService.requestedIds.size > 0) {
            const all = CardDataService.allRequested;
            const ids = CardDataService.requestedIds;
            CardDataService.allRequested = false;
            CardDataService.requestedIds = new Set<string>();
            try {
              await CardDataService.publish(context, all, ids);
            } catch (err) {
              LogUtil.write('卡片批量刷新失败：' + (err as BusinessError).message);
            }
          }
        } finally {
          CardDataService.draining = undefined;
        }
      });
    }
    return CardDataService.draining;
  }

  private static async publish(context: common.Context, all: boolean, ids: Set<string>): Promise<void> {
    if (all) {
      await CardDataService.registryQueue;
      await CardDataService.loadPersistedFormIds(context);
      for (const id of CardDataService.formIds) { ids.add(id); }
      try {
        const running = await formProvider.getPublishedRunningFormInfos();
        for (const form of running) {
          if (form.formId) { ids.add(form.formId); }
        }
      } catch (err) {
        LogUtil.write('系统卡片列表暂不可用，使用已登记实例：' + (err as BusinessError).message);
      }
    }
    if (ids.size === 0) { return; }
    const sources = await CalendarDataService.loadSources(context);
    const todos = await CalendarDataService.loadTodos(context, sources);
    for (const todo of todos) {
      const done = CardDataService.pendingTodos.get(todo.id);
      if (done !== undefined) { todo.completed = done; }
    }
    const todoData = CardDataService.buildTodoCardData(todos);
    const defaultDays = await AppSettings.getCardDaysRange(context);
    const groups = new Map<string, Promise<CardData>>();
    const updates: Promise<void>[] = [];
    for (const id of ids) {
      CardDataService.restoreView(context, id);
      const offset = CardDataService.getDayOffset(id);
      const days = CardDataService.getCardDays(id) || defaultDays;
      const key = offset + '_' + days;
      let data = groups.get(key);
      if (data === undefined) {
        data = CardDataService.buildCardData(context, offset, days, sources, todos, todoData);
        groups.set(key, data);
      }
      updates.push(CardDataService.deliver(context, id, data));
    }
    await Promise.all(updates);
  }

  private static async deliver(context: common.Context, id: string, data: Promise<CardData>): Promise<void> {
    try {
      const snapshot = await data;
      if (CardDataService.allRequested || CardDataService.requestedIds.has(id)) { return; }
      const binding = formBindingData.createFormBindingData(snapshot);
      try {
        await formProvider.updateForm(id, binding);
      } catch (err) {
        const code = (err as BusinessError).code;
        if (code !== 16500050 && code !== 16500060) { throw err as Error; }
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 250); });
        if (CardDataService.allRequested || CardDataService.requestedIds.has(id)) { return; }
        await formProvider.updateForm(id, binding);
      }
      CardDataService.scheduleNextRefresh(id, snapshot.nextRefreshMinutes);
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write('卡片更新失败 ' + id + ' code=' + e.code);
      if (e.code === 16501001) { await CardDataService.unregisterForm(context, id); }
    }
  }

  private static startOfDay(ms: number): number {
    const d = new Date(ms);
    return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  }

  /** 卡片行结束时间文字：全天/跨天或单点待办（起止相同）留空，避免重复显示同一时间 */
  private static formatCardEndTime(e: DisplayEvent, isDayLong: boolean, de: Date,
    pad: (n: number) => string): string {
    if (isDayLong || (e.kind === 'todo' && e.endTime === e.startTime)) {
      return '';
    }
    return `${pad(de.getHours())}:${pad(de.getMinutes())}`;
  }

  /** 构建卡片数据。
   *  @param dayOffset 相对"今天"的天数偏移（卡片翻页用：负数=过去，0=今天，正数=未来）
   *                   非今天时不输出 nowRatio（红线不显示）。 */
  private static async buildCardData(context: common.Context, dayOffset: number, targetDays: number,
    sources: CalSource[], monthTodos: DisplayEvent[], td: CardData): Promise<CardData> {
      const data = new CardData();
      if (targetDays !== 3 && targetDays !== 7) {
        targetDays = 1;
      }
      data.cardDays = targetDays;
      LogUtil.init(context);
      const now = new Date();
      const weekCn: string[] = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];
      const fullWeekCn: string[] = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
      const todayStart: number = CardDataService.startOfDay(now.getTime());
      const baseStart: number = addLocalDays(todayStart, dayOffset); // 当前卡片显示的"那一天"0 点
      const base: Date = new Date(baseStart);
      const prefix: string = dayOffset === 0 ? '今天 ' : (dayOffset === 1 ? '明天 ' :
        (dayOffset === -1 ? '昨天 ' : ''));
      data.dateText = `${prefix}${base.getMonth() + 1}月${base.getDate()}日 ${weekCn[base.getDay()]}`;
      data.lunarText = LunarUtil.lunarDayText(baseStart);
      data.dateMd = `${base.getMonth() + 1}月${base.getDate()}日`;
      data.weekday = fullWeekCn[base.getDay()];
      data.dayOffset = dayOffset;
      data.isToday = dayOffset === 0;
      data.selectedDate = baseStart; // 卡片当前显示日 0 点毫秒（点卡片进入日历时定位用）
      const start: number = Math.min(baseStart, new Date(now.getFullYear(), now.getMonth(), 1).getTime());
      const end: number = addLocalDays(Math.max(baseStart, todayStart), 60);
      const events: DisplayEvent[] = await CalendarDataService.loadEvents(context, start, end, sources);
      data.todoListJson = td.todoListJson;
      data.todoCount = td.todoCount;
      data.todoTodayCount = td.todoTodayCount;
      data.todoOverdueCount = td.todoOverdueCount;
      const showTodos: boolean = await AppSettings.getShowTodosInCalendar(context);
      if (showTodos) {
        for (const t of monthTodos) {
          const projected = CalendarDataService.projectTodoForCalendar(t, false);
          if (projected !== null) {
            events.push(projected);
          }
        }
      }
      // 1) 过滤：保留"今天 0 点以来"的日程（今天已结束的也显示，否则重复日程的
      //    第一次发生会被隐藏，表现为"第一次不显示、第二次及以后显示"）；
      //    ⚠️ 必须严格 > todayKey，或者当天开始的日程。排他性结束于今天 00:00:00 的日程属于昨天，切勿混入今天！
      const todayKey: number = CardDataService.startOfDay(now.getTime());
      const upcoming: DisplayEvent[] = events
        .filter((e: DisplayEvent): boolean => e.endTime > todayKey || (e.startTime >= todayKey && e.endTime >= e.startTime));

      // 月历格子按当前月份生成，日程和未完成待办各自显示数量。
      const monthYear = now.getFullYear();
      const monthIndex = now.getMonth();
      data.monthTitle = `${monthYear}年${monthIndex + 1}月`;
      const monthDays = new Date(monthYear, monthIndex + 1, 0).getDate();
      const monthLeading = new Date(monthYear, monthIndex, 1).getDay();
      const cells: MonthCell[] = [];
      for (let i = 0; i < monthLeading; i++) {
        cells.push(new MonthCell());
      }
      for (let day = 1; day <= monthDays; day++) {
        const cell = new MonthCell();
        cell.day = day;
        cell.dateMs = new Date(monthYear, monthIndex, day).getTime();
        const cellStart = cell.dateMs;
        const cellEnd = addLocalDays(cellStart, 1);
        cell.eventCount = events.filter((e: DisplayEvent): boolean =>
          e.endTime > cellStart && e.startTime < cellEnd && e.kind !== 'todo').length;
        cell.todoCount = monthTodos.filter((e: DisplayEvent): boolean => {
          const anchor = e.startTime > 0 ? e.startTime : e.dtstart;
          return !e.completed && anchor >= cellStart && anchor < cellEnd;
        }).length;
        cell.isToday = cellStart === todayKey;
        cells.push(cell);
      }
      while (cells.length % 7 !== 0) {
        cells.push(new MonthCell());
      }
      data.monthGridJson = JSON.stringify(cells);

      const dayKey = (ms: number): number => CardDataService.startOfDay(ms);
      const spansDays = (e: DisplayEvent): boolean => {
        if (normalizeSingleDayIfFestival(e.title, e.startTime, e.endTime, e.isAllDay) !== null) {
          return false;
        }
        const effectiveEnd = (e.endTime > e.startTime) ? (e.endTime - 1) : e.startTime;
        return dayKey(effectiveEnd) > dayKey(e.startTime);
      };
      // 已开始的跨天日程按全天展示（不参与时间轴定位）
      const isDayLong = (e: DisplayEvent): boolean => e.isAllDay || spansDays(e);
      const groups = new Map<number, DisplayEvent[]>();
      for (const e of upcoming) {
        // 跨天且已开始：归今天；其余归开始日
        const key: number = spansDays(e) && dayKey(e.startTime) < todayKey
          ? todayKey : dayKey(e.startTime);
        const arr = groups.get(key);
        if (arr === undefined) {
          groups.set(key, [e]);
        } else {
          arr.push(e);
        }
      }
      const dayKeys: number[] = Array.from(groups.keys()).sort((a: number, b: number): number => a - b);

      const items: CardItem[] = [];
      const p = (n: number): string => n < 10 ? '0' + n : String(n);
      outer:
      for (const key of dayKeys) {
        // 日期头文字由分组日期生成（与列表视图一致：第一天就是"今天"），
        // 不能用事件的 startTime——跨天日程归组到今天后，日期头仍是开始日会造成"从开始显示"的假象
        const gd = new Date(key);
        const dateLabel: string = key === todayKey
          ? '今天'
          : `${gd.getMonth() + 1}月${gd.getDate()}日`;
        const list = groups.get(key) as DisplayEvent[];
        const allDay = list.filter((e: DisplayEvent): boolean =>
          e.isAllDay || spansDays(e)); // 跨天日程按全天展示
        const timed = list.filter((e: DisplayEvent): boolean =>
          !e.isAllDay && !spansDays(e))
          .sort((a: DisplayEvent, b: DisplayEvent): number => a.startTime - b.startTime);
        const ordered: DisplayEvent[] = allDay.concat(timed);
        for (let i = 0; i < ordered.length; i++) {
          if (items.length >= CardDataService.MAX_ITEMS) {
            break outer;
          }
          const e = ordered[i];
          const isDayLong: boolean = e.isAllDay || spansDays(e);
          const d = new Date(e.startTime);
          const item = new CardItem();
          item.title = e.title === '' ? '(无标题)' : e.title;
          item.time = isDayLong ? '全天' : `${p(d.getHours())}:${p(d.getMinutes())}`;
          if (isDayLong) {
            item.endTime = '';
          } else {
            const de = new Date(e.endTime);
            item.endTime = CardDataService.formatCardEndTime(e, false, de, p);
          }
          item.date = dateLabel;
          item.showDate = i === 0; // 当天分组第一条 → 卡片上显示日期头
          item.color = e.color;
          // 红线定位：记录实际起止毫秒（用于卡片渲染时判断"现在"位置）
          item.startMs = e.startTime;
          item.endMs = e.endTime;
          items.push(item);
        }
      }
      // 红线逻辑：仅对"今天"分组、且为"有时间"的日程生效（全天/跨天按全天展示，不参与时间轴定位）
      const nowMs: number = Date.now();
      let linePlaced: boolean = false;
      // 1) 正在进行的日程（start<=now<end）→ 红线画在其上方，并标记 isNow
      for (const it of items) {
        if (it.date === '今天' && it.time !== '全天' && it.startMs <= nowMs && nowMs < it.endMs) {
          it.isNow = true;
          it.showNowLine = true;
          linePlaced = true;
          break;
        }
      }
      // 2) 否则：红线画在"下一个尚未开始"的有时间日程上方
      if (!linePlaced) {
        for (const it of items) {
          if (it.date === '今天' && it.time !== '全天' && it.startMs > nowMs) {
            it.showNowLine = true;
            linePlaced = true;
            break;
          }
        }
      }
      // 3) 否则：今天所有有时间日程均已结束 → 红线画在最后一条下方（标记"今日已结束"）
      if (!linePlaced) {
        for (let k = items.length - 1; k >= 0; k--) {
          const it = items[k];
          if (it.date === '今天' && it.time !== '全天') {
            it.nowLineBelow = true;
            linePlaced = true;
            break;
          }
        }
      }
      // 进行中条数：用于 2x2 卡片红点提示
      data.ongoingCount = items.filter((i: CardItem): boolean => i.isNow).length;
      data.eventsJson = JSON.stringify(items);
      // 今日日程条数：item.date === '今天' 的均为今天分组（含全天/跨天进行中）
      data.todayCount = items.filter((i: CardItem): boolean => i.date === '今天').length;

      // ===== 3天 / 7天 多日日历数据组装 =====
      const multiDayGroups: CardDayGroup[] = [];
      const numDays: number = targetDays > 1 ? targetDays : 1;
      const endDayDate = new Date(addLocalDays(baseStart, numDays - 1));
      if (numDays === 3) {
        data.daysRangeText = dayOffset === 0
          ? `未来3天 (${base.getMonth() + 1}/${base.getDate()}-${endDayDate.getMonth() + 1}/${endDayDate.getDate()})`
          : `${base.getMonth() + 1}月${base.getDate()}日-${endDayDate.getMonth() + 1}月${endDayDate.getDate()}日`;
      } else if (numDays === 7) {
        data.daysRangeText = dayOffset === 0
          ? `未来7天 (${base.getMonth() + 1}/${base.getDate()}-${endDayDate.getMonth() + 1}/${endDayDate.getDate()})`
          : `${base.getMonth() + 1}月${base.getDate()}日-${endDayDate.getMonth() + 1}月${endDayDate.getDate()}日`;
      } else {
        data.daysRangeText = data.dateText;
      }

      for (let di = 0; di < numDays; di++) {
        const curDayStart: number = addLocalDays(baseStart, di);
        const curDayEnd: number = addLocalDays(curDayStart, 1);
        const cd: Date = new Date(curDayStart);
        const grp = new CardDayGroup();
        grp.dateKey = curDayStart;
        grp.isToday = (curDayStart === todayStart);
        grp.shortDate = `${cd.getMonth() + 1}月${cd.getDate()}日`;
        grp.weekday = weekCn[cd.getDay()];
        grp.lunar = LunarUtil.lunarDayText(curDayStart);
        if (grp.isToday) {
          grp.dateLabel = `今天 · ${grp.shortDate} ${grp.weekday}`;
        } else if (curDayStart === addLocalDays(todayStart, 1)) {
          grp.dateLabel = `明天 · ${grp.shortDate} ${grp.weekday}`;
        } else if (curDayStart === addLocalDays(todayStart, 2)) {
          grp.dateLabel = `后天 · ${grp.shortDate} ${grp.weekday}`;
        } else {
          grp.dateLabel = `${grp.shortDate} ${grp.weekday}`;
        }

        const dayEvs: DisplayEvent[] = events.filter((e: DisplayEvent): boolean => {
          const startDay = CardDataService.startOfDay(e.startTime);
          let endDay = startDay;
          const fest: number[] | null = normalizeSingleDayIfFestival(e.title, e.startTime, e.endTime, e.isAllDay);
          if (fest !== null) {
            endDay = dayStartMs(fest[1]);
          } else {
            const effectiveEnd = (e.endTime > e.startTime) ? (e.endTime - 1) : e.startTime;
            endDay = CardDataService.startOfDay(effectiveEnd);
          }
          return curDayStart >= startDay && curDayStart <= endDay;
        });
        const dayAllDay = dayEvs.filter((e: DisplayEvent): boolean => e.isAllDay || spansDays(e));
        const dayTimed = dayEvs.filter((e: DisplayEvent): boolean => !e.isAllDay && !spansDays(e))
          .sort((a: DisplayEvent, b: DisplayEvent): number => a.startTime - b.startTime);

        for (const e of dayAllDay.concat(dayTimed)) {
          const isDayLong: boolean = e.isAllDay || spansDays(e);
          const ds = new Date(e.startTime);
          const de = new Date(e.endTime);
          const it = new CardItem();
          it.title = e.title === '' ? '(无标题)' : e.title;
          it.time = isDayLong ? '全天' : `${p(ds.getHours())}:${p(ds.getMinutes())}`;
          it.endTime = CardDataService.formatCardEndTime(e, isDayLong, de, p);
          it.date = grp.dateLabel;
          it.calName = e.calName;
          it.color = e.color;
          it.location = e.location;
          it.startMs = e.startTime;
          it.endMs = e.endTime;
          it.isNow = grp.isToday && !isDayLong && e.startTime <= nowMs && nowMs < e.endTime;
          it.dateTag = grp.isToday ? '今天' : (curDayStart === addLocalDays(todayStart, 1) ? '明天' : (curDayStart === addLocalDays(todayStart, 2) ? '后天' : `${cd.getMonth() + 1}/${cd.getDate()}`));
          grp.items.push(it);
        }
        grp.count = grp.items.length;
        // ⭐ 优化：显示未来7天和未来3天时（numDays > 1），如果没有日程和待办（grp.count === 0），
        // 则不显示该天日期（不加入 multiDayGroups），彻底节省卡片有限的空间！
        if (numDays <= 1 || grp.count > 0) {
          multiDayGroups.push(grp);
        }
      }
      data.multiDayJson = JSON.stringify(multiDayGroups);
      data.rangeCount = multiDayGroups.reduce((acc: number, g: CardDayGroup): number => acc + g.count, 0);

      // ===== 2x4 卡片右侧：**当前时间之后最近的若干条**日程（卡片可滚动，最多 15 条）=====
      // 规则：只取"还没开始"的有时间日程（startTime >= now），
      //      **排除全天 / 跨天**，按开始时间升序取前 2 条。
      //      不再区分"进行中 / 即将开始" —— 卡片上不再显示这些字样。
      const upcomingNext: DisplayEvent[] = upcoming
        .filter((e: DisplayEvent): boolean => !isDayLong(e) && e.startTime >= nowMs)
        .sort((a: DisplayEvent, b: DisplayEvent): number => a.startTime - b.startTime);
      if (upcomingNext.length > 0) {
        const nextStart = upcomingNext[0].startTime;
        const minutes = Math.max(0, Math.ceil((nextStart - nowMs) / 60000));
        const nextDate = new Date(nextStart);
        const todayStartForNext = CardDataService.startOfDay(nowMs);
        const tomorrowStartForNext = addLocalDays(todayStartForNext, 1);
        const hm = `${p(nextDate.getHours())}:${p(nextDate.getMinutes())}`;
        if (minutes <= 15) {
          data.nextEventText = `下一项还有 ${minutes} 分钟`;
        } else if (CardDataService.startOfDay(nextStart) === todayStartForNext) {
          data.nextEventText = `下一项 今天 ${hm}`;
        } else if (CardDataService.startOfDay(nextStart) === tomorrowStartForNext) {
          data.nextEventText = `下一项 明天 ${hm}`;
        } else {
          data.nextEventText = `下一项 ${nextDate.getMonth() + 1}/${nextDate.getDate()} ${hm}`;
        }
      }
      let ongoingPick: DisplayEvent[] = [];
      if (targetDays > 1) {
        const rangeEndMs: number = addLocalDays(baseStart, numDays);
        const futureEvs: DisplayEvent[] = events
          .filter((e: DisplayEvent): boolean => e.endTime >= (baseStart <= todayStart ? nowMs : baseStart) && e.startTime < rangeEndMs)
          .sort((a: DisplayEvent, b: DisplayEvent): number => a.startTime - b.startTime);
        ongoingPick = futureEvs.slice(0, 15);
      } else {
        ongoingPick = upcomingNext.slice(0, 15);
      }
      const ongoingItems: CardItem[] = [];
      for (const e of ongoingPick) {
        const dayLong: boolean = isDayLong(e);
        const ds = new Date(e.startTime);
        const de = new Date(e.endTime);
        const oi = new CardItem();
        oi.title = e.title === '' ? '(无标题)' : e.title;
        oi.time = dayLong ? '全天' : `${p(ds.getHours())}:${p(ds.getMinutes())}`;
        oi.endTime = CardDataService.formatCardEndTime(e, dayLong, de, p);
        oi.color = e.color;
        oi.startMs = e.startTime;
        oi.endMs = e.endTime;
        const eDayStart: number = CardDataService.startOfDay(e.startTime);
        const isOngoingCrossDay = eDayStart < todayStart && e.endTime > todayStart;
        oi.dateTag = isOngoingCrossDay ? '今天' : (eDayStart === todayStart ? '今天' : (eDayStart === addLocalDays(todayStart, 1) ? '明天' : (eDayStart === addLocalDays(todayStart, 2) ? '后天' : `${ds.getMonth() + 1}/${ds.getDate()}`)));
        oi.calName = e.calName;
        oi.location = e.location;
        oi.isNow = false;
        ongoingItems.push(oi);
      }
      data.ongoingJson = JSON.stringify(ongoingItems);
      // ===== 4x4 / 6x4 卡片：**当前显示日**的时间轴（色块按时间平铺，冲突分列）=====
      const dayEvents: DisplayEvent[] = events.filter((e: DisplayEvent): boolean =>
        e.startTime < addLocalDays(baseStart, 1) && e.endTime > baseStart);
      const tl: DayTimeline = TimelineUtil.build(dayEvents, baseStart);
      TimelineUtil.markNow(tl.blocks, nowMs);

      // 注意：不能直接 stringify(DisplayEvent) —— 它没有 eventKey 字段，
      // 卡片侧 ForEach 会拿到 undefined 导致 key 重复（表现为"全天只显示一条"）
      const allDayItems: CardAllDay[] = [];
      for (const e of tl.allDay) {
        const ad = new CardAllDay();
        ad.eventKey = TimelineUtil.keyOf(e);
        ad.title = e.title === '' ? '(无标题)' : e.title;
        ad.color = e.color;
        ad.isAllDay = e.isAllDay;
        allDayItems.push(ad);
      }
      data.allDayJson = JSON.stringify(allDayItems);
      // 只有"今天"才给红线比例；翻到别的日期时给 -1（卡片侧 nowR<0 → 不画红线）
      data.nowRatio = data.isToday ? TimelineUtil.nowRatio(nowMs) : -1;
      data.nowLabel = TimelineUtil.nowLabel(nowMs);
      data.dayCount = tl.blocks.length + tl.allDay.length;
      // 列表模式数据：当前显示日的"行"式日程（全天在前、有时间按开始时间升序）。
      // 进行中（仅今天的有时间日程）用 isNow 标记 → 卡片上以红条 + "进行中"呈现，**不画横线红线**。
      const dayList: CardItem[] = [];
      const dayAllDay: DisplayEvent[] = tl.allDay;
      const dayTimed: DisplayEvent[] = tl.blocks
        .filter((b: TimelineBlock): boolean => b.ev !== null)
        .map((b: TimelineBlock): DisplayEvent => b.ev as DisplayEvent)
        .sort((a: DisplayEvent, b: DisplayEvent): number => a.startTime - b.startTime);
      for (const e of dayAllDay.concat(dayTimed)) {
        const li = new CardItem();
        li.title = e.title === '' ? '(无标题)' : e.title;
        const isDayLong: boolean = e.isAllDay || spansDays(e);
        const ds: Date = new Date(e.startTime);
        const de: Date = new Date(e.endTime);
        li.time = isDayLong ? '全天' : `${p(ds.getHours())}:${p(ds.getMinutes())}`;
        li.endTime = CardDataService.formatCardEndTime(e, isDayLong, de, p);
        li.color = e.color;
        li.calName = e.calName;
        li.startMs = e.startTime;
        li.endMs = e.endTime;
        li.isNow = data.isToday && !isDayLong && e.startTime <= nowMs && nowMs < e.endTime;
        dayList.push(li);
      }
      // 卡片只使用排版和显示字段，避免将整份日程详情重复打入卡片更新包。
      for (const block of tl.blocks) { block.ev = null; }
      data.timelineJson = JSON.stringify(tl.blocks);
      data.listJson = JSON.stringify(dayList);
      // 显示方式：与 App 内设置联动（列表模式卡片不画当前时间红线）
      data.displayStyle = await AppSettings.getDisplayStyle(context);
      data.nextRefreshMinutes = CardDataService.calcNextRefreshMinutes(events, monthTodos);
      if (dayOffset !== 0) { data.nextRefreshMinutes = Math.min(15, data.nextRefreshMinutes); }
      LogUtil.write(`卡片数据刷新：${items.length} 条，跨度 ${data.cardDays} 天(${data.rangeCount} 条)，今日 ${data.todayCount} 条，进行中 ${ongoingItems.length} 条，时间轴 ${tl.blocks.length} 块，下次刷新 ${data.nextRefreshMinutes} 分钟后`);
      return data;
  }

  /**
   * 卡片列表最多输出多少条待办。
   * ⭐ 统一为 15：所有待办卡片都已改为可滚动（List + 虚拟化），
   *    不必再为了"一屏放得下"而按卡片尺寸给不同上限。
   */
  private static readonly MAX_TODO_ITEMS: number = 15;

  private static buildTodoCardData(todos: DisplayEvent[]): CardData {
    const data = new CardData();
    data.isTodoCard = true;
    try {
      const now = new Date();
      const undone = todos.filter((e: DisplayEvent): boolean => !e.completed);
      const todayStart: number = CardDataService.startOfDay(now.getTime());
      const todayEnd: number = addLocalDays(todayStart, 1);

      // 排序：有截止时间在前按升序；无截止时间在后（新建的在前）
      const withDue: DisplayEvent[] = undone
        .filter((e: DisplayEvent): boolean => e.endTime > 0)
        .sort((a: DisplayEvent, b: DisplayEvent): number => a.endTime - b.endTime);
      const noDue: DisplayEvent[] = undone
        .filter((e: DisplayEvent): boolean => e.endTime <= 0)
        .sort((a: DisplayEvent, b: DisplayEvent): number => b.id - a.id);

      const orderedList: DisplayEvent[] = withDue.concat(noDue);
      const p2 = (n: number): string => n < 10 ? '0' + n : String(n);

      const items: TodoCardItem[] = [];
      for (const e of orderedList) {
        if (items.length >= CardDataService.MAX_TODO_ITEMS) {
          break;
        }
        const it = new TodoCardItem();
        it.id = e.id;
        it.title = e.title === '' ? '(无标题)' : e.title;
        it.color = e.color;
        it.calName = e.calName;
        it.completed = e.completed;
        // 截止时间文字：今天 / 明天 / 昨天 / 逾期 / 具体日期 / 无日期
        if (e.endTime <= 0) {
          it.dueText = '无日期';
        } else {
          const due = new Date(e.endTime);
          const dueDay: number = CardDataService.startOfDay(e.endTime);
          const diffDays: number = Math.round((dueDay - todayStart) / 86400000);
          const hm: string = `${p2(due.getHours())}:${p2(due.getMinutes())}`;
          // 是否为"当天 0 点整" —— 只有日期的待办，不显示 00:00
          const dateOnly: boolean = due.getHours() === 0 && due.getMinutes() === 0;
          const timePart: string = dateOnly ? '' : ' ' + hm;
          if (diffDays === 0) {
            it.dueText = '今天' + timePart;
          } else if (diffDays === 1) {
            it.dueText = '明天' + timePart;
          } else if (diffDays === -1) {
            it.dueText = '昨天' + timePart;
          } else if (diffDays < -1) {
            it.dueText = `逾期 ${Math.abs(diffDays)} 天`;
          } else if (diffDays > 1 && diffDays <= 7) {
            it.dueText = `${due.getMonth() + 1}月${due.getDate()}日${timePart}`;
          } else {
            it.dueText = `${due.getMonth() + 1}/${due.getDate()}${timePart}`;
          }
        }
        // 副行：截止时间 · 日历本（本名为空时只显示截止时间）
        it.subText = it.calName !== '' ? `${it.dueText} · ${it.calName}` : it.dueText;
        items.push(it);
      }

      data.todoListJson = JSON.stringify(items);
      data.todoCount = undone.length;
      data.todoTodayCount = withDue.filter((e: DisplayEvent): boolean =>
        e.endTime >= todayStart && e.endTime < todayEnd).length;
      data.todoOverdueCount = withDue.filter((e: DisplayEvent): boolean =>
        e.endTime > 0 && e.endTime < (e.isAllDay ? todayStart : now.getTime())).length;
      // 今日到期条数也塞进 todayCount，让 2x2/2x4 复用同一套大数字排版
      data.todayCount = data.todoCount;
      LogUtil.write(`待办卡片数据刷新：未完成 ${undone.length} 条，今日到期 ${data.todoTodayCount} 条，列表输出 ${items.length} 条`);
    } catch (err) {
      LogUtil.write(`待办卡片数据刷新失败: ${JSON.stringify(err)}`);
    }
    return data;
  }
}
