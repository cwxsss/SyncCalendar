// entry/src/main/ets/common/ReminderService.ets
// 日程提醒，双模式：
// 1) 系统代理提醒（reminderAgentManager）：需要华为审批的"代理提醒使用权限"，
//    未申请的普通应用配额为 0（发布报 1700002 且池内为 0）
// 2) 应用内通知（notificationManager）：配额为 0 时的降级方案。
//    依赖应用进程存活（前台或"后台持续同步"长时任务），由自动同步定时器驱动，
//    每次检查把"提醒时刻刚好已到"的日程用本地通知发出。
import { reminderAgentManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EventDb, LocalEvent } from './EventDb';
import { AppSettings } from './AppSettings';
import { AccountStore } from './AccountStore';
import { SystemCalendarMirror } from './SystemCalendarMirror';
import { TodoReminderMirror } from './TodoReminderMirror';
import { LogUtil } from './LogUtil';

const REMINDER_DOMAIN = 0x0000;
const REMINDER_TAG = 'SyncCalReminder';

export class ReminderService {
  // 系统对单应用代理提醒上限 30 条，留 5 个余量给测试提醒等临时请求
  private static readonly MAX_REMINDERS: number = 25;
  private static readonly WINDOW: number = 7 * 86400000; // 只排未来 7 天

  /** 代理提醒可用性：null=未探测（每次进程启动重新探测），false=配额为0（优先系统日历兜底，其次应用内通知），true=可用 */
  static agentAvailable: boolean | null = null;
  static lastModeStatus: string = '尚未探测（保存带提醒事项后自动更新）';
  private static refreshQueue: Promise<void> = Promise.resolve();

  static statusSummary(): string {
    return ReminderService.lastModeStatus;
  }

