import { SyncHistory } from './SyncHistory';
// entry/src/main/ets/common/SyncEngine.ets
// 双向同步引擎：先推本地修改（PUT/DELETE），再拉远端变更（REPORT + etag 增量）
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import process from '@ohos.process';
import { DavAccount, AccountStore } from './AccountStore';
import { EventDb, LocalEvent, RemoteEvent } from './EventDb';
import { IcsUtil } from './IcsUtil';
import { DavClient, DavColorEntry, DavHttpError, RemoteItem } from './DavClient';
import { LogUtil } from './LogUtil';
import { AppSettings } from './AppSettings';
import { SystemCalendarMirror } from './SystemCalendarMirror';

/**
 * ⭐ "已有同步任务正在进行"专用错误类型。
 *
 * 背景（用户反馈）：后台同步进行中时，用户再点「手动同步」或在账号管理点「保存并同步」，
 * 会并发触发第二轮同步；互斥锁把它拦下来，但那时抛的是普通 Error → 界面统一显示
 * "同步失败：该账号正在同步中，请稍后再试"。用户看到"失败"会误以为出了问题。
 *
 * 正确做法：并发被拦下时**不是失败**，而应提示"有同步任务正在进行中，请耐心等待"。
 * 因此用这个独立类型与真正的同步故障区分开，界面据此改提示语（而非报错）。
 */
export class SyncBusyError extends Error {
  constructor() {
    super('SYNC_BUSY');
  }
}

export class SyncStoppedError extends Error {
  constructor() {
    super('SYNC_STOPPED');
  }
}

export class SyncProgress {
  accId: string = '';
  bookIndex: number = 0;
  bookCount: number = 0;
  bookName: string = '';
  completedBooks: number = 0;
  skippedBooks: number = 0;
  fetchedResources: number = 0;
  totalResources: number = 0;
  bookFetchedResources: number = 0;
  bookTotalResources: number = 0;
  bookSkipped: boolean = false;
  phase: string = 'starting';
}

export type SyncProgressListener = (progress: SyncProgress) => void;

class SyncLockEntry {
  since: number = 0;
  token: number = 0;
}

export class SyncEngine {
  /** 正在同步中的账号 id → 锁信息：防止超时后的"僵尸同步"误删新锁与并发写库 */
  private static activeSyncs: Map<string, SyncLockEntry> = new Map();
  private static nextLockToken: number = 1;
  /** 互斥锁最长持有时间：超过视为异常残留（如进程挂起后网络停摆），允许抢占 */
  private static readonly LOCK_STALE_MS: number = 15 * 60 * 1000;
  private static stopRequests: Set<string> = new Set<string>();
  private static progressListeners: Map<string, SyncProgressListener> = new Map();

  static requestStop(accId: string): void {
    SyncEngine.stopRequests.add(accId);
  }

  static isStopRequested(accId: string): boolean {
    return SyncEngine.stopRequests.has(accId);
  }

  static setProgressListener(accId: string, listener: SyncProgressListener | undefined): void {
    if (listener === undefined) {
      SyncEngine.progressListeners.delete(accId);
    } else {
      SyncEngine.progressListeners.set(accId, listener);
    }
  }

  private static emitProgress(progress: SyncProgress): void {
    const listener = SyncEngine.progressListeners.get(progress.accId);
    if (listener === undefined) {
      return;
    }
    try {
      listener(progress);
    } catch (_err) {
      // UI 生命周期结束不应影响同步落盘。
    }
  }

  private static throwIfStopRequested(accId: string): void {
    if (SyncEngine.stopRequests.has(accId)) {
      throw new SyncStoppedError();
    }
  }

  /** 某账号当前是否正在同步（供界面判断，不触发任何操作） */
  static isSyncing(accId: string): boolean {
    const entry: SyncLockEntry | undefined = SyncEngine.activeSyncs.get(accId);
    if (entry === undefined) {
      return false;
    }
    return Date.now() - entry.since < SyncEngine.LOCK_STALE_MS;
  }

  /** 当前是否有任意账号正在同步 */
  static isAnySyncing(): boolean {
    const now: number = Date.now();
    for (const entry of SyncEngine.activeSyncs.values()) {
      if (now - entry.since < SyncEngine.LOCK_STALE_MS) {
        return true;
      }
    }
    return false;
  }

  /**
   * 给异步操作加超时保护，防止网络挂起导致界面一直转圈
   */
  static withTimeout<T>(task: Promise<T>, ms: number): Promise<T> {
    return Promise.race<T>([
      task,
      new Promise<T>((_resolve: (value: T) => void, reject: (reason?: Error) => void) => {
        setTimeout(() => reject(new Error(`同步超时(${Math.round(ms / 1000)}秒)`)), ms);
      })
    ]);
  }

  /**
   * 同步一个 CalDAV 账号（先推该账号的本地修改，再拉远端变更），
   * 返回远端事件总数（拉取侧）。带 120 秒超时保护。
   */
  static async syncAccount(context: common.Context, acc: DavAccount, failedOnly: boolean = false): Promise<number> {
    // 同一账号互斥：超时被掐断后内层任务仍在后台运行，期间不允许再次同步该账号。
    // 锁超过 LOCK_STALE_MS 未释放（如熄屏挂起导致任务冻结）则视为残留，允许抢占
    const entry: SyncLockEntry | undefined = SyncEngine.activeSyncs.get(acc.id);
    if (entry !== undefined) {
      if (Date.now() - entry.since < SyncEngine.LOCK_STALE_MS) {
        // ⭐ 抛专用类型：界面据此提示"同步进行中，请耐心等待"而非"失败"
        throw new SyncBusyError();
      }
      LogUtil.write(`同步互斥锁超时残留（账号 id=${acc.id}），强制释放并重新同步`);
    }
    const lockToken: number = SyncEngine.nextLockToken++;
    const newEntry = new SyncLockEntry();
    newEntry.since = Date.now();
    newEntry.token = lockToken;
    SyncEngine.activeSyncs.set(acc.id, newEntry);
    // 旧轮收到停止请求后，新轮拿到锁即开始新的配置。
    SyncEngine.stopRequests.delete(acc.id);
    const leaseId: string = `${process.pid}_${lockToken}_${Date.now()}`;
    if (!SyncEngine.acquireProcessLease(context, acc.id, leaseId)) {
      SyncEngine.activeSyncs.delete(acc.id);
      throw new SyncBusyError();
    }
    let innerStarted = false;
    const t0: number = Date.now();
    // 日志不记录账号名（用户自定义，可能含个人信息），以 id + 服务器地址定位
    LogUtil.write(`========== 同步账号 id=${acc.id} 开始：服务器 ${acc.serverUrl}，共 ${acc.calendarHrefs.length} 个日历本 ==========`);
    try {
      // ⭐ 库结构升级（recurrence_id 列）：老库里覆盖实例的该列全是 0，而被丢弃的
      //    RECURRENCE-ID 无法从本地任何字段反推 → 必须靠一次全量重拉（GET 每个 .ics）回填。
      //    不回填的后果：把某次发生改期的覆盖实例无法排除主事件在原时间的那次发生，
      //    App 与系统日历里同一日程会显示两条（幽灵日程）。
      //    ⚠️ 判据必须是**数据库里的真实状态**：内存标志会被卡片进程/进程重启吃掉
      //    （2026-09-19 实测两次同步都没触发）。回填完成后计数自然归 0，不会反复重拉。
      await EventDb.getDb(context);
      const ridMissing: number = await EventDb.countOverridesMissingRecurrenceId(context);
      if (ridMissing > 0) {
        LogUtil.write(`recurrence_id 待回填 ${ridMissing} 条覆盖实例 → 重置"一次性全量重拉"`);
        await AppSettings.resetFullRefetch(context);
      }
      // 全量重拉（升级后首次）要逐个 GET 所有资源，放宽超时到 10 分钟；常规 5 分钟
      const fullRefetch: boolean = await AppSettings.isFullRefetchPending(context);
      const timeoutMs: number = fullRefetch || !acc.lastSyncTime ? 600000 : 300000;
      // 内层任务真正结束（无论成败）才释放互斥锁；仅当 token 仍属于本次任务时才删除，避免误删抢占后的新锁
      const inner: Promise<number> = SyncEngine.syncAccountInner(context, acc, failedOnly);
      innerStarted = true;
      inner.catch((): void => {}).finally((): void => {
        const cur: SyncLockEntry | undefined = SyncEngine.activeSyncs.get(acc.id);
        if (cur !== undefined && cur.token === lockToken) {
          SyncEngine.activeSyncs.delete(acc.id);
        }
        SyncEngine.releaseProcessLease(context, acc.id, leaseId);
      });
      const r: number = await SyncEngine.withTimeout<number>(inner, timeoutMs).catch((error: Error): number => {
        if (error.message.startsWith('同步超时')) { SyncEngine.requestStop(acc.id); }
        throw error;
      });
      LogUtil.write(`同步账号 id=${acc.id} 完成：拉取 ${r} 条日程，耗时 ${Math.round((Date.now() - t0) / 1000)} 秒`);
      await SyncHistory.record(context, acc.id, acc.calendarNextRetry.some((t: number) => t > Date.now())
        ? '部分未同步，等待重试' : '同步完成');
      return r;
    } catch (err) {
      if (!innerStarted && SyncEngine.activeSyncs.get(acc.id)?.token === lockToken) {
        SyncEngine.activeSyncs.delete(acc.id);
        SyncEngine.releaseProcessLease(context, acc.id, leaseId);
      }
      if (!(err instanceof SyncBusyError) && !(err instanceof SyncStoppedError)) {
        await SyncHistory.record(context, acc.id, SyncHistory.explain((err as Error).message));
      }
      // ⭐ "正在同步中"与 HTTP 状态错误原样抛出（便于上层识别 401 凭据失效与并发忙碌）
      if (err instanceof SyncBusyError || err instanceof SyncStoppedError || err instanceof DavHttpError) {
        throw err as Error;
      }
      const e = err as BusinessError;
      LogUtil.write(`同步账号 id=${acc.id} 失败：${e.message}（耗时 ${Math.round((Date.now() - t0) / 1000)} 秒）`);
      throw new Error(e.message !== '' ? e.message : `错误码 ${e.code}`);
    }
  }

