// entry/src/main/ets/common/TodoReminderMirror.ets
// 系统日历待办提醒兜底：
// 当设备未获批华为代理提醒配额（reminderAgentManager 返回 1700002）时，
// 借用系统日历（com.huawei.hmos.calendardata）的原生提醒能力，
// 为「待办」以及「未开启系统日历镜像的普通日程」实现退后台 / 锁屏 / 杀进程准时提醒。
//
// 设计原则：
// 1. 使用独立账户名 synccalendar.todo.reminder，与 SystemCalendarMirror（synccalendar.mirror.*）完全隔离；
// 2. CalendarDataService 会排除该账户，避免在 App 内重复显示；
// 3. 仅在已拥有 READ_CALENDAR / WRITE_CALENDAR 权限时静默同步，绝不擅自弹窗申请权限；
// 4. 仅写入未来仍有未过期提醒的条目，完成/删除/取消提醒/静音/过期时自动清理；
// 5. 维护内存 managedKeys，供 ReminderService.tickReminders 跳过已托管条目，避免双通道重复提醒。
import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { calendarManager } from '@kit.CalendarKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LocalEvent } from './EventDb';
import { normalizeAllDayRange } from './LunarUtil';

const REMINDER_DOMAIN = 0x0000;
const REMINDER_TAG = 'SyncCalReminder';

export class TodoReminderMirror {
  static readonly ACCOUNT_NAME: string = 'synccalendar.todo.reminder';
  static readonly DISPLAY_NAME: string = '小褚待办提醒';
  private static readonly COLOR: string = '#6A4C93';
  private static readonly PERMISSIONS: Permissions[] = [
    'ohos.permission.READ_CALENDAR',
    'ohos.permission.WRITE_CALENDAR'
  ];

  private static managedKeys: Set<string> = new Set<string>();
  // 清理刚触发的托管日程后，应用内轮询仍会向前回看两分钟。
  private static recentlyDue: Map<string, number> = new Map<string, number>();

  static wasScheduled(kind: string, id: number, at: number): boolean {
    return TodoReminderMirror.recentlyDue.has(`${kind}_${id}@${at}`);
  }

  private static rememberDue(events: calendarManager.Event[], now: number): void {
    const since: number = now - 120000;
    TodoReminderMirror.recentlyDue.forEach((at: number, key: string): void => {
      if (at <= since) {
        TodoReminderMirror.recentlyDue.delete(key);
      }
    });
    for (const ev of events) {
      if (!TodoReminderMirror.owns(ev.identifier ?? '')) {
        continue;
      }
      for (const minutes of ev.reminderTime ?? []) {
        const at: number = ev.startTime - minutes * 60000;
        if (at > since && at <= now) {
          TodoReminderMirror.recentlyDue.set(`${ev.identifier}@${at}`, at);
        }
      }
    }
  }
  private static syncing: boolean = false;
  private static lastSyncedCount: number = 0;

  static isReminderAccountName(name: string): boolean {
    return name === TodoReminderMirror.ACCOUNT_NAME;
  }

  static isManaged(kind: string, id: number): boolean {
    return TodoReminderMirror.managedKeys.has(`${kind}_${id}`);
  }

  static getManagedCount(): number {
    return TodoReminderMirror.lastSyncedCount;
  }