  private static logWarn(msg: string): void {
    LogUtil.write(msg);
    hilog.warn(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s', msg);
  }

  private static logErr(msg: string): void {
    LogUtil.write(msg);
    hilog.error(REMINDER_DOMAIN, REMINDER_TAG, '%{public}s', msg);
  }

  /** calKey → 日历本名称缓存（通知文案用），60 秒刷新一次 */
  private static calNameCache: Map<string, string> = new Map();
  private static calNameLoadedAt: number = 0;

  /** 已镜像到系统日历的 calKey 集合缓存（避免重复排提醒），30 秒刷新一次 */
  private static mirroredCalKeys: Set<string> = new Set();
  private static mirroredLoadedAt: number = 0;

  /**
   * ⭐⭐ 取"已镜像到系统日历"的日历本 calKey 集合（0.0.8 修复双通道重复提醒）。
   *
   * 镜像到系统日历后，**系统日历自己会提醒**（条目的 reminderTime）；
   * 若 App 再为同一个本排代理提醒 → 同一条日程提醒两次。
   * 因此这里返回"该由系统日历负责提醒"的本，App 侧**完全不再提醒**它们。
   *
   * ⚠️ 判据是"**镜像账户真实存在**"（`SystemCalendarMirror.mirroredCalKeys`），
   *    而不是"用户勾选了要镜像"—— 后者只是意图，本可能还没被真正写进系统日历；
   *    按意图跳过会导致"两边都不提醒"（漏提醒）。
   * ⚠️ 返回空集 = 不跳过任何本（保守：宁可多提醒，不可漏提醒）。
   */
  private static async mirroredKeys(context: common.Context): Promise<Set<string>> {
    if (Date.now() - ReminderService.mirroredLoadedAt < 30000
      && ReminderService.mirroredCalKeys.size > 0) {
      return ReminderService.mirroredCalKeys;
    }
    const out: Set<string> = await SystemCalendarMirror.mirroredCalKeys(context);
    ReminderService.mirroredCalKeys = out;
    ReminderService.mirroredLoadedAt = Date.now();
    return out;
  }

  /** 镜像开关变化后调用，让缓存立即失效（如用户关闭镜像 → 立刻恢复 App 提醒） */
  static invalidateMirrorCache(): void {
    ReminderService.mirroredLoadedAt = 0;
    ReminderService.mirroredCalKeys = new Set();
  }

  /** 日历本名称（通知文案用）：缓存 60 秒，'local' = 本机日历 */
  private static async calName(context: common.Context, calKey: string): Promise<string> {
    if (Date.now() - ReminderService.calNameLoadedAt > 60000
      || ReminderService.calNameCache.size === 0) {
      const map: Map<string, string> = new Map();
      map.set('local', '本机日历');
      try {
        const accounts = await AccountStore.loadAll(context);
        for (const acc of accounts) {
          for (let i: number = 0; i < acc.calendarHrefs.length; i++) {
            const bookName: string = i < acc.calendarNames.length
              ? acc.calendarNames[i] : `日历本${i + 1}`;
            map.set(`${acc.id}_${i}`, `${acc.name}·${bookName}`);
          }
        }
      } catch (err) {
        // 读取失败用旧缓存
      }
      ReminderService.calNameCache = map;
      ReminderService.calNameLoadedAt = Date.now();
    }
    const name: string | undefined = ReminderService.calNameCache.get(calKey);
    return name !== undefined ? name : '日历';
  }

  private static delay(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, ms);
    });
  }

  /** 当前系统里本应用的有效提醒条数 */
  private static async poolCount(): Promise<number> {
    try {
      const all = await reminderAgentManager.getValidReminders();
      return all.length;
    } catch (err) {
      return -1;
    }
  }

  /**
   * 发布单条代理提醒，1700002（池满/配额0）时清空后等待释放再重试，最多 3 轮。
   * 3 轮后仍满且池内为 0 → 判定配额为 0（需华为邮件申请权限），抛出标记错误。
   */
  private static async publishWithRetry(request: reminderAgentManager.ReminderRequestCalendar): Promise<void> {
    try {
      await reminderAgentManager.publishReminder(request);
      ReminderService.agentAvailable = true;
      return;
    } catch (err) {
      const e = err as BusinessError;
      if (e.code !== 1700002) {
        // ArkTS 只允许抛 Error：错误码编入消息，调用方从 message 解析
        throw new Error(`${e.code}:${e.message}`);
      }
      // 池内为 0 却报 1700002 说明无代理提醒配额（而非池满），无需清空重试 4.5 秒
      if (await ReminderService.isQuotaZero()) {
        throw new Error('1700002:代理提醒配额为 0');
      }
    }
    for (let attempt: number = 1; attempt <= 3; attempt++) {
      // 已触发的代理提醒会残留为通知，一并清理
      try {
        await notificationManager.cancelAll();
      } catch (err) {
        // 忽略
      }
      await reminderAgentManager.cancelAllReminders();
      await ReminderService.delay(1500);
      const remain: number = await ReminderService.poolCount();
      LogUtil.write(`提醒池满（第 ${attempt} 次腾位）：清空后剩余 ${remain} 条，重试发布`);
      try {
        await reminderAgentManager.publishReminder(request);
        ReminderService.agentAvailable = true;
        return;
      } catch (err) {
        const e = err as BusinessError;
        if (e.code !== 1700002) {
          throw new Error(`${e.code}:${e.message}`);
        }
      }
    }
    throw new Error('1700002:提醒池腾位 3 轮后仍满');
  }

  /** 判定"配额为 0"：1700002 且系统内有效提醒为 0（没有超额却报超额 = 没有配额） */
  private static async isQuotaZero(): Promise<boolean> {
    const remain: number = await ReminderService.poolCount();
    return remain <= 0;
  }

  /** 提醒基准时间：待办优先取开始时间 dtstart，无开始时间回退截止时间 startTime（DUE）；日程取 startTime */
  private static remindBaseTime(e: LocalEvent): number {
    if (e.kind === 'todo') {
      return e.dtstart > 0 ? e.dtstart : e.startTime;
    }
    return e.startTime;
  }

  private static async syncSystemReminderFallback(context: common.Context): Promise<number> {
    const now: number = Date.now();
    const eventRows: LocalEvent[] =
      await EventDb.queryRemindable(context, now, now + ReminderService.WINDOW);
    const todoRows: LocalEvent[] =
      await EventDb.queryRemindableTodos(context, now, now + ReminderService.WINDOW);
    const muted: string[] = await AppSettings.getMutedReminderKeys(context);
    const mirrored: Set<string> = await ReminderService.mirroredKeys(context);
    const count: number = await TodoReminderMirror.sync(context, eventRows.concat(todoRows), mirrored, muted);
    if (count >= 0) {
      ReminderService.lastModeStatus = `代理提醒配额为 0（1700002），已由系统日历「小褚待办提醒」托管 ${count} 条`;
    } else if (count === -1) {
      ReminderService.lastModeStatus = '代理提醒配额为 0 且无日历写权限，仅前台应用内通知可用';
    } else {
      ReminderService.lastModeStatus = '代理提醒配额为 0，系统日历兜底同步失败（详见日志）';
    }
    return count > 0 ? count : 0;
  }

  /** 全量重建提醒：代理可用走代理提醒并清理兜底；配额为 0 时自动走系统日历兜底 */
  static async refreshReminders(context: common.Context): Promise<number> {
    // 前台保存、自动同步和后台任务可能相邻到达。串行重读数据库，避免重复发布或漏掉最后一次取消。
    const job = ReminderService.refreshQueue.then((): Promise<number> => ReminderService.refreshOnce(context));
    ReminderService.refreshQueue = job.then((): void => {}, (): void => {});
    return await job;
  }

  private static async refreshOnce(context: common.Context): Promise<number> {
    let published: number = 0;
    if (ReminderService.agentAvailable === false) {
      return await ReminderService.syncSystemReminderFallback(context);
    }
    try {
      await reminderAgentManager.cancelAllReminders();
      const before: number = await ReminderService.poolCount();
      if (before > 0) {
        LogUtil.write(`取消全部提醒后系统仍剩 ${before} 条`);
      }
      const now: number = Date.now();
      // ⭐ #38 日程 + 待办一起排提醒。两类分别查（过滤条件不同：
      //    待办要求 completed=0，日程无此概念），合并后统一处理。
      const eventRows: LocalEvent[] =
        await EventDb.queryRemindable(context, now, now + ReminderService.WINDOW);
      const todoRows: LocalEvent[] =
        await EventDb.queryRemindableTodos(context, now, now + ReminderService.WINDOW);
      const rows: LocalEvent[] = eventRows.concat(todoRows);
      // 提醒静音的日历本（如别人分享的本）：其中所有日程都不再提醒
      const muted: string[] = await AppSettings.getMutedReminderKeys(context);
      // ⭐⭐ 已镜像到系统日历的本：由系统日历负责提醒，App 不再重复排（消除"提醒两次"）
      const mirrored: Set<string> = await ReminderService.mirroredKeys(context);
      if (mirrored.size > 0) {
        LogUtil.write(`提醒跳过 ${mirrored.size} 个已镜像到系统日历的日历本（交由系统日历提醒）`);
      }
      for (const e of rows) {
        if (muted.includes(e.calKey)) {
          continue;
        }
        if (e.kind !== 'todo' && mirrored.has(e.calKey)) {
          continue; // ⭐ 已镜像的日程由系统日历提醒；待办不会镜像到系统日历，必须保留 App 提醒
        }
        if (published >= ReminderService.MAX_REMINDERS) {
          break;
        }
        // 多提醒：每个提前量各发一条（含旧单提醒数据回退）
        const rems: number[] = ReminderService.uniqueReminders(e);
        for (const rem of rems) {
          if (published >= ReminderService.MAX_REMINDERS) {
            break;
          }
          const baseTime: number = ReminderService.remindBaseTime(e);
          if (baseTime <= 0) {
            continue;
          }
          const remMin: number = (rem === -1 ? 0 : rem);
          const remindAt: number = baseTime - remMin * 60000;
          if (remindAt <= now) {
            continue; // 提醒时间已过
          }
          const d = new Date(remindAt);
          const calName: string = await ReminderService.calName(context, e.calKey);
          // 文案按类型与基准区分：待办有开始时间按「开始」，仅截止按「到期」
          const isTodo: boolean = e.kind === 'todo';
          const useDue: boolean = isTodo && e.dtstart <= 0;
          const request: reminderAgentManager.ReminderRequestCalendar = {
            reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR,
            dateTime: {
              year: d.getFullYear(),
              month: d.getMonth() + 1,
              day: d.getDate(),
              hour: d.getHours(),
              minute: d.getMinutes(),
              second: 0
            },
            title: isTodo ? '待办提醒' : '日程提醒',
            content: isTodo
              ? ((rem === -1 || rem === 0)
                ? (useDue
                  ? `「${calName}」中的待办「${e.title}」现在到期`
                  : `「${calName}」中的待办「${e.title}」现在开始`)
                : (useDue
                  ? `「${calName}」中的待办「${e.title}」将在 ${rem} 分钟后到期`
                  : `「${calName}」中的待办「${e.title}」将在 ${rem} 分钟后开始`))
              : ((rem === -1 || rem === 0)
                ? `「${calName}」中的「${e.title}」现在开始`
                : `「${calName}」中的「${e.title}」将在 ${rem} 分钟后开始`),
            notificationId: (e.id * 10 + (rem === -1 ? 9 : rem)) % 100000,
            expiredContent: useDue ? '该待办已到期' : (isTodo ? '该待办已开始' : '该日程已开始'),
            ringDuration: 5,
            snoozeTimes: 0,
            timeInterval: 0
          };
          await ReminderService.publishWithRetry(request);
          published++;
        }
      }
      const after: number = await ReminderService.poolCount();
      if (published > 0) {
        ReminderService.lastModeStatus = `系统代理提醒正常（已排程 ${published} 条）`;
      } else {
        ReminderService.lastModeStatus = '当前窗口（7天）内无待发提醒，代理提醒尚未探测';
      }
      // 重启后配额尚未探测、窗口已空时也必须回收上次的临时日程。
      await TodoReminderMirror.clearAll(context);
      ReminderService.logWarn(`提醒刷新完成：发布 ${published} 个提醒（窗口 7 天，静音日历本 ${muted.length} 个，池内现有 ${after} 条）`);
      return published;
    } catch (err) {
      const e = err as Error;
      if (e.message.startsWith('1700002') && await ReminderService.isQuotaZero()) {
        // 配额为 0：普通应用未获代理提醒权限，立即切换系统日历兜底 + 应用内通知
        ReminderService.agentAvailable = false;
        await AppSettings.setReminderTick(context, Date.now());
        ReminderService.logWarn('代理提醒配额为 0（1700002），已切换为系统日历兜底 + 应用内通知模式');
        return await ReminderService.syncSystemReminderFallback(context);
      }
      ReminderService.logErr(`提醒刷新失败: ${e.message}`);
      return published;
    }
  }

  private static uniqueReminders(e: LocalEvent): number[] {
    const raw: number[] = e.reminders.length > 0 ? e.reminders
      : (e.reminder > 0 || e.reminder === -1 ? [e.reminder] : []);
    return Array.from(new Set<number>(raw.map((r: number): number => r === 0 ? -1 : r)));
  }

  /**
   * 应用内提醒检查（降级模式）：由自动同步定时器高频调用。
   * 把"提醒时刻落在上次检查~现在之间"的日程用本地通知发出。
   * App 进程被杀期间的提醒会错过（超过 2 分钟不补发），长时任务可避免。
   */
  static async tickReminders(context: common.Context): Promise<number> {
    if (ReminderService.agentAvailable !== false) {
      return 0; // 代理提醒可用或未判定，不需要降级
    }
    try {
      const now: number = Date.now();
      const last: number = await AppSettings.getReminderTick(context);
      if (last <= 0) {
        await AppSettings.setReminderTick(context, now); // 首次运行：只记基线不补发
        return 0;
      }
      const from: number = Math.max(last, now - 2 * 60000); // 最多补发 2 分钟内的错过提醒
      await AppSettings.setReminderTick(context, now);
      // 下界必须使用 from 而非 now：否则「到期时 / 开始时」(rem=-1) 刚过整点就会被 SQL 过滤掉
      const eventRows: LocalEvent[] =
        await EventDb.queryRemindable(context, from, now + ReminderService.WINDOW);
      const todoRows: LocalEvent[] =
        await EventDb.queryRemindableTodos(context, from, now + ReminderService.WINDOW);
      const rows: LocalEvent[] = eventRows.concat(todoRows);
      const muted: string[] = await AppSettings.getMutedReminderKeys(context);
      // ⭐⭐ 已镜像到系统日历的本：日程由系统日历提醒，待办不会被镜像故仍由 App 提醒
      const mirrored: Set<string> = await ReminderService.mirroredKeys(context);
      let fired: number = 0;
      for (const e of rows) {
        if (muted.includes(e.calKey)) {
          continue;
        }
        if (e.kind !== 'todo' && mirrored.has(e.calKey)) {
          continue; // ⭐ 已镜像的日程交由系统日历提醒；待办不进系统日历，不可跳过
        }
        if (TodoReminderMirror.isManaged(e.kind, e.id)) {
          continue; // ⭐ 已由「小褚待办提醒」系统日历账户托管，避免双通道重复提醒
        }
        const rems: number[] = ReminderService.uniqueReminders(e);
        for (const rem of rems) {
          const baseTime: number = ReminderService.remindBaseTime(e);
          if (baseTime <= 0) {
            continue;
          }
          const remMin: number = (rem === -1 ? 0 : rem);
          const remindAt: number = baseTime - remMin * 60000;
          if (remindAt <= from || remindAt > now || TodoReminderMirror.wasScheduled(e.kind, e.id, remindAt)) {
            continue; // 不在本次检查窗口内
          }
          const calName: string = await ReminderService.calName(context, e.calKey);
          const isTodo: boolean = e.kind === 'todo';
          const useDue: boolean = isTodo && e.dtstart <= 0;
          const minLeft: number = Math.max(0,
            Math.ceil((baseTime - Date.now()) / 60000));
          const text: string = isTodo
            ? ((rem === -1 || rem === 0 || minLeft === 0)
              ? (useDue
                ? `「${calName}」中的待办「${e.title}」现在到期`
                : `「${calName}」中的待办「${e.title}」现在开始`)
              : (useDue
                ? `「${calName}」中的待办「${e.title}」将在 ${minLeft} 分钟后到期`
                : `「${calName}」中的待办「${e.title}」将在 ${minLeft} 分钟后开始`))
            : ((rem === -1 || rem === 0 || minLeft === 0)
              ? `「${calName}」中的「${e.title}」现在开始`
              : `「${calName}」中的「${e.title}」将在 ${minLeft} 分钟后开始`);
          const fired2: number = await ReminderService.notifyNow(
            isTodo ? '待办提醒' : '日程提醒', text,
            (e.id * 10 + (rem === -1 ? 9 : rem)) % 100000);
          if (fired2 === 0) {
            fired++;
          }
        }
      }
      if (fired > 0) {
        LogUtil.write(`应用内提醒：本次发出 ${fired} 条到点提醒`);
      }
      return fired;
    } catch (err) {
      const e = err as Error;
      LogUtil.write(`应用内提醒检查失败: ${e.message}`);
      return 0;
    }
  }

  /** 日历本通知渠道（SOCIAL_COMMUNICATION 默认横幅+锁屏+响铃振动），只注册一次 */
  private static slotReady: boolean = false;

  private static async ensureSlot(): Promise<void> {
    if (ReminderService.slotReady) {
      return;
    }
    try {
      // 本 SDK 无锁屏可见性 API（已废弃），锁屏显示由系统"锁屏通知"设置 + 渠道默认行为决定
      await notificationManager.addSlot(notificationManager.SlotType.SOCIAL_COMMUNICATION);
    } catch (err) {
      // 渠道已存在等情况忽略
    }
    ReminderService.slotReady = true;
  }

  /** 立即发一条本地通知。返回 0 表示成功 */
  private static async notifyNow(title: string, text: string, id: number): Promise<number> {
    await ReminderService.ensureSlot();
    try {
      const request: notificationManager.NotificationRequest = {
        id: id,
        notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: title,
            text: text,
            additionalText: ''
          }
        }
      };
      await notificationManager.publish(request);
      return 0;
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`本地通知发布失败: ${e.code} - ${e.message}`);
      return -1;
    }
  }

  private static fmt(ms: number): string {
    const d = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    return `${d.getMonth() + 1}月${d.getDate()}日 ${p(d.getHours())}:${p(d.getMinutes())}`;
  }
}
