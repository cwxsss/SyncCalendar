// entry/src/main/ets/common/CalendarDataService.ets
// 合并数据源：本地库（DAV 同步 + 本机事件） + 系统日历（只读展示）
import { common, abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { calendarManager } from '@kit.CalendarKit';
import { AccountStore, CalSource, BookPalette, LOCAL_CAL_KEY, DavAccount } from './AccountStore';
import { EventDb, LocalEvent } from './EventDb';
import { LogUtil } from './LogUtil';
import { AppSettings } from './AppSettings';
import { RruleUtil } from './RruleUtil';
import { IcsUtil } from './IcsUtil';
import { addLocalDays, isSolarTerm, normalizeAllDayRange, normalizeSingleDayIfFestival } from './LunarUtil';
import { SystemCalendarMirror } from './SystemCalendarMirror';
import { TodoReminderMirror } from './TodoReminderMirror';
import { SyncEngine } from './SyncEngine';
import { DavClient } from './DavClient';

/** 日程与待办草稿互相转换传递载体 */
export class DraftTransfer {
  title: string = '';
  smartInput: string = '';
  description: string = '';
  startTime: number = 0;
  endTime: number = 0;
  allDay: boolean = false;
  chosenKey: string = '';
  reminders: number[] = [];
  repeatMode: string = 'none';
  rrule: string = '';
}

/** 界面展示用事件 */
export class DisplayEvent {
  id: number = 0;          // 本地库 id 或系统日历事件 id
  uid: string = '';        // 服务器 UID（待办父子关系用它匹配 parentUid）
  isSystem: boolean = false;
  title: string = '';
  description: string = '';
  location: string = '';
  startTime: number = 0;
  endTime: number = 0;
  isAllDay: boolean = false;
  calKey: string = '';
  calName: string = '';
  color: string = '#007DFF';
  completed: boolean = false; // 仅待办使用
  kind: string = 'event';     // 'event' | 'todo'
  recurring: boolean = false; // 是否为重复日程展开出的发生
  rrule: string = '';         // 原始重复规则（待办/日程）
  /** ⭐ 待办的 RRULE 原文（空 = 非循环）。与 recurring 不同：
   *  recurring 只说"重不重复"，这里带的是"多久重复一次"。 */
  recurRule: string = '';
  /** 待办的 DTSTART（重复基准，毫秒；0 = 无） */
  dtstart: number = 0;
  /** 优先级，iCal 原生值：1=最高 … 9=最低，0=未设置 */
  priority: number = 0;
  /** 分类标签，逗号分隔（对应 CATEGORIES） */
  categories: string = '';
  /** 提醒提前分钟数（多选），空 = 不提醒 */
  reminders: number[] = [];
  /** 父任务 UID（空 = 顶层任务），对应 RELATED-TO */
  parentUid: string = '';
  /** 附件 JSON 数组字符串（含 base64），空 = 无附件 */
  attachments: string = '';
  writable: boolean = true;   // 所属日历本是否可写（只读时点击显示详情而非编辑）
}

export class CalendarDataService {
  /** 获取某时刻所在自然日 00:00:00.000 时间戳 */
  static startOfDay(ms: number): number {
    const d = new Date(ms);
    d.setHours(0, 0, 0, 0);
    return d.getTime();
  }

  /** 本功能依赖的日历权限：读取本应用日历 + 读取全部日历（即"读取全部日程"） */
  private static readonly CALENDAR_PERMISSIONS: Permissions[] = [
    'ohos.permission.READ_CALENDAR'
  ];

  /**
   * 是否已获得"读取全部日程"权限。
   * **只检查、绝不弹窗** —— 供界面判断状态、决定是否需要引导用户主动授权。
   * 注意：checkAccessToken 只反映本应用授权状态，不会触发任何系统弹窗。
   */
  static async hasSystemCalendarPermission(): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId: number = info.appInfo.accessTokenId;
      for (const p of CalendarDataService.CALENDAR_PERMISSIONS) {
        const status = await atManager.checkAccessToken(tokenId, p);
        if (status !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          return false;
        }
      }
      return true;
    } catch (err) {
      return false;
    }
  }

  /**
   * 申请"读取全部日程"权限（READ_CALENDAR + READ_WHOLE_CALENDAR）。
   *
   * ⚠️ 合规约束（《审核指南》7.17）：**只能在用户主动点击使用对应功能时调用**，
   * 例如在设置页打开"混合显示系统日历"开关、把系统日历模式切到"备份到 CalDAV 日历本"。
   * 严禁在 App 启动 / 首次打开 / 未同意隐私政策等用户未主动操作的时机调用。
   *
   * 已授权时直接返回 true，不会再弹窗（先 checkAccessToken，避免多余弹窗）。
   */
  static async requestSystemCalendarPermission(context: common.UIAbilityContext): Promise<boolean> {
    if (await CalendarDataService.hasSystemCalendarPermission()) {
      return true;
    }
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const result = await atManager.requestPermissionsFromUser(
        context, CalendarDataService.CALENDAR_PERMISSIONS);
      for (const r of result.authResults) {
        if (r !== 0) {
          return false;
        }
      }
      return true;
    } catch (err) {
      const e = err as BusinessError;
      console.error(`日历权限申请失败: ${e.code} - ${e.message}`);
      return false;
    }
  }

  /** 收集全部日历来源：DAV 日历本 + 本机 + 系统日历账户 */
  static async loadSources(context: common.Context): Promise<CalSource[]> {
    const sources: CalSource[] = [];
    const manualKeys: string[] = await AppSettings.getManualReadonlyKeys(context);
    try {
      const accounts: DavAccount[] = await AccountStore.loadAll(context);
      for (const acc of accounts) {
        for (let i = 0; i < acc.calendarHrefs.length; i++) {
          const s = new CalSource();
          s.calKey = `${acc.id}_${i}`;
          let name: string = i < acc.calendarNames.length ? acc.calendarNames[i] : '';
          if (name === '') {
            name = acc.calendarHrefs.length === 1 ? acc.name : `日历本 ${i + 1}`;
          }
          s.name = `${acc.name}:${name}`;
          // 优先使用服务器端定义的颜色；未定义时按**集合 href** 派生（不随顺序变化，见 colorForHref 说明）
          let color: string = i < acc.calendarColors.length ? AccountStore.normalizeColor(acc.calendarColors[i]) : '';
          s.color = color !== '' ? color : BookPalette.colorForHref(acc.calendarHrefs[i]);
          s.source = 'dav';
          s.visible = true;
          // 写权限：服务器探测结果 + 手动标记（部分服务器不在 CalDAV 层拒绝写入）
          const detected: boolean = acc.calendarWritable.length > i
            ? acc.calendarWritable[i] !== '0' : true;
          s.writable = detected && !manualKeys.includes(s.calKey);
          // 透传本支持的类型（新建待办/日程时据此过滤，避免把待办写进纯日历本）
          s.comps = i < acc.calendarComps.length && acc.calendarComps[i] !== ''
            ? acc.calendarComps[i] : 'unknown';
          sources.push(s);
        }
      }
      // 本机事件虚拟日历
      const local = new CalSource();
      local.calKey = LOCAL_CAL_KEY;
      local.name = '本机';
      local.color = '#5A6068';
      local.source = 'local';
      local.visible = true;
      sources.push(local);
    } catch (err) {
      const e = err as BusinessError;
      console.error(`加载 DAV 来源失败: ${e.message}`);
    }
    // 系统日历账户（受"混合显示系统日历"开关控制；按账户名去重）
    const showSys: boolean = await AppSettings.getShowSystemCalendar(context);
    if (!showSys) {
      LogUtil.write('来源加载：系统日历混合显示已关闭，跳过全部系统日历');
    } else {
      try {
        const uiContext = context as common.UIAbilityContext;
        const mgr: calendarManager.CalendarManager = calendarManager.getCalendarManager(uiContext);
        const calendars: calendarManager.Calendar[] = await mgr.getAllCalendars();
        let sysRaw: number = 0;
        for (const cal of calendars) {
          try {
            const account: calendarManager.CalendarAccount = cal.getAccount();
            if (SystemCalendarMirror.isMirrorAccountName(account.name) ||
              TodoReminderMirror.isReminderAccountName(account.name) ||
              account.displayName === TodoReminderMirror.DISPLAY_NAME ||
              account.name.startsWith('syncal_')) {
              continue; // 本应用镜像/提醒兜底账户不作为独立系统来源展示
            }
            sysRaw++;
            const sysKey: string = `sys_${account.name}`;
            if (sources.some((x: CalSource): boolean => x.calKey === sysKey)) {
              continue; // 同名账户只保留一个来源
            }
            const s = new CalSource();
            s.calKey = sysKey;
            s.name = '系统';
            let color = '#9AA0A6';
            const config: calendarManager.CalendarConfig = cal.getConfig();
            if (typeof config.color === 'string') {
              color = config.color;
            }
            s.color = color;
            s.source = 'system';
            s.visible = true;
            sources.push(s);
          } catch (err) {
            // 单个日历账户读取失败不影响整体
          }
        }
        LogUtil.write(`来源加载：系统日历 ${sysRaw} 个（按账户去重后保留，共 ${sources.length} 个来源）`);
      } catch (err) {
        const e = err as BusinessError;
        console.info(`系统日历不可用(可能未授权): ${e.code}`);
      }
    }
    return sources;
  }

  /** 加载时间区间内的合并事件（按来源显隐过滤） */
  static async loadEvents(context: common.Context, start: number, end: number,
    sources: CalSource[]): Promise<DisplayEvent[]> {
    LogUtil.init(context);
    const result: DisplayEvent[] = [];
    const sourceMap: Map<string, CalSource> = new Map<string, CalSource>();
    const visibleKeySet: Set<string> = new Set<string>();
    for (const s of sources) {
      sourceMap.set(s.calKey, s);
      if (s.visible) {
        visibleKeySet.add(s.calKey);
      }
    }
    const colorOf = (key: string): string => {
      const found = sourceMap.get(key);
      return found !== undefined ? found.color : '#9AA0A6';
    };
    const nameOf = (key: string): string => {
      const found = sourceMap.get(key);
      return found !== undefined ? found.name : '';
    };
    const writableOf = (key: string): boolean => {
      const found = sourceMap.get(key);
      return found !== undefined ? found.writable : true;
    };

    // 1) 本地库（DAV + 本机）；重复日程(RRULE)按规则展开为窗口内的多次发生
    try {
      const rows: LocalEvent[] = await EventDb.queryRange(context, start, end);
      const rowIdSet: Set<number> = new Set<number>();
      for (const r of rows) {
        rowIdSet.add(r.id);
      }
      // 重复主事件的首次发生可能在窗口外，也纳入（仅用于展开）
      const masters: LocalEvent[] = await EventDb.queryRecurringMasters(context, end);
      for (const m of masters) {
        if (!rowIdSet.has(m.id)) {
          rowIdSet.add(m.id);
          rows.push(m);
        }
      }
      const overrideKeySet: Set<string> = new Set<string>();
      for (const e of rows) {
        if (e.rrule === '' && e.recurring && visibleKeySet.has(e.calKey)) {
          overrideKeySet.add(EventDb.overrideKey(e.calKey, e.uid, e.recurrenceId, e.startTime));
        }
      }
      let occTotal: number = 0;
      for (const e of rows) {
        if (!visibleKeySet.has(e.calKey)) {
          continue;
        }
        const baseColor: string = colorOf(e.calKey);
        const baseName: string = nameOf(e.calKey);
        const dur: number = Math.max(0, e.endTime - e.startTime);
        let times: number[] = [];
        if (e.rrule !== '') {
          const exNums: number[] = [];
          if (e.exdate !== '') {
            for (const raw of e.exdate.split(';')) {
              const t = IcsUtil.parseTime(raw, !raw.includes('T'));
              if (t !== null) {
                exNums.push(t.time);
              }
            }
          }
          const occs: number[] = RruleUtil.expand(e.rrule, e.startTime, start, end, exNums, 1500);
          times = occs.filter((occ: number): boolean =>
            !overrideKeySet.has(EventDb.overrideKey(e.calKey, e.uid, 0, occ)));
        } else {
          times = [e.startTime];
        }
        for (const occ of times) {
          const d = new DisplayEvent();
          d.id = e.id;
          d.isSystem = false;
          d.title = e.title;
          d.description = e.description;
          d.location = e.location;
          d.startTime = occ;
          d.endTime = occ + dur;
          const occD = new Date(occ);
          const spanFullDay = dur > 0 && (dur % 86400000 === 0 || (dur + 1000) % 86400000 === 0) &&
            occD.getHours() === 0 && occD.getMinutes() === 0 && occD.getSeconds() === 0;
          d.isAllDay = e.isAllDay || spanFullDay;
          if (d.isAllDay) {
            const norm: number[] = normalizeAllDayRange(d.startTime, d.endTime);
            d.startTime = norm[0];
            d.endTime = norm[1];
          }
          const festNorm: number[] | null = normalizeSingleDayIfFestival(d.title, d.startTime, d.endTime, d.isAllDay);
          if (festNorm !== null) {
            d.startTime = festNorm[0];
            d.endTime = festNorm[1];
            d.isAllDay = true;
          }
          d.calKey = e.calKey;
          d.calName = baseName;
          d.color = baseColor;
          d.recurring = e.rrule !== '';
          d.writable = writableOf(e.calKey);
          result.push(d);
          occTotal++;
        }
      }
      LogUtil.write(`显示加载：本地库 ${rows.length} 行，展开后 ${occTotal} 条（区间 ${new Date(start).toLocaleString()} ~ ${new Date(end).toLocaleString()}）`);
    } catch (err) {
      const e = err as BusinessError;
      console.error(`读取本地事件失败: ${e.message}`);
    }

    // 2) 系统日历（只读混合展示）——单日历失败只跳过该日历，不影响其余
    let hasSysVisible: boolean = false;
    for (const k of visibleKeySet) {
      if (k.startsWith('sys_')) {
        hasSysVisible = true;
        break;
      }
    }
    if (hasSysVisible) {
      try {
        const uiContext = context as common.UIAbilityContext;
        const mgr: calendarManager.CalendarManager = calendarManager.getCalendarManager(uiContext);
        const calendars: calendarManager.Calendar[] = await mgr.getAllCalendars();
        for (const cal of calendars) {
          let accountName: string = '';
          let displayName: string = '';
          let color = '#9AA0A6';
          try {
            const account: calendarManager.CalendarAccount = cal.getAccount();
            accountName = account.name;
            displayName = account.displayName ?? '';
            const config: calendarManager.CalendarConfig = cal.getConfig();
            if (typeof config.color === 'string') {
              color = config.color;
            }
          } catch (err) {
            // 忽略单个日历
          }

          // 核心过滤：若该系统日历为本应用镜像写入的账户，跳过不重复加载（CalDAV 本地数据为权威来源）
          const isOurMirror = SystemCalendarMirror.isMirrorAccountName(accountName) ||
            TodoReminderMirror.isReminderAccountName(accountName) ||
            displayName === TodoReminderMirror.DISPLAY_NAME ||
            accountName.startsWith('syncal_') ||
            displayName.includes('同步日历') ||
            displayName.includes('小褚日历');
          if (isOurMirror) {
            continue;
          }

          const sysKey: string = `sys_${accountName}`;
          if (!visibleKeySet.has(sysKey)) {
            continue;
          }
          try {
            const events: calendarManager.Event[] = await cal.queryEventInstances(start, end);
            let skipped: number = 0;
            for (const ev of events) {
              const d = new DisplayEvent();
              d.id = ev.id !== undefined ? ev.id : 0;
              d.isSystem = true;
              d.title = ev.title !== undefined ? ev.title : '(无标题)';
              d.description = ev.description !== undefined ? ev.description : '';
              d.location = ev.location !== undefined && ev.location.location !== undefined ? ev.location.location : '';
              d.startTime = ev.startTime;
              d.endTime = ev.endTime;
              const sysD = new Date(d.startTime);
              const span24h = (d.endTime > d.startTime) &&
                ((d.endTime - d.startTime) % 86400000 === 0 || (d.endTime - d.startTime + 1000) % 86400000 === 0);
              d.isAllDay = ev.isAllDay === true ||
                (span24h && sysD.getHours() === 0 && sysD.getMinutes() === 0 && sysD.getSeconds() === 0);
              if (d.isAllDay) {
                const normSys: number[] = normalizeAllDayRange(d.startTime, d.endTime);
                d.startTime = normSys[0];
                d.endTime = normSys[1];
              }
              const festSys: number[] | null = normalizeSingleDayIfFestival(d.title, d.startTime, d.endTime, d.isAllDay);
              if (festSys !== null) {
                d.startTime = festSys[0];
                d.endTime = festSys[1];
                d.isAllDay = true;
              }
              d.calKey = sysKey;
              d.calName = nameOf(sysKey);
              d.color = color;

              // 智能去重：消除重复节日与完全重合的日程（以本地 CalDAV 为主，系统间同名节日也去重）
              const dup: boolean = result.some((x: DisplayEvent): boolean => {
                const t1 = x.title.trim().toLowerCase();
                const t2 = d.title.trim().toLowerCase();
                const isTitleMatch = (t1 === t2 || t1.includes(t2) || t2.includes(t1));
                if (!isTitleMatch) {
                  return false;
                }
                // 二十四节气与全天节日：无论是系统与本地、还是系统内部多日历源，只要同一天有同名节日/节气，只展示一个
                if (isSolarTerm(x.title) || isSolarTerm(d.title) || x.isAllDay || d.isAllDay) {
                  const d1 = new Date(x.startTime);
                  const d2 = new Date(d.startTime);
                  return d1.getFullYear() === d2.getFullYear() &&
                         d1.getMonth() === d2.getMonth() &&
                         d1.getDate() === d2.getDate();
                }
                // 普通系统日程间如果非节假日，仅当其中一个是本地日程时才去重
                if (x.isSystem && d.isSystem) {
                  return false;
                }
                // 定时日程：开始时间相差在 60 秒内
                return Math.abs(x.startTime - d.startTime) <= 60000;
              });

              if (!dup) {
                result.push(d);
              } else {
                skipped++;
              }
            }
            LogUtil.write(`系统日历 ${sysKey}：查询到 ${events.length} 条，与本地重复跳过 ${skipped} 条`);
          } catch (err) {
            const e = err as BusinessError;
            console.info(`查询系统日历 ${sysKey} 失败(跳过): ${e.code}`);
          }
        }
      } catch (err) {
        const e = err as BusinessError;
        console.info(`读取系统日历失败(可能未授权): ${e.code}`);
      }
    }
    // 排序：全天日程最前，然后按开始时间
    result.sort((a: DisplayEvent, b: DisplayEvent): number => {
      if (a.isAllDay !== b.isAllDay) {
        return a.isAllDay ? -1 : 1;
      }
      return a.startTime - b.startTime;
    });
    return result;
  }

  /** 加载全部待办（VTODO，来自 DAV 同步，只读展示） */
  static async loadTodos(context: common.Context, sources: CalSource[]): Promise<DisplayEvent[]> {
    const result: DisplayEvent[] = [];
    const sourceMap: Map<string, CalSource> = new Map<string, CalSource>();
    const visibleKeySet: Set<string> = new Set<string>();
    for (const s of sources) {
      sourceMap.set(s.calKey, s);
      if (s.visible) {
        visibleKeySet.add(s.calKey);
      }
    }
    const colorOf = (key: string): string => {
      const found = sourceMap.get(key);
      return found !== undefined ? found.color : '#9AA0A6';
    };
    const nameOf = (key: string): string => {
      const found = sourceMap.get(key);
      return found !== undefined ? found.name : '';
    };
    try {
      const rows: LocalEvent[] = await EventDb.queryTodos(context);
      for (const e of rows) {
        if (!visibleKeySet.has(e.calKey)) {
          continue;
        }
        const d = new DisplayEvent();
        d.id = e.id;
        d.uid = e.uid;
        d.isSystem = false;
        d.title = e.title;
        d.description = e.description;
        d.location = e.location;
        d.startTime = e.startTime;
        d.endTime = e.endTime;
        d.isAllDay = e.isAllDay;
        d.calKey = e.calKey;
        d.calName = nameOf(e.calKey);
        d.color = colorOf(e.calKey);
        d.writable = sourceMap.get(e.calKey)?.writable ?? false;
        d.completed = e.completed;
        d.kind = 'todo';
        d.rrule = e.rrule;
        d.priority = e.priority;
        d.categories = e.categories;
        d.reminders = e.reminders;
        d.parentUid = e.parentUid;
        d.attachments = e.attachments;
        d.recurRule = e.rrule;
        d.dtstart = e.dtstart;
        d.recurring = e.rrule !== '';
        result.push(d);
      }
    } catch (err) {
      const e = err as BusinessError;
      console.error(`读取待办失败: ${e.message}`);
    }
    return result;
  }

  /**
   * 将待办（VTODO）投影为日历视图/卡片可展示的副本（不修改原对象）。
   * 原因：库内待办用 dtstart 存开始时间，startTime/endTime 均存截止时间 DUE；
   * 若直接塞进日历日程列表，会把起止都渲染成截止时间。
   * @param includeCompleted true=保留已完成待办（主界面日历划线灰显），false=过滤已完成（卡片）
   */
  static projectTodoForCalendar(t: DisplayEvent, includeCompleted: boolean = false): DisplayEvent | null {
    if (!includeCompleted && t.completed) {
      return null;
    }
    const dueMs: number = t.startTime > 0 ? t.startTime : t.endTime;
    const rawStart: number = t.dtstart > 0 ? t.dtstart : dueMs;
    if (rawStart <= 0 && dueMs <= 0) {
      return null;
    }
    const startMs: number = rawStart > 0 ? rawStart : dueMs;
    const endMs: number = dueMs >= startMs ? dueMs : startMs;
    const projected = new DisplayEvent();
    projected.id = t.id;
    projected.uid = t.uid;
    projected.isSystem = t.isSystem;
    projected.title = t.title;
    projected.description = t.description;
    projected.location = t.location;
    projected.startTime = startMs;
    projected.endTime = endMs;
    projected.isAllDay = t.isAllDay;
    projected.calKey = t.calKey;
    projected.calName = t.calName;
    projected.color = t.color;
    projected.completed = t.completed;
    projected.kind = t.kind;
    projected.recurring = t.recurring;
    projected.rrule = t.rrule;
    projected.recurRule = t.recurRule;
    projected.dtstart = t.dtstart;
    projected.priority = t.priority;
    projected.categories = t.categories;
    projected.reminders = t.reminders;
    projected.parentUid = t.parentUid;
    projected.attachments = t.attachments;
    projected.writable = t.writable;
    return projected;
  }

  /**
   * 模糊搜索日程（按标题、地点、描述），并补充日历本颜色与名称
   */
  static async searchEvents(context: common.Context, keyword: string, sources: CalSource[],
    from: number = 0, until: number = 0): Promise<DisplayEvent[]> {
    const rows = await EventDb.search(context, keyword, 120, from, until);
    const sourceMap = new Map<string, CalSource>();
    for (const s of sources) {
      sourceMap.set(s.calKey, s);
    }
    const list: DisplayEvent[] = [];
    for (const r of rows) {
      const src = sourceMap.get(r.calKey);
      if (!src || !src.visible) {
        continue;
      }
      const de = new DisplayEvent();
      de.id = r.id;
      de.kind = r.kind;
      de.completed = r.completed;
      de.uid = r.uid;
      de.rrule = r.rrule;
      de.reminders = r.reminders;
      de.attachments = r.attachments;
      de.calKey = r.calKey;
      de.title = r.title === '' ? '(无标题)' : r.title;
      de.description = r.description;
      de.location = r.location;
      de.startTime = r.startTime;
      de.endTime = r.endTime;
      de.isAllDay = r.isAllDay;
      if (de.kind === 'event' && de.isAllDay) {
        const normSearch: number[] = normalizeAllDayRange(de.startTime, de.endTime);
        de.startTime = normSearch[0];
        de.endTime = normSearch[1];
      }
      const festSearch: number[] | null = normalizeSingleDayIfFestival(de.title, de.startTime, de.endTime, de.isAllDay);
      if (de.kind === 'event' && festSearch !== null) {
        de.startTime = festSearch[0];
        de.endTime = festSearch[1];
        de.isAllDay = true;
      }
      de.recurring = r.recurring || r.rrule !== '';
      de.color = src.color;
      de.calName = src !== undefined ? src.name : '';
      de.writable = src !== undefined ? src.writable : true;
      de.isSystem = false;
      list.push(de);
    }
    return list;
  }

  /** 后台推送脏数据到对应账号（若该账号正在执行全量同步则短暂等待其收尾，避免拉取与推送并发竞态） */
  static async triggerPush(ctx: common.Context, targetHref: string): Promise<void> {
    try {
      const accounts: DavAccount[] = await AccountStore.loadAll(ctx);
      const eNorm: string = DavClient.normalizeHref(targetHref);
      const acc: DavAccount | undefined = accounts.find((a: DavAccount): boolean =>
        a.calendarHrefs.some((h: string): boolean => DavClient.normalizeHref(h) === eNorm));
      if (acc !== undefined) {
        let waited: number = 0;
        while (SyncEngine.isSyncing(acc.id) && waited < 38) {
          await new Promise<void>((resolve: () => void): void => {
            setTimeout((): void => {
              resolve();
            }, 400);
          });
          waited++;
        }
        const auth: string = DavClient.authHeader(acc.username, acc.password);
        await SyncEngine.pushDirtyForAccount(ctx, acc, auth);
      }
    } catch (err) {
      LogUtil.write('后台推送失败: ' + (err as Error).message);
    }
  }

  /** 将已有日程转换为待办事项 */
  static async convertEventToTodo(context: common.Context, eventId: number): Promise<boolean> {
    try {
      const ev = await EventDb.getById(context, eventId);
      if (ev === null) {
        return false;
      }
      ev.kind = 'todo';
      ev.completed = false;
      // 日程转换为待办：以日程开始时间作为待办的截止时间
      if (ev.startTime > 0) {
        ev.endTime = ev.startTime;
      }
      ev.dirty = true;
      await EventDb.updateLocal(context, ev);
      LogUtil.write(`日程已转换为待办: id=${ev.id} title=${ev.title}`);

      // 1. 同步系统日历镜像（待办不进入系统日历，syncNow 会自动从系统日历清理）
      try {
        if (await AppSettings.getMirrorEnabled(context) && await SystemCalendarMirror.hasPermission()) {
          SystemCalendarMirror.syncNow(context).catch((err: Error) => {
            LogUtil.write(`系统日历镜像同步失败(静默): ${err.message}`);
          });
        }
      } catch (err) {
        LogUtil.write(`清理镜像日程失败(静默): ${(err as Error).message}`);
      }

      // 2. 后台异步推送到 CalDAV 服务器
      if (ev.href !== '') {
        CalendarDataService.triggerPush(context, ev.href).catch((err: Error) => {
          LogUtil.write(`推送转换后待办失败: ${err.message}`);
        });
      }
      return true;
    } catch (err) {
      LogUtil.write(`日程转待办失败: ${(err as Error).message}`);
      return false;
    }
  }

  /** 将已有待办事项转换为日程 */
  static async convertTodoToEvent(context: common.Context, todoId: number): Promise<boolean> {
    try {
      const ev = await EventDb.getById(context, todoId);
      if (ev === null) {
        return false;
      }
      ev.kind = 'event';
      ev.completed = false;
      // 待办转换为日程：若有截止时间则作为日程开始时间，若无则设为当前时间下一整点
      if (ev.startTime <= 0) {
        const now = new Date();
        now.setMinutes(0, 0, 0);
        now.setHours(now.getHours() + 1);
        ev.startTime = now.getTime();
        ev.endTime = ev.startTime + 3600000;
        ev.isAllDay = false;
      } else {
        if (ev.isAllDay) {
          const d = new Date(ev.startTime);
          const startDay = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
          ev.startTime = startDay;
          ev.endTime = addLocalDays(startDay, 1) - 1000;
          ev.isAllDay = true;
        } else {
          ev.endTime = ev.startTime + 3600000;
          ev.isAllDay = false;
        }
      }
      ev.dirty = true;
      await EventDb.updateLocal(context, ev);
      LogUtil.write(`待办已转换为日程: id=${ev.id} title=${ev.title}`);

      // 1. 同步到系统日历镜像
      try {
        if (await AppSettings.getMirrorEnabled(context) && await SystemCalendarMirror.hasPermission()) {
          SystemCalendarMirror.syncNow(context).catch((err: Error) => {
            LogUtil.write(`系统日历镜像同步失败(静默): ${err.message}`);
          });
        }
      } catch (err) {
        LogUtil.write(`系统日历镜像同步失败(静默): ${(err as Error).message}`);
      }

      // 2. 后台异步推送到 CalDAV 服务器
      if (ev.href !== '') {
        CalendarDataService.triggerPush(context, ev.href).catch((err: Error) => {
          LogUtil.write(`推送转换后日程失败: ${err.message}`);
        });
      }
      return true;
    } catch (err) {
      LogUtil.write(`待办转日程失败: ${(err as Error).message}`);
      return false;
    }
  }
}