  /** 跨进程文件租约路径 */
  private static leasePath(context: common.Context, accId: string): string {
    const safeId: string = accId.replace(/[^A-Za-z0-9._-]/g, '_');
    return `${context.filesDir}/sync_lease_${safeId}.lock`;
  }

  /** 尝试获取跨进程文件租约（防止主进程与卡片进程并发同步同一账号） */
  static acquireProcessLease(context: common.Context, accId: string, leaseId: string): boolean {
    const path: string = SyncEngine.leasePath(context, accId);
    const now: number = Date.now();
    try {
      if (fs.accessSync(path)) {
        const content: string = fs.readTextSync(path);
        const sep: number = content.indexOf('|');
        if (sep > 0) {
          const exp: number = Number(content.substring(sep + 1));
          if (!Number.isNaN(exp) && exp > now) {
            return false;
          }
        }
      }
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, `${leaseId}|${now + SyncEngine.LOCK_STALE_MS}`);
      } finally {
        fs.closeSync(f);
      }
      return true;
    } catch (_err) {
      // 文件锁异常时降级放行，由内存锁兜底
      return true;
    }
  }

  /** 释放跨进程文件租约（仅当仍属于自己时删除） */
  static releaseProcessLease(context: common.Context, accId: string, leaseId: string): void {
    const path: string = SyncEngine.leasePath(context, accId);
    try {
      if (!fs.accessSync(path)) {
        return;
      }
      const content: string = fs.readTextSync(path);
      if (content.startsWith(`${leaseId}|`)) {
        fs.unlinkSync(path);
      }
    } catch (_err) {
      // 忽略清理失败
    }
  }

  /** 颜色与写权限刷新节流：同一账号 30 分钟内不重复探测 */
  private static colorRefreshAt: Map<string, number> = new Map();
  private static readonly COLOR_REFRESH_INTERVAL_MS: number = 30 * 60 * 1000;

  /** 只按 href 合并同步产生的元数据，保留最新账号的日历本选择。 */
  private static async saveMetadata(context: common.Context, acc: DavAccount, colors: boolean): Promise<void> {
    await AccountStore.updateLatest(context, (accounts: DavAccount[]): boolean => {
      let changed = false;
      const latest = accounts.find((a: DavAccount): boolean =>
        a.id === acc.id && a.serverUrl === acc.serverUrl && a.username === acc.username);
      if (latest === undefined) {
        return false;
      }
      // 保留当前选择、排序和名称，仅合并服务器探测值和重试状态。
      for (let i = 0; i < latest.calendarHrefs.length; i++) {
        const j = acc.calendarHrefs.indexOf(latest.calendarHrefs[i]);
        if (j < 0) {
          continue;
        }
        if (colors && j < acc.calendarColors.length) {
          while (latest.calendarColors.length <= i) { latest.calendarColors.push(''); }
          latest.calendarColors[i] = acc.calendarColors[j];
        }
        if (colors && j < acc.calendarWritable.length) {
          while (latest.calendarWritable.length <= i) { latest.calendarWritable.push('1'); }
          latest.calendarWritable[i] = acc.calendarWritable[j];
        }
        if (colors) {
          changed = true;
          continue;
        }
        if ((latest.calendarFailCount[i] ?? 0) === (acc.calendarFailCount[j] ?? 0) &&
          (latest.calendarNextRetry[i] ?? 0) === (acc.calendarNextRetry[j] ?? 0)) {
          continue;
        }
        while (latest.calendarFailCount.length <= i) { latest.calendarFailCount.push(0); }
        while (latest.calendarNextRetry.length <= i) { latest.calendarNextRetry.push(0); }
        latest.calendarFailCount[i] = acc.calendarFailCount[j] ?? 0;
        latest.calendarNextRetry[i] = acc.calendarNextRetry[j] ?? 0;
        changed = true;
      }
      return changed;
    });
  }

  private static async syncAccountInner(context: common.Context, acc: DavAccount, failedOnly: boolean = false): Promise<number> {
    const auth: string = DavClient.authHeader(acc.username, acc.password);
    SyncEngine.throwIfStopRequested(acc.id);
    const progress = new SyncProgress();
    progress.accId = acc.id;
    const selected: number[] = [];
    for (let i = 0; i < acc.calendarHrefs.length; i++) {
      if (!failedOnly || acc.calendarFailCount[i] > 0 || acc.calendarNextRetry[i] > 0) { selected.push(i); }
    }
    if (selected.length === 0) { return 0; }
    progress.bookCount = selected.length;
    SyncEngine.emitProgress(progress);
    // 0) 刷新服务器端日历本颜色与写权限（30 分钟节流，避免后台/卡片同步重复耗时）
    const lastColorAt: number = SyncEngine.colorRefreshAt.get(acc.id) ?? 0;
    const needColorRefresh: boolean = (Date.now() - lastColorAt >= SyncEngine.COLOR_REFRESH_INTERVAL_MS)
      || acc.calendarColors.length < acc.calendarHrefs.length
      || acc.calendarWritable.length < acc.calendarHrefs.length;
    const colorChanged: boolean = needColorRefresh
      ? await SyncEngine.refreshCalendarColors(acc, auth)
      : false;
    if (needColorRefresh) {
      SyncEngine.colorRefreshAt.set(acc.id, Date.now());
    }
    if (colorChanged) {
      try {
        await SyncEngine.saveMetadata(context, acc, true);
      } catch (err) {
        const e = err as BusinessError;
        LogUtil.write(`颜色/权限落盘失败(不影响同步): ${e.message}`);
      }
    }
    // 1) 推送该账号日历本下的本地修改
    SyncEngine.throwIfStopRequested(acc.id);
    await SyncEngine.pushDirtyForAccount(context, acc, auth, selected);
    // 2) 先取 etag，再批量校验变更资源，无法校验的内容通过 GET 补拉。
    //    原因：群晖等服务器的 REPORT calendar-data 会剥离 VALARM（提醒丢失），
    //    而 GET 返回完整 ICS；etag 未变的资源直接复用本地完整数据，几乎零开销。
    //    首次升级后执行一次全量重拉，修复旧模式落库的残缺数据（如 reminder=0）。
    const fullRefetch: boolean = await AppSettings.isFullRefetchPending(context);
    if (fullRefetch) {
      LogUtil.write('一次性全量重拉：忽略本地 etag/ctag，重新读取完整 ICS');
    }
    const ctagMap: Record<string, string> = await AppSettings.getCalendarCtags(context);
    let ctagChanged: boolean = false;
    let changed: number = 0;
    const deadIdxs: number[] = [];
    // 首次拉取可能没有可用 ctag。记录已完整写入的日历本，避免中断重启后反复下载。
    const initial = !failedOnly && (fullRefetch || !acc.lastSyncTime);
    const resumeKey = 'resume:' + acc.id;
    const completed: string[] = [];
    if (initial && ctagMap[resumeKey]) {
      try {
        const saved = JSON.parse(ctagMap[resumeKey]) as string[];
        if (Array.isArray(saved) && Number(saved[0]) > Date.now() && saved[1] === JSON.stringify(acc.calendarHrefs)) {
          completed.push(...saved.slice(2));
        }
      } catch (_) { /* 无效断点从头开始 */ }
    }
    for (let pos = 0; pos < selected.length; pos++) {
      const i = selected[pos];
      SyncEngine.throwIfStopRequested(acc.id);
      const href: string = acc.calendarHrefs[i];
      const calKey: string = `${acc.id}_${i}`;
      const thisComps: string = i < acc.calendarComps.length ? acc.calendarComps[i] : '';
      // 旧版的待办即使 ETag 未变，也可能丢失 VALARM。首次成功校对后才允许复用。
      const alarmKey: string = 'todoAlarm:' + calKey;
      const bookId: string = thisComps === 'event' ? '' : SystemCalendarMirror.bookIdOf(acc.id, href, calKey);
      const alarmsChecked: boolean = ctagMap[alarmKey] === bookId;
      const calName: string = i < acc.calendarNames.length ? acc.calendarNames[i] : `日历本${i}`;
      progress.bookIndex = i;
      progress.bookName = calName;
      progress.bookFetchedResources = 0;
      progress.bookTotalResources = 0;
      progress.bookSkipped = false;
      progress.phase = 'book';
      SyncEngine.emitProgress(progress);
      SyncEngine.throwIfStopRequested(acc.id);
      const nextRetry: number = i < acc.calendarNextRetry.length ? acc.calendarNextRetry[i] : 0;
      if (failedOnly) {
        acc.calendarNextRetry[i] = 0;
        ctagMap[calKey] = '';
        ctagChanged = true;
      }
      if (initial && completed.includes(href) && !(acc.calendarFailCount[i] > 0)) {
        progress.bookSkipped = true;
        progress.skippedBooks++;
        progress.completedBooks = pos + 1;
        progress.phase = 'book-skipped';
        SyncEngine.emitProgress(progress);
        continue;
      }
      if (!failedOnly && nextRetry > Date.now()) {
        const waitSec: number = Math.ceil((nextRetry - Date.now()) / 1000);
        LogUtil.write(`日历本[${i}]「${calName}」处于退避期（还需等 ${waitSec} 秒），本轮跳过`);
        progress.bookSkipped = true;
        progress.skippedBooks++;
        progress.completedBooks = pos + 1;
        progress.phase = 'book-skipped';
        SyncEngine.emitProgress(progress);
        continue;
      }
      LogUtil.write(`日历本[${i}]「${calName}」开始同步：${href}`);
      const t1: number = Date.now();
      let eventTransientFailure: boolean = false;
      let throttledBook = false;
      // 集合级 ctag 增量探测：非全量重拉且 ctag 未变化时直接跳过整本 REPORT
      let latestCtag: string = '';
      if (!fullRefetch && !failedOnly) {
        try {
          latestCtag = await DavClient.propfindCtag(href, auth);
          if ((thisComps === 'event' || alarmsChecked) && !(acc.calendarFailCount[i] > 0) &&
            latestCtag !== '' && ctagMap[calKey] === latestCtag) {
            LogUtil.write(`日历本[${i}]「${calName}」ctag 未变(${latestCtag})，跳过 REPORT`);
            SyncEngine.clearBackoff(acc, i);
            progress.bookSkipped = true;
            progress.skippedBooks++;
            progress.completedBooks = pos + 1;
            progress.phase = 'book-skipped';
            SyncEngine.emitProgress(progress);
            continue;
          }
        } catch (ctagErr) {
          if (ctagErr instanceof DavHttpError && (ctagErr as DavHttpError).status === 404) {
            LogUtil.write(`日历本[${i}]「${calName}」在服务器上已不存在(404)，本轮跳过，收尾时自动从账号移除`);
            deadIdxs.push(i);
            progress.bookSkipped = true;
            progress.skippedBooks++;
            progress.completedBooks = pos + 1;
            progress.phase = 'book-skipped';
            SyncEngine.emitProgress(progress);
            continue;
          }
          if (ctagErr instanceof DavHttpError && ((ctagErr as DavHttpError).status === 401 || (ctagErr as DavHttpError).status === 403)) {
            throw ctagErr as Error;
          }
          // 其它情况静默回退常规 REPORT
        }
      }
      // ⭐ 纯待办本（COMP_SET 只有 VTODO）不跑 event 通道。
      //    实测群晖：对纯待办本做 event 的 REPORT 会返回文件列表，
      //    里面其实是 VTODO 文件，被 parseEvents 解析成 0 条日程却仍落库
      //    → 本地库出现 kind='event' 记录，而所在本是待办本。
      //    后果：这条"假日程"在待办列表看不到（列表只查 kind='todo'），
      //    但点它编辑会走日程通道，报"需要联网 + 日历本需可写"。
      if (thisComps === 'todo') {
        LogUtil.write(`日历本[${i}]「${calName}」是纯待办本(COMP_SET=todo)，跳过 event 通道`);
      } else {
      let items: RemoteItem[] = [];
      try {
        items = await DavClient.reportEtags(href, auth);
      } catch (err) {
        if (err instanceof DavHttpError && (err as DavHttpError).status === 404) {
          LogUtil.write(`日历本[${i}]「${calName}」在服务器上已不存在(404)，本轮跳过，收尾时自动从账号移除`);
          deadIdxs.push(i);
          progress.bookSkipped = true;
          progress.skippedBooks++;
          progress.completedBooks = pos + 1;
          progress.phase = 'book-skipped';
          SyncEngine.emitProgress(progress);
          continue;
        }
        // ⭐ #92 5xx（含 500）不再连坐：只跳过这一个本，其他本继续同步。
        //    场景：日历本地址变更 / 服务器临时故障 → 对该本请求返回 500。
        //    旧行为是 throw，导致整个账号同步失败，正常的本也白跑一轮。
        if (err instanceof DavHttpError && ((err as DavHttpError).status >= 500
          || (err as DavHttpError).status === 429)) {
          const st: number = (err as DavHttpError).status;
          const fails: number = SyncEngine.bumpFailCount(acc, i);
          const waitMs: number = SyncEngine.backoffMs(fails);
          SyncEngine.setNextRetry(acc, i, Date.now() + waitMs);
          LogUtil.write(`日历本[${i}]「${calName}」服务器异常 ${st}（连续第 ${fails} 次），`
            + `本轮跳过，${Math.round(waitMs / 60000)} 分钟后再试`);
          progress.bookSkipped = true;
          progress.skippedBooks++;
          progress.completedBooks = pos + 1;
          progress.phase = 'book-skipped';
          SyncEngine.emitProgress(progress);
          try {
            await SyncEngine.saveMetadata(context, acc, false);
          } catch (_err) {
            // 退避状态落盘失败时下一轮仍会重新探测。
          }
          continue;
        }
        throw err as Error;
      }
      LogUtil.write(`日历本[${i}]「${calName}」REPORT 返回 ${items.length} 个资源`);
      progress.bookTotalResources = items.length;
      progress.totalResources = items.length;
      SyncEngine.emitProgress(progress);
      // 现有行按 uid 分组（同一资源的覆盖实例共享 uid 与 etag）
      const existingRows: LocalEvent[] = await EventDb.queryByCalKey(context, calKey, 'event');
      const byUid: Map<string, LocalEvent[]> = new Map();
      // ⭐ 再按 **etag** 分组，给下面"要不要 GET 这个资源"做兜底（见 §复用判定 注释）
      const byEtag: Map<string, LocalEvent[]> = new Map();
      for (const row of existingRows) {
        SyncEngine.groupPush(byUid, row.uid, row);
        if (row.etag !== '') {
          SyncEngine.groupPush(byEtag, row.etag, row);
        }
      }
      const originMatch = /https?:\/\/[^/]+/i.exec(href);
      const origin: string = originMatch !== null ? originMatch[0] : '';
      const remote: RemoteEvent[] = [];
      let fetched: number = 0;
      let parseFail: number = 0;
      const needFetch: RemoteItem[] = [];
      let hitUid: number = 0;    // 按"资源名 = uid"命中
      let hitEtag: number = 0;   // 按 etag 内容哈希兜底命中
      for (const it of items) {
        const resUid: string = SyncEngine.resUidFromHref(it.href);
        let group: LocalEvent[] | undefined = byUid.get(resUid);
        if (group !== undefined) {
          hitUid++;
        } else if (it.etag !== '') {
          // ⭐ 复用判定（2026-10-15 修复）：**服务器不保证"资源文件名 = ICS 里的 UID"**。
          //   家书 CalDav.php:253 用 preg_replace('/[^A-Za-z0-9._-]/', '_', $uid) 生成文件名：
          //   UID `movie-188@familybook` 的资源叫 `movie-188_familybook.ics`。
          //   旧版只按资源名去 `byUid` 查 → 永远查不到 → 该资源**每轮都被判成"变了"**，
          //   于是每次都全量 GET（实测 2184 个资源 → 单次同步 200~300 秒：卡片后台同步
          //   那 9 秒窗口连一个日历本都跑不完）。
          //   etag 是**内容哈希**（服务端由正文 md5 得出）：相等即内容一致，
          //   与"资源叫什么名字"无关 —— 用它兜底既安全又与服务器实现解耦。
          group = byEtag.get(it.etag);
          if (group !== undefined) {
            hitEtag++;
          }
        }
        if (!fullRefetch && it.etag !== '' && group !== undefined && group.length > 0 && !group[0].dirty
          && group[0].etag === it.etag) {
          // etag 未变：直接用本地行还原远端数据（含 reminder 等完整字段）
          const rp: string = it.href.substring(it.href.lastIndexOf('/') + 1);
          for (const row of group) {
            remote.push(SyncEngine.rowToRemote(row, it.etag, rp));
          }
          continue;
        }
        needFetch.push(it);
      }
      LogUtil.write(`日历本[${i}]「${calName}」复用判定：uid 命中 ${hitUid}、etag 兜底命中 ${hitEtag}、需补拉 ${needFetch.length}（共 ${items.length}）`);
      // 能力完整的服务器可直接复用 REPORT 返回的 ICS，其他服务器由 DavClient
      // 自动回退到逐资源 GET，避免批量响应缺少 VALARM/RECURRENCE 数据。
      let throttled = false;
      if (needFetch.length > 0) {
        try {
          await DavClient.fillVerifiedBatch(href, auth, needFetch,
            (): boolean => SyncEngine.isStopRequested(acc.id),
            (verified: number): void => {
              progress.bookFetchedResources = items.length - needFetch.length + verified;
              SyncEngine.emitProgress(progress);
            });
        } catch (err) {
          if (!(err instanceof DavHttpError) || (err.status !== 429 && err.status !== 503)) { throw err as Error; }
          throttled = true;
          parseFail++;
        }
      }
      // 并发 GET 补拉，连续失败的日历本降低并发，避免服务器限流。
      const failCount: number = i < acc.calendarFailCount.length ? acc.calendarFailCount[i] : 0;
      const reused = items.length - needFetch.length;
      progress.bookFetchedResources = Math.max(progress.bookFetchedResources, reused);
      let batchSize: number = Math.max(4, 8 - failCount * 2);
      for (let b: number = 0; !throttled && b < needFetch.length; ) {
        SyncEngine.throwIfStopRequested(acc.id);
        const batch: RemoteItem[] = needFetch.slice(b, b + batchSize);
        b += batch.length;
        const started = Date.now();
        const results: RemoteEvent[][] = await Promise.all(batch.map(async (it: RemoteItem): Promise<RemoteEvent[]> => {
          const url: string = it.href.startsWith('http') ? it.href : origin + it.href;
          try {
            const raw: string = it.ics !== '' ? it.ics : await DavClient.getRawStrict(url, auth);
            if (!raw.startsWith('BEGIN:VCALENDAR')) {
              return [];
            }
            const resUid: string = SyncEngine.resUidFromHref(it.href);
            // ⭐ REMOTE_PATH 服务器真实资源文件名（href 末段，已含 URL 编码）。
            //    绝不能用 `encodeURIComponent(uid) + '.ics'` 去猜：
            //    家书 CalDav.php 用 preg_replace('/[^A-Za-z0-9._-]/','_',uid) 生成文件名，
            //    UID `movie-188@familybook` 的真实资源是 `movie-188_familybook.ics`。
            //    猜错 ⇒ DELETE/PUT 打到不存在的路径 ⇒ 404，服务器上删不掉、或写出重复资源。
            const fileName: string = DavClient.fileNameFromHref(it.href);
            if (!raw.trimEnd().endsWith('END:VCALENDAR')) { return []; }
            const parsed: RemoteEvent[] = IcsUtil.parse(raw);
            const out: RemoteEvent[] = [];
            for (const r of parsed) {
              if (r.uid === 'syncprobe') {
                continue; // 写权限探测资源（万一删除失败），不入库展示
              }
              if (r.uid === '') {
                r.uid = resUid;
              }
              r.remotePath = fileName;
              r.etag = it.etag;
              out.push(r);
            }
            if (parsed.length > 0 && out.length === 0) { return parsed; }
            return out;
          } catch (err) {
            if (err instanceof DavHttpError && (err.status === 429 || err.status === 503)) { throttled = true; }
            return [];
          }
        }));
        for (const arr of results) {
          if (arr.length === 0) {
            parseFail++;
          } else {
            fetched++;
            for (const r of arr) {
              if (r.uid !== 'syncprobe') { remote.push(r); }
            }
          }
        }
        const elapsed = Date.now() - started;
        if (elapsed > 2500) { batchSize = Math.max(2, Math.floor(batchSize / 2)); }
        else if (elapsed < 800) { batchSize = Math.min(12, batchSize + 2); }
        progress.fetchedResources += batch.length;
        progress.totalResources = items.length;
        progress.bookFetchedResources = Math.max(progress.bookFetchedResources, reused + b);
        progress.bookTotalResources = items.length;
        SyncEngine.emitProgress(progress);
        if (throttled || parseFail > 0) { break; }
      }
      SyncEngine.throwIfStopRequested(acc.id);
      if (parseFail > 0) {
        LogUtil.write(`日历本[${i}]「${calName}」有 ${parseFail} 个资源拉取/解析失败`);
        // 不能用不完整的 remote 集合覆盖本地，否则 GET 暂时失败会被误判成远端删除。
        const fails: number = SyncEngine.bumpFailCount(acc, i);
        SyncEngine.setNextRetry(acc, i, Date.now() + SyncEngine.backoffMs(fails));
        ctagMap[calKey] = '';
        ctagChanged = true;
        eventTransientFailure = true;
        throttledBook = throttled;
      } else {
        LogUtil.write(`日历本[${i}]「${calName}」补拉变更资源 ${fetched} 个，共 ${remote.length} 条日程，开始落库`);
        const stat: string = await EventDb.applyRemote(context, calKey, href, remote, false);
        LogUtil.write(`日历本[${i}]「${calName}」日程落库完成：${stat}，耗时 ${Math.round((Date.now() - t1) / 1000)} 秒`);
        changed += remote.length;
      }
      } // end else（非纯待办本才跑 event 通道）

      // 3) 拉取待办。临时失败时保留本地数据并使集合标记失效。
      SyncEngine.throwIfStopRequested(acc.id);
      let todoTransientFailure: boolean = false;
      // COMP_SET=event 的服务器明确声明没有 VTODO，避免每轮无意义的 REPORT。
      if (throttledBook) {
        todoTransientFailure = true;
      } else if (thisComps === 'event') {
        LogUtil.write(`日历本[${i}]「${calName}」为纯日程本，跳过待办 REPORT`);
      } else {
      try {
        const todoItems = await DavClient.reportTodos(href, auth);
        const remoteTodos: RemoteEvent[] = [];
        const cached: Map<string, LocalEvent> = new Map<string, LocalEvent>();
        if (alarmsChecked && !fullRefetch && todoItems.length > 0) {
          for (const row of await EventDb.queryByCalKey(context, calKey, 'todo')) {
            if (!row.dirty && !row.deleted && row.href === href && row.etag !== '') {
              cached.set(row.uid, row);
            }
          }
        }
        for (const it of todoItems) {
          SyncEngine.throwIfStopRequested(acc.id);
          const fileName: string = DavClient.fileNameFromHref(it.href);
          const parsedTodos: RemoteEvent[] = await SyncEngine.readTodoResource(href, auth, it, cached);
          if (parsedTodos.length === 0 && it.ics.toUpperCase().includes('BEGIN:VTODO')) {
            throw new Error('待办内容不完整，稍后重试');
          }
          for (const t of parsedTodos) {
            if (t.uid === 'syncprobe' || t.uid === 'syncprobe-todo') {
              continue;
            }
            if (t.uid === '') {
              t.uid = SyncEngine.uidFromHref(it.href);
            }
            t.remotePath = fileName;
            t.etag = it.etag;
            remoteTodos.push(t);
          }
        }
        SyncEngine.throwIfStopRequested(acc.id);
        const tstat: string = await EventDb.applyRemote(context, calKey, href, remoteTodos, true);
        if (!alarmsChecked) {
          ctagMap[alarmKey] = bookId;
          ctagChanged = true;
        }
        LogUtil.write(`日历本[${i}]「${calName}」待办：REPORT ${todoItems.length} 个资源，解析 ${remoteTodos.length} 条，${tstat}`);
      } catch (err) {
        if (err instanceof SyncStoppedError) { throw err; }
        // ⭐ #92 待办通道的 5xx 也要记退避。
        //    原注释「待办失败不影响日程同步」针对的是 403（服务器不支持 VTODO），
        //    那是能力问题；5xx 是服务器真故障，必须一并退避，否则本坏了还每轮打服务器。
        const httpStatus: number = err instanceof DavHttpError
          ? (err as DavHttpError).status : 0;
        if (httpStatus === 401) {
          throw err as Error;
        }
        const unsupported = ((thisComps !== 'todo' && thisComps !== 'both') &&
          (httpStatus === 403 || httpStatus === 405 || httpStatus === 501));
        const isTransient = !unsupported;
        if (unsupported && !alarmsChecked) {
          ctagMap[alarmKey] = bookId;
          ctagChanged = true;
        }
        if (isTransient) {
          const st: number = httpStatus;
          const fails: number = SyncEngine.bumpFailCount(acc, i);
          const waitMs: number = SyncEngine.backoffMs(fails);
          SyncEngine.setNextRetry(acc, i, Date.now() + waitMs);
          todoTransientFailure = true;
          // 让已有 ctag 失效。否则下一轮可能把本次失败误判成“无变化”。
          ctagMap[calKey] = '';
          ctagChanged = true;
          LogUtil.write(`日历本[${i}]「${calName}」待办通道服务器异常 ${st}（连续第 ${fails} 次），`
            + `${Math.round(waitMs / 60000)} 分钟后再试`);
        } else {
          const te = err as BusinessError;
          LogUtil.write(`日历本[${i}]「${calName}」拉取待办失败(忽略)：${te.message}`);
        }
      }
      }
      // ⭐ #92 该本本轮走完了（两通道都没抛出可退避的错误）→ 视为恢复，清空退避记录。
      //    注意：上面若因 5xx 记了退避，这里的 clear 会把刚记的清掉 ——
      //    所以只在"本轮没有新的失败记录"时才清。
      if (!eventTransientFailure && !todoTransientFailure
        && !(i < acc.calendarNextRetry.length && acc.calendarNextRetry[i] > Date.now())) {
        SyncEngine.clearBackoff(acc, i);
        if (ctagMap[calKey] !== latestCtag) {
          ctagMap[calKey] = latestCtag;
          ctagChanged = true;
        }
      }
      progress.completedBooks = pos + 1;
      progress.phase = (eventTransientFailure || todoTransientFailure) ? 'book-retry' : 'book-complete';
      SyncEngine.emitProgress(progress);
      // 每本完成即持久化 ctag 与退避状态。进程中断后已完成的本可直接跳过，
      // 当前本因 ctag 未落盘会重新校验，避免把半本数据当成完整快照。
      if (initial && progress.phase === 'book-complete') {
        completed.push(href);
        ctagMap[resumeKey] = JSON.stringify([(Date.now() + 86400000).toString(), JSON.stringify(acc.calendarHrefs), ...completed]);
        ctagChanged = true;
      }
      if (ctagChanged) {
        await AppSettings.setCalendarCtags(context, ctagMap);
        ctagChanged = false;
      }
      try {
        await SyncEngine.saveMetadata(context, acc, false);
      } catch (_err) {
        // 检查点落盘失败不影响当前同步，下一轮会重新校验该本。
      }
    }
    SyncEngine.throwIfStopRequested(acc.id);
    if (!failedOnly && ctagMap[resumeKey]) {
      ctagMap[resumeKey] = '';
      ctagChanged = true;
    }
    if (ctagChanged) {
      await AppSettings.setCalendarCtags(context, ctagMap);
    }
    // 持久化单本 5xx 退避状态（避免重启/手动中断后退避计数丢失）
    try {
      await SyncEngine.saveMetadata(context, acc, false);
    } catch (_err) {
      // 忽略退避落盘失败
    }
    // 收尾：把本轮发现的"服务器上已删除"的日历本从账号移除并清理本地数据。
    // 放在循环后（而非循环中）是因为移除会让后续序号前移，循环中途改数组会打乱 calKey。
    if (deadIdxs.length > 0) {
      await SyncEngine.removeDeadBooks(context, acc, deadIdxs);
    }
    progress.phase = 'complete';
    SyncEngine.emitProgress(progress);
    return changed;
  }

  // ---------- #92 单本失败退避 ----------

  /** 该本连续失败次数 +1，返回新值（数组长度不足时先补齐到 hrefs 长度） */
  static bumpFailCount(acc: DavAccount, idx: number): number {
    while (acc.calendarFailCount.length < acc.calendarHrefs.length) {
      acc.calendarFailCount.push(0);
    }
    const cur: number = idx < acc.calendarFailCount.length ? acc.calendarFailCount[idx] : 0;
    const next: number = cur + 1;
    if (idx < acc.calendarFailCount.length) {
      acc.calendarFailCount[idx] = next;
    }
    return next;
  }

  /** 记录该本下次可重试的时间戳 */
  static setNextRetry(acc: DavAccount, idx: number, atMs: number): void {
    while (acc.calendarNextRetry.length < acc.calendarHrefs.length) {
      acc.calendarNextRetry.push(0);
    }
    if (idx < acc.calendarNextRetry.length) {
      acc.calendarNextRetry[idx] = atMs;
    }
  }

  /**
   * 递增退避阶梯：第 1 次 1 分钟，第 2 次 5 分钟，第 3 次 10 分钟，第 4 次起 30 分钟封顶。
   *
   * 为什么不固定 10 分钟而从 1 分钟起步：
   * 短暂抖动（网络瞬断、服务器重启）1 分钟就能恢复，
   * 一上来等 10 分钟会让用户觉得"怎么一直不同步"。
   * 而真坏了的本（地址变更）会很快升到 30 分钟，不会持续打服务器。
   */
  static backoffMs(fails: number): number {
    if (fails <= 1) {
      return 60 * 1000;
    }
    if (fails === 2) {
      return 5 * 60 * 1000;
    }
    if (fails === 3) {
      return 10 * 60 * 1000;
    }
    return 30 * 60 * 1000;
  }

  /** 该本同步成功 → 清空失败次数与重试时间，恢复正常节奏 */
  static clearBackoff(acc: DavAccount, idx: number): void {
    if (idx < acc.calendarFailCount.length && acc.calendarFailCount[idx] !== 0) {
      acc.calendarFailCount[idx] = 0;
    }
    if (idx < acc.calendarNextRetry.length && acc.calendarNextRetry[idx] !== 0) {
      acc.calendarNextRetry[idx] = 0;
    }
  }

  /**
   * 从账号移除「服务器上已不存在（404）」的日历本：收窄配置、迁移序号、清理本地数据并持久化。
   * 只要有至少一个日历本保留就自动移除；若全部失效则不动配置（避免把账号清空），
   * 抛错交给上层提示用户去服务器/编辑账号处理。
   */
  private static async removeDeadBooks(context: common.Context, acc: DavAccount,
    deadIdxs: number[]): Promise<void> {
    if (deadIdxs.length >= acc.calendarHrefs.length) {
      throw new Error('该账号下所有日历本在服务器上均已不存在(404)，请检查服务器或重新编辑账号');
    }
    // 同步期间可能已经编辑或删除账号，旧序号不能用于清理新配置。
    await AccountStore.updateLatest(context, async (accounts: DavAccount[]): Promise<boolean> => {
      const latest = accounts.find((a: DavAccount): boolean =>
        a.id === acc.id && a.serverUrl === acc.serverUrl && a.username === acc.username);
      if (latest === undefined || latest.calendarHrefs.length !== acc.calendarHrefs.length ||
        !latest.calendarHrefs.every((href: string, i: number): boolean => href === acc.calendarHrefs[i])) {
        LogUtil.write('日历本选择已变化，推迟清理失效日历本');
        return false;
      }
      const deadSet = new Set<number>(deadIdxs);
      const pairs: Array<[string, string]> = [];
      const removed: string[] = [];
      const valid: string[] = [];
      for (let i = 0; i < latest.calendarHrefs.length; i++) {
        if (deadSet.has(i)) {
          removed.push(latest.calendarHrefs[i]);
          continue;
        }
        const nextKey = `${acc.id}_${valid.length}`;
        if (valid.length !== i) {
          pairs.push([`${acc.id}_${i}`, nextKey]);
        }
        valid.push(nextKey);
      }
      SyncEngine.throwIfStopRequested(acc.id);
      if (await EventDb.countDirtyByHrefs(context, acc.id, removed) > 0) {
        throw new Error('服务器日历本已失效，仍有未上传修改。已保留本地数据，请在账号设置中检查');
      }
      const tags = await AppSettings.getCalendarCtags(context);
      for (let i = 0; i < latest.calendarHrefs.length; i++) {
        tags[acc.id + '_' + i.toString()] = '';
      }
      tags['resume:' + acc.id] = '';
      await AppSettings.setCalendarCtags(context, tags);
      await EventDb.pruneByHrefs(context, acc.id, removed);
      if (pairs.length > 0) {
        await EventDb.remapCalKeys(context, pairs);
      }
      for (const index of deadIdxs.slice().sort((a: number, b: number): number => b - a)) {
        for (const target of [latest, acc]) {
          target.calendarHrefs.splice(index, 1);
          target.calendarNames.splice(index, 1);
          target.calendarColors.splice(index, 1);
          target.calendarWritable.splice(index, 1);
          target.calendarComps.splice(index, 1);
          target.calendarFailCount.splice(index, 1);
          target.calendarNextRetry.splice(index, 1);
          target.itemCount = target.calendarHrefs.length;
        }
      }
      await EventDb.pruneAccountEvents(context, acc.id, valid);
      return true;
    });
    // 5) 若被移除的日历本正是「系统日历 → CalDAV」的备份目标，当场判失效并关闭备份
    try {
      const backupCheck = await SystemCalendarMirror.checkBackupTarget(context);
      if (backupCheck.closed) {
        LogUtil.write('备份目标日历本已在服务器上删除，备份功能已自动关闭');
      }
    } catch (err) {
      // 检查失败不影响主流程
    }
  }

  /**
   * 刷新服务器端日历本颜色：PROPFIND getcolor → 按集合路径匹配更新 acc.calendarColors
   * 失败静默（颜色不影响数据正确性）
   * ⭐ 返回**是否有实际变化**（颜色或写权限）——调用方据此落盘。
   *   （0.0.9 修复：此前变化只留在内存、从不 saveAll ⇒ 镜像 listBooks 从磁盘读到的
   *    永远是旧颜色 ⇒ setConfig 旧色 ⇒ 系统日历颜色永远不跟服务器变；
   *    而账号设置页是当场 PROPFIND 的，所以"页面上是新色、系统日历是旧色"。）
   */
  static async refreshCalendarColors(acc: DavAccount, auth: string): Promise<boolean> {
    let changed: boolean = false;
    let entries: DavColorEntry[] = [];
    try {
      entries = await DavClient.propfindColors(acc.serverUrl, auth);
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`PROPFIND 颜色/权限失败(继续探测写权限): ${e.message}`);
    }
    for (let i = 0; i < acc.calendarHrefs.length; i++) {
      const target: string = acc.calendarHrefs[i];
      // 用规范化后的路径比对：兼容「绝对 URL vs 纯路径」「URL 编码差异」「尾斜杠有无」，
      // 否则新加入的日历本匹配不上 → 服务器颜色取不回来，界面只能退回调色板色（表现为"颜色不对"）
      const targetNorm: string = DavClient.normalizeHref(target);
      const found = entries.find((e: DavColorEntry): boolean =>
        DavClient.normalizeHref(e.href) === targetNorm);
      if (found !== undefined && found.color !== '') {
        while (acc.calendarColors.length <= i) {
          acc.calendarColors.push('');
          changed = true; // 长度补齐也视作变化（旧账号可能还没这一位）
        }
        if (acc.calendarColors[i] !== found.color) {
          LogUtil.write(`日历本[${i}] 颜色更新：${acc.calendarColors[i] === '' ? '(空)' : acc.calendarColors[i]} → ${found.color}`);
          changed = true;
        }
        acc.calendarColors[i] = found.color;
      } else if (found === undefined) {
        // 匹配失败不改动已有颜色（保留上次取到的值），但记录便于排查
        LogUtil.write(`日历本[${i}] 颜色未匹配：${target}（PROPFIND 返回 ${entries.length} 个集合）`);
      }
      // 回写各日历本写权限（'1'=可写 '0'=只读）
      while (acc.calendarWritable.length <= i) {
        acc.calendarWritable.push('1');
      }
      const calName: string = i < acc.calendarNames.length ? acc.calendarNames[i] : `日历本${i}`;
      let writable: string;
      if (found !== undefined && found.privilegeKnown) {
        // 服务器声明了权限：直接采用
        writable = found.writable ? '1' : '0';
        LogUtil.write(`日历本[${i}]「${calName}」写权限(privilege)：${found.writable ? '可写' : '只读'}`);
      } else {
        // 服务器未声明权限（如部分 Synology 配置）或 PROPFIND 未匹配到该本：真实写探测
        const w: boolean = await DavClient.probeWritable(target, auth);
        writable = w ? '1' : '0';
        LogUtil.write(`日历本[${i}]「${calName}」写权限(探测)：${w ? '可写' : '只读'}`);
      }
      if (acc.calendarWritable[i] !== writable) {
        changed = true;
      }
      acc.calendarWritable[i] = writable;
    }
    return changed;
  }

  /** Map<key, 行数组> 追加一行（没有该 key 就建数组） */
  private static groupPush(m: Map<string, LocalEvent[]>, key: string, row: LocalEvent): void {
    const arr: LocalEvent[] | undefined = m.get(key);
    if (arr === undefined) {
      m.set(key, [row]);
    } else {
      arr.push(row);
    }
  }

  /** 从资源 URL 提取 UID（解析失败时的兜底） */
  private static uidFromHref(href: string): string {
    const segs: string[] = href.split('/').filter((s: string): boolean => s !== '');
    if (segs.length === 0) {
      return String(Date.now());
    }
    const last: string = segs[segs.length - 1];
    return last.endsWith('.ics') ? last.substring(0, last.length - 4) : last;
  }

  /** 从资源 URL 提取 UID（URL 解码后，用于与 DB 中 parse 出的真实 uid 匹配） */
  private static resUidFromHref(href: string): string {    const segs: string[] = href.split('/').filter((s: string): boolean => s !== '');
    if (segs.length === 0) {
      return String(Date.now());
    }
    let last: string = segs[segs.length - 1];
    if (last.endsWith('.ics')) {
      last = last.substring(0, last.length - 4);
    }
    try {
      last = decodeURIComponent(last);
    } catch (err) {
      // 解码失败保持原样
    }
    return last;
  }

  /** 部分服务器的 REPORT 不含 VALARM，不能把缺失字段当作用户取消提醒。 */
  private static async readTodoResource(href: string, auth: string, item: RemoteItem,
    cached: Map<string, LocalEvent>): Promise<RemoteEvent[]> {
    const rows: RemoteEvent[] = IcsUtil.parseTodos(item.ics);
    if (rows.length === 0 || rows.every((r: RemoteEvent): boolean => r.reminders.length > 0)) {
      return rows;
    }
    const file: string = DavClient.fileNameFromHref(item.href);
    const old: LocalEvent | undefined = rows.length === 1 ? cached.get(rows[0].uid) : undefined;
    if (old !== undefined && old.remotePath === file && old.etag === item.etag) {
      rows[0].reminder = old.reminder;
      rows[0].reminders = old.reminders.slice();
      return rows;
    }
    if (file === '' || file === '.' || file === '..' || file.includes('#')) {
      throw new Error('待办资源路径无效');
    }
    // 使用已配置的集合地址，不向 REPORT 内提供的其他主机发送授权信息。
    const raw = await DavClient.getRawStrict((href.endsWith('/') ? href : href + '/') + file, auth);
    const complete = IcsUtil.parseTodos(raw);
    if (complete.length !== rows.length || !rows.every((r: RemoteEvent): boolean =>
      complete.some((c: RemoteEvent): boolean => c.uid === r.uid))) {
      throw new Error('待办原文与列表不一致，待下一轮同步');
    }
    return complete;
  }

  /** 本地行 → 远端事件（etag 未变的资源复用本地完整数据，含 reminder） */
  /**
   * ⭐ REMOTE_PATH 第三个参数是当前 REPORT 返回的真实资源文件名（href 末段）。
   *
   * 为什么必须从外面传进来：本地行的 remotePath 可能是历史数据用 uid 猜出来的，
   * 也可能是空的（本地新建后还没同步成功）。而 REPORT 的 href 反映的是
   * **此刻服务器上的真实文件名**，比本地任何值都可靠。
   */
  private static rowToRemote(e: LocalEvent, etag: string, remotePath: string): RemoteEvent {
    const r = new RemoteEvent();
    r.uid = e.uid;
    r.remotePath = e.remotePath;
    r.etag = etag;
    r.remotePath = remotePath !== '' ? remotePath : e.remotePath;
    r.title = e.title;
    r.description = e.description;
    r.location = e.location;
    r.startTime = e.startTime;
    r.endTime = e.endTime;
    r.isAllDay = e.isAllDay;
    r.recurring = e.recurring;
    r.completed = e.completed;
    r.rrule = e.rrule;
    r.exdate = e.exdate;
    r.recurrenceId = e.recurrenceId;
    r.reminder = e.reminder;
    r.reminders = e.reminders.slice();
    return r;
  }

  /**
   * 推送指定账号日历本下的待同步事件（新建/修改 → PUT；删除 → DELETE）
   */
  static async pushDirtyForAccount(context: common.Context, acc: DavAccount, auth: string, selected?: number[]): Promise<void> {
    const dirty: LocalEvent[] = await EventDb.getDirty(context);
    const normHrefs: string[] = acc.calendarHrefs.map((h: string): string => DavClient.normalizeHref(h));
    const mine: LocalEvent[] = dirty.filter((e: LocalEvent): boolean =>
      e.calKey.startsWith(acc.id + '_') && normHrefs.includes(DavClient.normalizeHref(e.href)));
    LogUtil.write(`推送本地修改：全部待推送 ${dirty.length} 条，属于账号 id=${acc.id} 的 ${mine.length} 条`);
    // ⭐ 同一个重复系列（uid + 日历本）在一次推送里只处理一次：整份 .ics（主事件 + 各覆盖实例）
    //    一起重建后推送，避免"先 PUT 覆盖实例、后 PUT 主事件"互相覆盖。
    const pushedSeries: Set<string> = new Set<string>();
    const originMatch = /https?:\/\/[^/]+/i.exec(acc.serverUrl);
    const origin: string = originMatch !== null ? originMatch[0] : '';
    for (const e of mine) {
      // 只读日历本：推送必然 403，跳过并保留 dirty（权限恢复后可再推）
      const bookIdx: number = normHrefs.indexOf(DavClient.normalizeHref(e.href));
      SyncEngine.throwIfStopRequested(acc.id);
      if (selected !== undefined && !selected.includes(bookIdx)) { continue; }
      if (bookIdx >= 0 && acc.calendarWritable.length > bookIdx
        && acc.calendarWritable[bookIdx] === '0') {
        LogUtil.write(`推送跳过只读日历本事件（标题已脱敏）uid=${e.uid}`);
        continue;
      }
      if (e.kind === 'todo') {
        let url: string;
        if (e.remotePath.startsWith('http://') || e.remotePath.startsWith('https://')) {
          url = e.remotePath;
        } else if (e.remotePath.startsWith('/')) {
          url = origin + e.remotePath;
        } else {
          url = e.href.endsWith('/') ? e.href + e.remotePath : (e.href + '/' + e.remotePath);
        }
        if (e.deleted) {
          try {
            await DavClient.deleteRemote(url, auth);
            await EventDb.purge(context, e.id);
            LogUtil.write('已从服务器删除待办: uid=' + e.uid);
          } catch (err) {
            const st: number = err instanceof DavHttpError ? (err as DavHttpError).status : 0;
            if (st === 404 || st === 410) {
              await EventDb.purge(context, e.id);
              LogUtil.write(`待办在服务端已不存在(${st})，直接清理本地记录: uid=${e.uid}`);
            } else {
              LogUtil.write('删除待办失败: ' + (err as Error).message);
            }
          }
        } else {
          const ics: string = IcsUtil.buildTodoFromLocal(e);
          try {
            const etag: string = await DavClient.putEvent(url, auth, ics);
            await EventDb.clearDirty(context, e.id, etag);
            LogUtil.write('待办状态已推送至服务器: uid=' + e.uid + ' completed=' + e.completed);
          } catch (err) {
            LogUtil.write('推送待办失败: ' + (err as Error).message);
          }
        }
        continue;
      }
      // ⭐ 重复系列（含覆盖实例）：按 uid 取全系列行，重建整份 .ics 后一次性 PUT。
      //    旧版对"覆盖实例"直接跳过（不推送），导致 App 里的单次改期/删除无法上传到服务器；
      //    现在支持标准写法（同资源内多 VEVENT + RECURRENCE-ID）。
      const seriesKey: string = `${e.calKey}|${e.uid}`;
      if ((e.recurring || e.rrule !== '') && !pushedSeries.has(seriesKey)) {
        pushedSeries.add(seriesKey);
        await SyncEngine.pushSeries(context, acc, auth, e);
        continue;
      }
      if ((e.recurring || e.rrule !== '') && pushedSeries.has(seriesKey)) {
        continue; // 该系列已在上面整体推送过
      }
      let url: string = e.href.endsWith('/') ? e.href + e.remotePath : `${e.href}/${e.remotePath}`;
      if (!url.startsWith('http') && origin !== '') {
        url = origin + url;
      }
      try {
        if (e.deleted) {
          // ⭐ DELETE_404_PURGE 单条路径：deleteRemote 内部已把 404 视作成功，
          //    这里再显式兜一层 410（Gone），并保证无论哪种"远端已无"都清本地。
          let gone: boolean = false;
          try {
            await DavClient.deleteRemote(url, auth);
            gone = true;
          } catch (delErr) {
            if (delErr instanceof DavHttpError) {
              const st: number = (delErr as DavHttpError).status;
              if (st === 401) {
                throw delErr as Error;
              }
              if (st === 404 || st === 410) {
                gone = true;
                LogUtil.write(`单条资源在服务器上已不存在(${st})，直接清理本地：uid=${e.uid}`);
              }
            }
            if (!gone) {
              throw delErr as Error;
            }
          }
          await EventDb.purge(context, e.id);
          LogUtil.write(`推送删除（标题已脱敏）uid=${e.uid} → ${url}`);
        } else {
          const ics: string = IcsUtil.build(e);
          const etag: string = await DavClient.putEvent(url, auth, ics);
          await EventDb.clearDirty(context, e.id, etag);
          LogUtil.write(`推送保存（标题已脱敏）uid=${e.uid} → ${url}（${ics.length} 字节，提醒=${e.reminders.map((n: number): string => String(n)).join('/')}分钟，VALARM=${ics.toUpperCase().includes('BEGIN:VALARM') ? '有' : '无'}）`);
        }
      } catch (err) {
        // 单条推送失败不再中断整个账号（旧行为：一条 404 就让整个账号同步失败）。
        // 401（凭据失效）例外：后续每条也必然失败，直接抛出让上层提示。
        if (err instanceof DavHttpError && (err as DavHttpError).status === 401) {
          throw err as Error;
        }
        const pe = err as Error;
        LogUtil.write(`推送单条失败(跳过，保留待推送)：uid=${e.uid} → ${pe.message}`);
      }
    }
  }

  /**
   * ⭐ 推送一个"重复系列"：取该 uid 下的主事件与全部覆盖实例，合成整份 .ics 后 PUT。
   *
   * - 主事件行若被标记删除（deleted）→ 视为"整个系列删除"，DELETE 整个资源并清掉本地该 uid 全部行。
   * - 否则重建（主事件可能带上了 EXDATE / 被截断的 UNTIL，覆盖实例带 RECURRENCE-ID），
   *   一次性 PUT 覆盖服务器上的同一资源；成功后清掉本系列全部行的 dirty。
   */
  private static async pushSeries(context: common.Context, acc: DavAccount, auth: string,
    trigger: LocalEvent): Promise<void> {
    const calKey: string = trigger.calKey;
    const uid: string = trigger.uid;
    // ⭐ 查询该 UID 下的所有行（包括被标记删除的行，以便处理整系列删除）
    const rows: LocalEvent[] = await EventDb.queryByUid(context, calKey, uid, true);
    // 主事件：优先取带 RRULE 的行；退而取最早一行
    let master: LocalEvent | null = null;
    for (const r of rows) {
      if (r.rrule !== '') {
        master = r;
        break;
      }
    }
    if (master === null && rows.length > 0) {
      master = rows[0];
    }
    if (master === null) {
      return;
    }
    const href: string = master.href;
    const path: string = master.remotePath !== '' ? master.remotePath : encodeURIComponent(uid) + '.ics';
    const originMatch = /https?:\/\/[^/]+/i.exec(href.startsWith('http') ? href : acc.serverUrl);
    const origin: string = originMatch !== null ? originMatch[0] : '';
    let url: string = href.endsWith('/') ? href + path : `${href}/${path}`;
    if (!url.startsWith('http') && origin !== '') {
      url = origin + url;
    }
    // 整个系列被删除（主事件行 deleted 或触发者标记删除且无存活 master）→ DELETE 资源 + 清掉该 uid 全部本地行
    if (master.deleted || trigger.deleted) {
      // ⭐ DELETE_404_PURGE 404/410 = 服务器上本就没有这个资源。
      //    必须当成"删除成功"继续往下清本地，不能 return ——
      //    否则本地行永远留着，用户看到"删不掉的日程"，且每次同步都重复失败。
      //    典型诱因：remotePath 用 uid 猜错（服务器真实文件名不同）⇒ DELETE 打到不存在的路径。
      let remoteGone: boolean = false;
      try {
        await DavClient.deleteRemote(url, auth);
        remoteGone = true;
      } catch (err) {
        if (err instanceof DavHttpError) {
          const st: number = (err as DavHttpError).status;
          if (st === 401) {
            throw err as Error;
          }
          if (st === 404 || st === 410) {
            remoteGone = true;
            LogUtil.write(`重复系列资源在服务器上已不存在(${st})，直接清理本地：uid=${uid}`);
          }
        }
        if (!remoteGone) {
          LogUtil.write(`推送删除重复系列失败(保留待推送)：uid=${uid} → ${(err as Error).message}`);
          return;
        }
      }
      await EventDb.purgeByUid(context, calKey, uid);
      LogUtil.write(`推送删除重复系列（标题已脱敏）uid=${uid} → ${url}`);
      return;
    }
    const overrides: LocalEvent[] = [];
    for (const r of rows) {
      if (r.id !== master.id && r.rrule === '' && r.recurrenceId > 0 && !r.deleted) {
        overrides.push(r);
      }
    }
    overrides.sort((a: LocalEvent, b: LocalEvent): number => a.recurrenceId - b.recurrenceId);
    const ics: string = IcsUtil.buildSeries(master, overrides);
    try {
      const etag: string = await DavClient.putEvent(url, auth, ics);
      // 清掉本系列存活行的 dirty；将被标记删除的覆盖行从本地物理清除
      let first: boolean = true;
      for (const r of rows) {
        if (r.deleted) {
          await EventDb.purge(context, r.id);
        } else {
          await EventDb.clearDirty(context, r.id, first ? etag : '');
        }
        first = false;
      }
      LogUtil.write(`推送重复系列（标题已脱敏）uid=${uid} → ${url}（${ics.length} 字节，覆盖实例=${overrides.length}）`);
    } catch (err) {
      if (err instanceof DavHttpError && (err as DavHttpError).status === 401) {
        throw err as Error;
      }
      LogUtil.write(`推送重复系列失败(保留待推送)：uid=${uid} → ${(err as Error).message}`);
    }
  }

  /**
   * 清理本机虚拟日历（calKey=local）的待推送状态：
   * 本机事件不参与 DAV 同步，直接落地
   */
  static async settleLocalEvents(context: common.Context): Promise<void> {
    const dirty: LocalEvent[] = await EventDb.getDirty(context);
    for (const e of dirty) {
      if (e.href !== '') {
        continue;
      }
      if (e.deleted) {
        await EventDb.purge(context, e.id);
      } else {
        await EventDb.clearDirty(context, e.id, '');
      }
    }
    // ⭐ 顺带清理"同一资源被重复插入"的冗余行（旧版 applyRemote 判重缺陷遗留的脏数据）。
    //    纯本地去重、不推服务器；放在这里是因为它是每次同步都会经过的收尾步骤。
    try {
      const dup: number = await EventDb.dedupeDuplicateRows(context);
      if (dup > 0) {
        LogUtil.write(`清理本地重复行：${dup} 条（同一资源被插了多次）`);
      }
    } catch (err) {
      // 忽略：去重失败不影响同步
    }
  }

  /**
   * 清理孤儿日程行：calKey 不属于任何现有账号（accId_ 前缀）也不是本机日历（local）的历史残留。
   * 典型如账号重建/日历重选后遗留的 `_13`、`acc1789274273124_0_13` 等，
   * 这些行会参与重复日程的 override 排除计算，导致重复日程第一次发生不显示。
   * 建议在所有账号同步完成后调用。
   */
  static async pruneOrphanRows(context: common.Context, accounts: DavAccount[]): Promise<void> {
    try {
      // 防御：账号列表为空时（如同步中途读取异常），绝不能把所有 CalDAV 日程当孤儿清理
      if (accounts.length === 0) {
        LogUtil.write('清理孤儿日程行跳过：账号列表为空（防御保护）');
        return;
      }
      const accIds: string[] = accounts.map((a: DavAccount): string => a.id);
      const removed: number = await EventDb.pruneOrphanCalKeys(context, accIds);
      if (removed > 0) {
        LogUtil.write(`清理孤儿日程行：${removed} 条（calKey 不属于任何现有账号）`);
      }
      // 兜底清扫：行上 href 已不属于任何已选日历本的残留行（calKey 可能因历史迁移
      // 缺陷混在有效日历本名下，calKey 维度抓不到，href 才暴露真实归属）。
      // 典型如服务器删除日历本后残留的"幽灵"数据——不清掉的话镜像会一直把它写进系统日历。
      const validHrefs: string[] = [];
      for (const a of accounts) {
        for (const h of a.calendarHrefs) {
          validHrefs.push(h);
        }
      }
      const stale: number = await EventDb.pruneStaleHrefs(context, validHrefs);
      if (stale > 0) {
        LogUtil.write(`清理失效日历本残留行：${stale} 条（href 已不属于任何已选日历本）`);
      }
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`清理孤儿日程行失败(忽略)：${e.message}`);
    }
  }
}