  /** 只检查权限，绝不弹窗 */
  static async hasPermission(): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId: number = info.appInfo.accessTokenId;
      for (const p of TodoReminderMirror.PERMISSIONS) {
        const status = await atManager.checkAccessToken(tokenId, p);
        if (status !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
          return false;
        }
      }
      return true;
    } catch (_err) {
      return false;
    }
  }

  private static async findOrCreateCalendar(context: common.Context, createIfMissing: boolean):
    Promise<calendarManager.Calendar | null> {
    const cm: calendarManager.CalendarManager = calendarManager.getCalendarManager(context as common.UIAbilityContext);
    const calendars: calendarManager.Calendar[] = await cm.getAllCalendars();
    for (const cal of calendars) {
      try {
        if (cal.getAccount().name === TodoReminderMirror.ACCOUNT_NAME) {
          // 复用时不要重置系统的提醒开关，也不要触发日历重新排程。
          return cal;
        }
      } catch (_err) {
        // 单个日历读取失败不影响查找
      }
    }
    if (!createIfMissing) {
      return null;
    }
    const cal: calendarManager.Calendar = await cm.createCalendar({
      name: TodoReminderMirror.ACCOUNT_NAME,
      type: calendarManager.CalendarType.LOCAL,
      displayName: TodoReminderMirror.DISPLAY_NAME
    });
    await cal.setConfig({ enableReminder: true, color: TodoReminderMirror.COLOR }).catch((): void => {});
    return cal;
  }

  private static owns(key: string): boolean {
    return /^(todo|event)_[0-9]+$/.test(key);
  }

  private static reminderListOf(e: LocalEvent, baseTime: number, now: number): number[] {
    const raw: number[] = e.reminders.length > 0 ? e.reminders
      : (e.reminder > 0 || e.reminder === -1 ? [e.reminder] : []);
    const set: Set<number> = new Set<number>();
    for (const rem of raw) {
      const remMin: number = rem === -1 ? 0 : rem;
      if (remMin < 0) {
        continue;
      }
      if (baseTime - remMin * 60000 > now) {
        set.add(remMin);
      }
    }
    return Array.from(set).sort((a: number, b: number): number => a - b);
  }

  private static sameNumberArray(a: number[] | undefined, b: number[] | undefined): boolean {
    const la: number[] = a ?? [];
    const lb: number[] = b ?? [];
    if (la.length !== lb.length) {
      return false;
    }
    const sa: number[] = la.slice().sort((x: number, y: number): number => x - y);
    const sb: number[] = lb.slice().sort((x: number, y: number): number => x - y);
    for (let i = 0; i < sa.length; i++) {
      if (sa[i] !== sb[i]) {
        return false;
      }
    }
    return true;
  }

  private static isSameEvent(cur: calendarManager.Event, want: calendarManager.Event): boolean {
    return (cur.title ?? '') === (want.title ?? '') &&
      cur.startTime === want.startTime &&
      cur.endTime === want.endTime &&
      (cur.isAllDay ?? false) === (want.isAllDay ?? false) &&
      (cur.description ?? '') === (want.description ?? '') &&
      ((cur.location?.location) ?? '') === ((want.location?.location) ?? '') &&
      TodoReminderMirror.sameNumberArray(cur.reminderTime, want.reminderTime);
  }

  /**
   * 同步未来提醒到「小褚待办提醒」系统日历账户。
   * 返回实际托管的条数；无日历权限返回 -1；发生异常返回 -2。
   */
  static async sync(
    context: common.Context,
    rows: LocalEvent[],
    mirroredCalKeys: Set<string>,
    mutedCalKeys: string[]
  ): Promise<number> {
    if (!(await TodoReminderMirror.hasPermission())) {
      TodoReminderMirror.managedKeys.clear();
      TodoReminderMirror.lastSyncedCount = 0;
      hilog.warn(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s', '系统日历提醒兜底跳过：未获得日历读写权限');
      return -1;
    }
    if (TodoReminderMirror.syncing) {
      return TodoReminderMirror.lastSyncedCount;
    }
    TodoReminderMirror.syncing = true;
    try {
      const now: number = Date.now();
      const desiredMap: Map<string, calendarManager.Event> = new Map<string, calendarManager.Event>();
      const nextManaged: Set<string> = new Set<string>();

      for (const e of rows) {
        if (mutedCalKeys.includes(e.calKey)) {
          continue;
        }
        // 已镜像到系统日历的日程由镜像账户负责提醒；待办不会进入镜像账户，必须兜底
        if (e.kind !== 'todo' && mirroredCalKeys.has(e.calKey)) {
          continue;
        }
        const isTodo: boolean = e.kind === 'todo';
        const baseTime: number = isTodo ? (e.dtstart > 0 ? e.dtstart : e.startTime) : e.startTime;
        if (baseTime <= 0) {
          continue;
        }
        const rems: number[] = TodoReminderMirror.reminderListOf(e, baseTime, now);
        if (rems.length === 0) {
          continue;
        }
        let startTs: number = baseTime;
        let endTs: number = isTodo
          ? Math.max(baseTime + 60000, e.startTime > baseTime ? e.startTime : baseTime + 60000)
          : Math.max(e.startTime + 60000, e.endTime);
        if (e.isAllDay) {
          const norm: number[] = normalizeAllDayRange(startTs, endTs);
          startTs = norm[0];
          endTs = norm[1];
        }
        const identifier: string = `${e.kind}_${e.id}`;
        const ev: calendarManager.Event = {
          type: calendarManager.EventType.NORMAL,
          title: isTodo ? `[待办] ${e.title !== '' ? e.title : '(无标题)'}` : (e.title !== '' ? e.title : '(无标题)'),
          startTime: startTs,
          endTime: endTs,
          isAllDay: e.isAllDay,
          description: e.description,
          identifier: identifier,
          reminderTime: rems
        };
        if (e.location !== '') {
          ev.location = { location: e.location };
        }
        desiredMap.set(identifier, ev);
        nextManaged.add(identifier);
      }

      const cal: calendarManager.Calendar | null =
        await TodoReminderMirror.findOrCreateCalendar(context, desiredMap.size > 0);
      if (cal === null) {
        TodoReminderMirror.managedKeys = new Set<string>();
        TodoReminderMirror.lastSyncedCount = 0;
        return 0;
      }

      // 该版本 HarmonyOS CalendarKit 传入 getEvents(undefined, fields) 会报 401 type error，必须无参调用
      const existing: calendarManager.Event[] = await cal.getEvents();
      TodoReminderMirror.rememberDue(existing, Date.now());

      const delIds: number[] = [];
      const seenIdentifiers: Set<string> = new Set<string>();
      for (const cur of existing) {
        const key: string = cur.identifier ?? '';
        if (!TodoReminderMirror.owns(key)) {
          continue;
        }
        const want: calendarManager.Event | undefined = desiredMap.get(key);
        if (want === undefined || seenIdentifiers.has(key)) {
          if (cur.id !== undefined) {
            delIds.push(cur.id);
          }
          continue;
        }
        seenIdentifiers.add(key);
        if (!TodoReminderMirror.isSameEvent(cur, want) && cur.id !== undefined) {
          want.id = cur.id;
          await cal.updateEvent(want);
        }
        desiredMap.delete(key);
      }

      if (delIds.length > 0) {
        await cal.deleteEvents(delIds);
      }
      for (const want of desiredMap.values()) {
        await cal.addEvent(want);
      }

      TodoReminderMirror.managedKeys = nextManaged;
      TodoReminderMirror.lastSyncedCount = nextManaged.size;
      hilog.warn(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s',
        `系统日历提醒兜底同步完成：托管 ${nextManaged.size} 条，新增 ${desiredMap.size} 条，删除 ${delIds.length} 条`);
      return nextManaged.size;
    } catch (err) {
      const e = err as BusinessError;
      TodoReminderMirror.managedKeys.clear();
      TodoReminderMirror.lastSyncedCount = 0;
      hilog.error(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s',
        `系统日历提醒兜底同步失败: code=${e.code ?? ''} msg=${e.message ?? ''}`);
      return -2;
    } finally {
      TodoReminderMirror.syncing = false;
    }
  }

  /** 当代理提醒确认可用时清理兜底账户内的提醒，避免双通道重复提醒 */
  static async clearAll(context: common.Context): Promise<void> {
    if (!(await TodoReminderMirror.hasPermission())) {
      TodoReminderMirror.managedKeys.clear();
      TodoReminderMirror.lastSyncedCount = 0;
      return;
    }
    try {
      const cal: calendarManager.Calendar | null = await TodoReminderMirror.findOrCreateCalendar(context, false);
      if (cal === null) {
        TodoReminderMirror.managedKeys.clear();
        TodoReminderMirror.lastSyncedCount = 0;
        return;
      }
      const existing: calendarManager.Event[] = await cal.getEvents();
      TodoReminderMirror.rememberDue(existing, Date.now());
      const ids: number[] = [];
      for (const cur of existing) {
        if (cur.id !== undefined && TodoReminderMirror.owns(cur.identifier ?? '')) {
          ids.push(cur.id);
        }
      }
      if (ids.length > 0) {
        await cal.deleteEvents(ids);
      }
      TodoReminderMirror.managedKeys.clear();
      TodoReminderMirror.lastSyncedCount = 0;
    } catch (err) {
      const e = err as BusinessError;
      hilog.error(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s',
        `清理系统日历提醒兜底失败: code=${e.code ?? ''} msg=${e.message ?? ''}`);
    }
  }
}
