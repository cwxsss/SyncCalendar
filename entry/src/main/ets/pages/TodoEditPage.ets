// entry/src/main/ets/pages/TodoEditPage.ets
// 待办编辑页：新建 / 修改 / 删除待办（VTODO）
//
// ⭐ 为什么做成独立页面而不是弹层（用户明确要求）：
//    原来待办编辑是 Index 里的一个底部弹层（todoEditorOverlay）。字段越加越多
//    （日历本/标题/截止/循环/优先级/提醒/标签/地点/父任务/附件/备注），
//    弹层空间不够、要自己处理滚动和高度约束，与新建日程页（EventEditPage）
//    的交互形态也不一致 —— 用户要求「跟新建日程一样」。
//    所以整体迁移成独立页面：顶部「取消 · 标题 · 保存」，中间一整页可滚动表单。
//
// 传参：与 EventEditPage 一致，用 AppStorage 预置，页面自己读。
//   新建：pendingTodoId = 0，pendingTodoDate = 预填截止日（毫秒，0 = 不预填）
//   编辑：pendingTodoId = 本地库 id
import { router, KeyboardAvoidMode } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { AccountStore, CalSource, DavAccount } from '../common/AccountStore';
import { EventDb, LocalEvent } from '../common/EventDb';
import { TodoService } from '../common/TodoService';
import { CalendarDataService, DisplayEvent, DraftTransfer } from '../common/CalendarDataService';
import { CardDataService } from '../common/CardDataService';
import { ReminderService } from '../common/ReminderService';
import { LogUtil } from '../common/LogUtil';
import { IcsUtil, AttachMeta } from '../common/IcsUtil';
import { RruleUtil } from '../common/RruleUtil';
import { CustomRruleSheet } from '../common/CustomRruleSheet';
import { SmartDateParser, ParsedEventInfo } from '../common/SmartDateParser';

/** 提醒选项（分钟） */
class ReminderOpt {
  v: number = 0;
  label: string = '';
}

/** 优先级选项 */
class PriorityOpt {
  v: number = 0;
  label: string = '';
  color: string = '';
}

/** 循环选项 */
class RecurOpt {
  v: string = '';
  label: string = '';
}

@Entry
@Component
struct TodoEditPage {
  // ---------- 基础 ----------
  @State loading: boolean = true;
  @State busy: boolean = false;
  private savedCategories: string = '';
  private savedLocation: string = '';
  private savedRecur: string = '';
  private pendingRuleContent: string = '';
  @State creating: boolean = true;      // true=新建 false=编辑
  @State editId: number = 0;
  @State writable: boolean = true;
  @State books: CalSource[] = [];
  @State bookKey: string = '';           // 新建时选中的本
  /** calKey → 集合 href（CalSource 没有 href 字段，需从账号里按 calKey 反解） */
  private bookHrefs: Map<string, string> = new Map<string, string>();
  @State bookName: string = '';          // 编辑时只读显示的本名

  // ---------- 表单字段 ----------
  @State smartInput: string = '';
  @State title: string = '';
  @State desc: string = '';
  @State hasStart: boolean = false;
  @State startMs: number = 0;
  @State hasDue: boolean = false;
  @State dueMs: number = 0;
  @State allDay: boolean = false;
  @State recur: string = '';             // '' = 不重复
  @State priority: number = 0;
  @State categories: string = '';
  @State location: string = '';
  @State reminders: number[] = [];
  @State customReminderMinutes: number = 10;
  @State customReminderInput: string = '10';
  @State parentUid: string = '';
  @State attachments: string = '';       // 附件 JSON

  // ---------- 截止时间选择器 ----------
  @State pickShow: boolean = false;
  /**
   * ⭐ 页面唯一底部弹层（ArkUI 同一页面挂多个 bindSheet 会互相覆盖，
   *    实测表现为"白框一闪而过"）。用 sheetMode 切换内容：
   *      'due'    → 截止时间（日期 + 时间滚轮）
   *      'parent' → 父任务选择
   */
  @State sheetShow: boolean = false;
  @State sheetMode: string = 'due';
  @State pickDate: Date = new Date();
  @State pickHour: number = 9;
  @State pickMin: number = 0;

  // ---------- 父任务选择 ----------
  @State parentPickShow: boolean = false;
  @State allTodos: DisplayEvent[] = [];  // 用于父任务候选 + 显示名

  // ---------- 附件 ----------
  @State attachBusy: boolean = false;

  private formScroller: Scroller = new Scroller();

  // 选项表（与日程页保持一致）
  private priorityOpts: PriorityOpt[] = [
    { v: 0, label: '无', color: '#9AA0A6' },
    { v: 1, label: '最高', color: '#FF3B30' },
    { v: 5, label: '中', color: '#FF9500' },
    { v: 9, label: '低', color: '#34C759' }
  ];
  private recurOpts: RecurOpt[] = [
    { v: '', label: '不重复' },
    { v: 'FREQ=DAILY', label: '每天' },
    { v: 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR', label: '工作日' },
    { v: 'FREQ=WEEKLY', label: '每周' },
    { v: 'FREQ=MONTHLY', label: '每月' },
    { v: 'FREQ=YEARLY', label: '每年' }
  ];

  /** 键盘避让（与日程页一致）：RESIZE 模式，避免键盘遮挡底部字段 */
  private setupKeyboardAvoid(): void {
    try {
      this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    } catch (err) {
      // 低版本不支持，忽略（只是少一层校正）
    }
  }

  private isDestroyed: boolean = false;

  aboutToAppear(): void {
    this.setupKeyboardAvoid();
    this.initPage().then(() => { this.initialDraft = this.draftKey(); });
  }

  aboutToDisappear(): void {
    this.isDestroyed = true;
  }

  /** 读 AppStorage 参数并初始化表单 */
  private initialDraft: string = '';

  private draftKey(): string {
    return JSON.stringify([this.title, this.smartInput, this.desc, this.hasStart, this.startMs, this.hasDue, this.dueMs, this.allDay, this.recur, this.priority, this.categories, this.location, this.reminders, this.parentUid, this.attachments, this.bookKey]);
  }

  onBackPress(): boolean {
    if (this.busy || this.attachBusy) {
      return true;
    }
    if (this.sheetShow) {
      this.sheetShow = false;
      return true;
    }
    if (this.parentPickShow) { this.parentPickShow = false; return true; }
    if (this.initialDraft === '' || this.initialDraft === this.draftKey()) {
      return false;
    }
    this.getUIContext().showAlertDialog({
      title: '放弃未保存的修改？', message: '离开后将丢失本次编辑的内容。',
      primaryButton: { value: '继续编辑', action: () => {} },
      secondaryButton: { value: '放弃修改', action: () => { this.getUIContext().getRouter().back(); } }
    });
    return true;
  }

  private async initPage(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      this.loading = false;
      return;
    }
    const pendingId: number = AppStorage.get<number>('pendingTodoId') ?? 0;
    // 清理，避免下次误读
    AppStorage.setOrCreate<number>('pendingTodoId', 0);

    try {
      // 可写日历本（新建时供选择）
      // 只取可写 + dav 来源 + 能放待办的本（comps 不是 event）
      const sources: CalSource[] = await CalendarDataService.loadSources(ctx);
      const accounts: DavAccount[] = await AccountStore.loadAll(ctx);
      this.bookHrefs.clear();
      const writable: CalSource[] = [];
      for (const s of sources) {
        if (!s.writable || s.source !== 'dav') {
          continue;
        }
        // ⭐ 纯日历本（COMP_SET 只有 VEVENT）写不进 VTODO，排除。
        //    'both' / 'unknown' 保留（unknown 是服务器未声明或旧数据，不能武断排除）。
        if (s.comps === 'event') {
          continue;
        }
        const us: number = s.calKey.lastIndexOf('_');
        if (us <= 0) {
          continue;
        }
        const accId: string = s.calKey.substring(0, us);
        const idx: number = parseInt(s.calKey.substring(us + 1), 10);
        if (isNaN(idx)) {
          continue;
        }
        const acc: DavAccount | undefined = accounts.find(
          (a: DavAccount): boolean => String(a.id) === accId);
        if (acc === undefined || idx < 0 || idx >= acc.calendarHrefs.length) {
          continue;
        }
        this.bookHrefs.set(s.calKey, acc.calendarHrefs[idx]);
        writable.push(s);
      }
      this.books = writable;

      // 全部待办（父任务候选 + 名称显示）
      this.allTodos = await CalendarDataService.loadTodos(ctx, sources);

      if (pendingId > 0) {
        this.creating = false;
        this.editId = pendingId;
        await this.fillFromRow(ctx, pendingId);
      } else {
        this.creating = true;
        // 优先选中 Inbox 日历本（待办默认归入 Inbox），否则选第一个可写本
        const inboxBook: CalSource | undefined = this.books.find((b: CalSource): boolean => {
          const nameLower = b.name.toLowerCase();
          const hrefLower = (this.bookHrefs.get(b.calKey) ?? '').toLowerCase();
          return nameLower === 'inbox' || nameLower.includes('inbox') || hrefLower.includes('inbox');
        });
        if (inboxBook !== undefined) {
          this.bookKey = inboxBook.calKey;
        } else if (this.books.length > 0) {
          this.bookKey = this.books[0].calKey;
        }
        // 新建待办与新建日程保持一致：自动预置并显示开始时间（今天取当前时刻，非今天取 09:00）
        const pendingDate: number = AppStorage.get<number>('pendingTodoDate')
          ?? AppStorage.get<number>('pendingEventDate')
          ?? Date.now();
        AppStorage.setOrCreate<number>('pendingTodoDate', 0);
        const pickedDay = new Date(pendingDate > 0 ? pendingDate : Date.now());
        const dayStart = new Date(pickedDay.getFullYear(), pickedDay.getMonth(),
          pickedDay.getDate()).getTime();
        const now = new Date();
        const todayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
        if (dayStart === todayStart) {
          this.startMs = dayStart + now.getHours() * 3600000 + now.getMinutes() * 60000;
        } else {
          this.startMs = dayStart + 9 * 3600000;
        }
        this.hasStart = true;
        this.hasDue = true;
        this.dueMs = this.startMs + 3600000;
        this.pickDate = new Date(this.startMs);
        const sd = new Date(this.startMs);
        this.pickHour = sd.getHours();
        this.pickMin = sd.getMinutes();

        const draft: DraftTransfer | undefined = AppStorage.get<DraftTransfer>('editDraftTransfer');
        if (draft !== undefined && draft !== null) {
          AppStorage.setOrCreate<DraftTransfer | null>('editDraftTransfer', null);
          this.title = draft.title;
          this.smartInput = draft.smartInput;
          this.desc = draft.description;
          // 从日程切换为待办时同步将日历本切换为 Inbox（仅当无 Inbox 时才沿用原日历本）
          if (inboxBook === undefined && draft.chosenKey !== ''
            && this.books.some((b: CalSource) => b.calKey === draft.chosenKey)) {
            this.bookKey = draft.chosenKey;
          }
          if (draft.startTime > 0) {
            this.allDay = draft.allDay;
            this.hasStart = true;
            this.startMs = draft.startTime;
            this.hasDue = true;
            this.dueMs = draft.endTime > draft.startTime
              ? draft.endTime
              : (this.allDay ? draft.startTime + 86399999 : draft.startTime + 3600000);
            this.pickDate = new Date(draft.startTime);
            const d = new Date(draft.startTime);
            this.pickHour = d.getHours();
            this.pickMin = d.getMinutes();
          }
          if (draft.rrule !== '') {
            this.recur = IcsUtil.normalizeRruleForAllDay(draft.rrule, this.allDay);
          } else if (draft.repeatMode !== '') {
            this.recur = this.recurFromRepeatMode(draft.repeatMode);
          }
          if (draft.reminders && draft.reminders.length > 0) {
            this.reminders = draft.reminders;
            this.syncCustomReminderFromList();
          }
        }
      }
    } catch (err) {
      LogUtil.write(`待办编辑页初始化失败: ${(err as BusinessError).message ?? ''}`);
    } finally {
      this.loading = false;
    }
  }

  private recurFromRepeatMode(mode: string): string {
    if (mode === 'daily') {
      return 'FREQ=DAILY';
    }
    if (mode === 'workday') {
      return 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR';
    }
    if (mode === 'weekly') {
      return 'FREQ=WEEKLY';
    }
    if (mode === 'monthly') {
      return 'FREQ=MONTHLY';
    }
    if (mode === 'yearly') {
      return 'FREQ=YEARLY';
    }
    return '';
  }

  private isCustomRecur(): boolean {
    if (this.recur.trim() === '') {
      return false;
    }
    return !this.recurOpts.some((o: RecurOpt): boolean => o.v === this.recur);
  }

  private repeatModeFromRecur(): string {
    return RruleUtil.presetMode(this.recur);
  }

  private syncCustomReminderFromList(): void {
    const customFound = this.reminders.find((m: number): boolean => m > 0 && m !== 5 && m !== 1440);
    if (customFound !== undefined) {
      this.customReminderMinutes = customFound;
      this.customReminderInput = String(customFound);
    }
  }

  /** 从本地库读一条待办填充表单 */
  private async fillFromRow(ctx: common.Context, id: number): Promise<void> {
    const row: LocalEvent | null = await EventDb.queryById(ctx, id);
    if (row === null) {
      return;
    }
    this.title = row.title;
    this.desc = row.description;
    this.hasStart = row.dtstart > 0;
    this.startMs = row.dtstart > 0 ? row.dtstart : 0;
    this.hasDue = row.startTime > 0;
    this.dueMs = row.startTime > 0 ? row.startTime : 0;
    this.allDay = row.isAllDay;
    this.bookKey = row.calKey;
    this.bookName = this.bookNameOf(row.calKey);
    this.writable = this.books.some((b: CalSource) => b.calKey === row.calKey);
    this.recur = row.rrule.trim();
    this.priority = row.priority > 0 ? row.priority : 0;
    this.categories = row.categories;
    this.location = row.location;
    this.savedCategories = row.categories;
    this.savedLocation = row.location;
    this.savedRecur = this.recur;
    this.reminders = row.reminders.slice();
    this.syncCustomReminderFromList();
    this.parentUid = row.parentUid;
    this.attachments = row.attachments;
    // 选择器初值
    const d = new Date(row.startTime > 0 ? row.startTime : Date.now());
    this.pickDate = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    this.pickHour = d.getHours();
    this.pickMin = d.getMinutes();
  }

  private bookNameOf(calKey: string): string {
    for (const b of this.books) {
      if (b.calKey === calKey) {
        return b.name;
      }
    }
    return '';
  }

  private handleAllDayChange(isOn: boolean): void {
    if (this.allDay === isOn) {
      return;
    }
    this.allDay = isOn;
    const baseMs: number = this.hasStart && this.startMs > 0
      ? this.startMs
      : (this.hasDue && this.dueMs > 0 ? this.dueMs : Date.now());
    const s = new Date(baseMs);
    const dayStart: number = new Date(s.getFullYear(), s.getMonth(), s.getDate()).getTime();
    if (isOn) {
      if (this.hasStart) {
        const currentSpan: number = this.hasDue ? Math.max(0, this.dueMs - this.startMs) : 0;
        this.startMs = dayStart;
        if (this.hasDue) {
          const days: number = Math.max(1, Math.round(currentSpan / 86400000));
          this.dueMs = dayStart + days * 86400000 - 1;
        }
      } else if (this.hasDue) {
        this.dueMs = dayStart + 86399999;
      }
    } else {
      if (this.hasStart) {
        this.startMs = dayStart + 9 * 3600000;
        if (this.hasDue) {
          this.dueMs = this.startMs + 3600000;
        }
      } else if (this.hasDue) {
        this.dueMs = dayStart + 10 * 3600000;
      }
    }
    if (this.recur !== '') {
      this.recur = IcsUtil.normalizeRruleForAllDay(this.recur, isOn);
    }
  }

  /** 智能解析整句自然语言填充待办标题、时间、地点 */
  private applySmartParse(): void {
    if (this.smartInput.trim() === '') {
      this.getUIContext().getPromptAction().showToast({ message: '请先粘贴或输入待办描述语句' });
      return;
    }
    const res: ParsedEventInfo = SmartDateParser.parse(this.smartInput);
    if (res.title !== '') {
      this.title = res.title;
    }
    if (res.location !== '') {
      this.location = res.location;
    }
    this.allDay = res.isAllDay;
    this.hasStart = true;
    this.startMs = res.startTime;
    this.hasDue = true;
    this.dueMs = res.endTime > res.startTime ? res.endTime : res.startTime + 3600000;
    const d = new Date(this.startMs);
    this.pickDate = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    this.pickHour = d.getHours();
    this.pickMin = d.getMinutes();
    const msg = res.confidence ? '已自动识别时间与信息' : '已填入标题，请核对时间';
    this.getUIContext().getPromptAction().showToast({ message: msg });
    try {
      this.formScroller.scrollEdge(Edge.Top);
    } catch (_err) {
      // 滚动失败不影响表单已填入的结果
    }
  }

  private moveTargets(): CalSource[] {
    const prefix = this.bookKey.slice(0, this.bookKey.lastIndexOf('_') + 1);
    return this.books.filter((b: CalSource) => b.calKey !== this.bookKey &&
      b.calKey.slice(0, b.calKey.lastIndexOf('_') + 1) === prefix);
  }

  private askMove(target: CalSource): void {
    if (this.busy || !this.writable) { return; }
    if (this.initialDraft !== this.draftKey()) {
      this.getUIContext().getPromptAction().showToast({ message: '请先保存修改，再移动清单' });
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '移动清单', message: '将该待办从「' + this.bookName + '」移动到「' + target.name + '」？',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移动', action: async () => {
        const ctx = this.getUIContext().getHostContext();
        if (!ctx || this.busy) { return; }
        this.busy = true;
        try {
          await TodoService.moveToBook(ctx, this.editId, target.calKey, this.hrefOf(target.calKey));
          AppStorage.setOrCreate<number>('eventModifiedTimestamp', Date.now());
          await this.refreshCardsAndReminders(ctx);
          this.getUIContext().getPromptAction().showToast({ message: '已移动至「' + target.name + '」' });
          this.getUIContext().getRouter().back();
        } catch (err) {
          this.getUIContext().getPromptAction().showToast({ message: (err as Error).message || '移动未确认，请同步检查' });
        } finally { this.busy = false; }
      } }
    });
  }

  // ---------- 保存 ----------
  private async save(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined || this.busy) {
      return;
    }
    const t: string = this.title.trim();
    if (t === '') {
      this.getUIContext().getPromptAction().showToast({ message: '请填写待办标题' });
      return;
    }
    if (this.hasStart && this.hasDue && this.dueMs < this.startMs) {
      this.getUIContext().getPromptAction().showToast({ message: '截止时间不能早于开始时间' });
      return;
    }
    this.busy = true;
    try {
      const start: number = this.hasStart ? this.startMs : 0;
      const due: number = this.hasDue ? this.dueMs : 0;
      const dateOnly: boolean = this.allDay;

      const creating = this.creating;
      const rule = this.recur.trim() !== ''
        ? IcsUtil.normalizeRruleForAllDay(this.recur.trim(), dateOnly) : '';
      if (rule !== '' && due === 0 && (creating || rule !== this.savedRecur)) {
        this.getUIContext().getPromptAction().showToast({ message: '请先为循环待办选择截止时间' });
        return;
      }
      // 记录本次提交的内容。若仅规则写入失败，再次保存无需重新创建或上传同一份内容。
      const categories = this.categories;
      const location = this.location;
      const content = JSON.stringify([t, this.desc, String(due), String(start), String(dateOnly),
        String(this.priority), categories, location, this.reminders.join(','), this.parentUid, this.attachments]);
      if (creating) {
        const href: string = this.hrefOf(this.bookKey);
        if (href === '') {
          this.getUIContext().getPromptAction().showToast({ message: '请选择日历本' });
          return;
        }
        const newId = await TodoService.createTodo(ctx, href, t, this.desc, due, dateOnly,
          this.priority, categories, location, this.reminders, this.parentUid, this.attachments, start, rule);
        if (newId <= 0) {
          this.getUIContext().getPromptAction().showToast({ message: '创建失败，请检查网络和写入权限' });
          return;
        }
        this.editId = newId;
        this.creating = false;
        this.bookName = this.bookNameOf(this.bookKey);
        this.savedRecur = rule;
      } else if (this.pendingRuleContent !== content) {
        const ok = await TodoService.updateTodo(ctx, this.editId, t, this.desc,
          due, this.priority, categories, location, this.reminders, this.parentUid, this.attachments,
          true, true, start, dateOnly, categories !== this.savedCategories, location !== this.savedLocation);
        if (!ok) {
          this.getUIContext().getPromptAction().showToast({ message: '保存失败，请检查网络和写入权限' });
          return;
        }
      }
      this.savedCategories = categories;
      this.savedLocation = location;
      AppStorage.setOrCreate<number>('eventModifiedTimestamp', Date.now());
      if (rule !== this.savedRecur) {
        this.pendingRuleContent = content;
        const saved = await TodoService.setRecurrence(ctx, this.editId, rule, start > 0 ? start : due, dateOnly)
          .catch((): boolean => false);
        if (!saved) {
          this.getUIContext().getPromptAction().showToast({
            message: '内容已保存，重复规则未保存。请再次点击保存重试'
          });
          await this.refreshCardsAndReminders(ctx);
          return;
        }
        this.savedRecur = rule;
      }
      this.pendingRuleContent = '';
      if (this.reminders.length > 0) {
        await this.ensureNotifyPermission(ctx);
      }
      await this.refreshCardsAndReminders(ctx);
      this.getUIContext().getPromptAction().showToast({ message: creating ? '待办已创建' : '已保存' });
      this.getUIContext().getRouter().back();
    } catch (err) {
      this.getUIContext().getPromptAction().showToast({ message: '保存失败，请稍后重试' });
    } finally {
      this.busy = false;
    }
  }

  private hrefOf(calKey: string): string {
    return this.bookHrefs.get(calKey) ?? '';
  }

  // ---------- 删除 ----------
  private askDelete(): void {
    this.getUIContext().showAlertDialog({
      title: '删除待办',
      message: '将从服务器删除这条待办，删除后无法撤销。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '删除',
        action: (): void => {
          this.doDelete();
        }
      }
    });
  }

  private async ensureNotifyPermission(ctx: common.Context): Promise<void> {
    try {
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      if (enabled) {
        return;
      }
      await notificationManager.requestEnableNotification(ctx as common.UIAbilityContext);
    } catch (_err) {
      // 用户拒绝或系统未弹窗：待办照常保存
    }
  }

  private async refreshCardsAndReminders(ctx: common.Context): Promise<void> {
    try {
      await CardDataService.pushToAllForms(ctx);
    } catch (_err) {}
    try {
      await ReminderService.refreshReminders(ctx as common.UIAbilityContext);
    } catch (_err) {}
  }

  private async doDelete(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined || this.busy) {
      return;
    }
    this.busy = true;
    try {
      const ok: boolean = await TodoService.deleteTodo(ctx, this.editId);
      if (ok) {
        AppStorage.setOrCreate<number>('eventModifiedTimestamp', Date.now());
        await this.refreshCardsAndReminders(ctx);
        this.getUIContext().getPromptAction().showToast({ message: '已删除' });
        this.getUIContext().getRouter().back();
      } else {
        this.getUIContext().getPromptAction().showToast({ message: '删除失败，请稍后重试' });
      }
    } finally {
      this.busy = false;
    }
  }

  // ---------- 附件 ----------
  private attachList(): AttachMeta[] {
    return IcsUtil.jsonToAttachMeta(this.attachments);
  }

  private removeAttach(idx: number): void {
    const list: AttachMeta[] = this.attachList();
    if (idx < 0 || idx >= list.length) {
      return;
    }
    list.splice(idx, 1);
    this.attachments = IcsUtil.attachMetaToJson(list);
  }

  private async pickAttachment(ctx: common.Context): Promise<void> {
    if (this.attachBusy) {
      return;
    }
    this.attachBusy = true;
    try {
      const pw = new picker.DocumentViewPicker(ctx);
      const uris: string[] = await pw.select({ maxSelectNumber: 3 });
      if (uris.length === 0) {
        return;
      }
      const existing: AttachMeta[] = this.attachList();
      if (existing.length + uris.length > 3) {
        this.getUIContext().getPromptAction().showToast({ message: '最多 3 个附件' });
        return;
      }
      const merged: AttachMeta[] = existing.slice();
      for (const uri of uris) {
        const m: AttachMeta | null = this.readAttach(uri);
        if (m !== null) {
          merged.push(m);
        }
      }
      this.attachments = IcsUtil.attachMetaToJson(merged);
    } catch (err) {
      // 用户取消也会走这里
    } finally {
      this.attachBusy = false;
    }
  }

  private readAttach(uri: string): AttachMeta | null {
    try {
      const f = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      const st = fs.statSync(f.fd);
      if (st.size <= 0 || st.size > 5 * 1024 * 1024) {
        fs.closeSync(f.fd);
        return null;
      }
      const buf: ArrayBuffer = new ArrayBuffer(st.size);
      const n: number = fs.readSync(f.fd, buf);
      fs.closeSync(f.fd);
      if (n <= 0) {
        return null;
      }
      const base64: string = new util.Base64Helper().encodeToStringSync(new Uint8Array(buf));
      let name: string = uri.substring(uri.lastIndexOf('/') + 1);
      const q: number = name.indexOf('?');
      if (q >= 0) {
        name = name.substring(0, q);
      }
      if (name === '') {
        name = '附件';
      }
      const m = new AttachMeta();
      m.name = name;
      m.mime = this.mimeOf(name);
      m.base64 = base64;
      return m;
    } catch (err) {
      return null;
    }
  }

  private mimeOf(name: string): string {
    const l: string = name.toLowerCase();
    if (l.endsWith('.pdf')) { return 'application/pdf'; }
    if (l.endsWith('.png')) { return 'image/png'; }
    if (l.endsWith('.jpg') || l.endsWith('.jpeg')) { return 'image/jpeg'; }
    if (l.endsWith('.txt')) { return 'text/plain'; }
    if (l.endsWith('.csv')) { return 'text/csv'; }
    if (l.endsWith('.zip')) { return 'application/zip'; }
    return 'application/octet-stream';
  }

  // ---------- 父任务 ----------
  private currentUid(): string {
    for (const t of this.allTodos) {
      if (t.id === this.editId) {
        return t.uid;
      }
    }
    return '';
  }

  private parentCandidates(): DisplayEvent[] {
    const self: string = this.currentUid();
    const exclude: Set<string> = new Set<string>();
    if (self !== '') {
      exclude.add(self);
      const q: string[] = [self];
      let guard = 0;
      while (q.length > 0 && guard < 200) {
        const cur: string = q.shift() as string;
        for (const t of this.allTodos) {
          if (t.parentUid === cur && !exclude.has(t.uid)) {
            exclude.add(t.uid);
            q.push(t.uid);
          }
        }
        guard++;
      }
    }
    const out: DisplayEvent[] = [];
    for (const t of this.allTodos) {
      if (t.completed || t.parentUid !== '') {
        continue;
      }
      if (exclude.has(t.uid)) {
        continue;
      }
      out.push(t);
    }
    return out;
  }

  private parentName(): string {
    if (this.parentUid === '') {
      return '无';
    }
    for (const t of this.allTodos) {
      if (t.uid === this.parentUid) {
        return t.title === '' ? '(无标题)' : t.title;
      }
    }
    return '（已不存在）';
  }

  // ---------- 显示 ----------
  private getWeekDayStr(d: Date): string {
    const w = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];
    return w[d.getDay()];
  }

  private fmtDateWithWeek(d: Date): string {
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    const w = this.getWeekDayStr(d);
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${w}`;
  }

  private fmtDate(ms: number): string {
    const d = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`;
  }

  private fmtTime(ms: number): string {
    const d = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    return `${p(d.getHours())}:${p(d.getMinutes())}`;
  }

  private fmtDue(ms: number): string {
    const d = new Date(ms);
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    const w = this.getWeekDayStr(d);
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${w} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }

  private reminderActive(v: number): boolean {
    if (v === 0) {
      return this.reminders.length === 0;
    }
    return this.reminders.indexOf(v) >= 0;
  }

  private toggleReminder(v: number): void {
    if (v === 0) {
      this.reminders = [];
      return;
    }
    const idx: number = this.reminders.indexOf(v);
    if (idx >= 0) {
      this.reminders = this.reminders.filter((n: number): boolean => n !== v);
    } else {
      this.reminders = this.reminders.concat([v]);
    }
  }

  // ---------- UI ----------
  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 14 }) {
      // ===== 固定顶部栏：取消 · 标题 · 保存 =====
      Row({ space: 6 }) {
        Text('取消')
          .fontSize(16)
          .fontColor($r('app.color.brand'))
          .constraintSize({ minWidth: 44, minHeight: 44 })
          .padding({ left: 6, right: 6, top: 10, bottom: 10 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            if (!this.onBackPress()) { this.getUIContext().getRouter().back(); }
          })
        Blank()
        if (this.creating) {
          Row({ space: 4 }) {
            Text('日程')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .backgroundColor($r('app.color.chip_off_bg'))
              .borderRadius(14)
              .padding({ left: 14, right: 14, top: 5, bottom: 5 })
              .onClick(() => {
                const draft = new DraftTransfer();
                draft.title = this.title;
                draft.smartInput = this.smartInput;
                draft.description = this.desc;
                const picked = this.books.find((b: CalSource): boolean => b.calKey === this.bookKey);
                const isInbox = picked !== undefined
                  && (picked.name.toLowerCase().includes('inbox')
                    || (this.bookHrefs.get(picked.calKey) ?? '').toLowerCase().includes('inbox'));
                draft.chosenKey = isInbox ? '' : this.bookKey;
                draft.startTime = this.hasStart ? this.startMs : (this.hasDue ? this.dueMs : Date.now());
                draft.endTime = this.hasDue ? this.dueMs : draft.startTime + 3600000;
                draft.allDay = this.allDay;
                draft.repeatMode = this.repeatModeFromRecur();
                draft.rrule = this.recur;
                draft.reminders = this.reminders;
                AppStorage.setOrCreate<DraftTransfer>('editDraftTransfer', draft);
                this.getUIContext().getRouter().replaceUrl({ url: 'pages/EventEditPage' });
              })
            Text('待办')
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.button_text'))
              .backgroundColor($r('app.color.brand'))
              .borderRadius(14)
              .padding({ left: 14, right: 14, top: 5, bottom: 5 })
          }
          .padding(2)
          .borderRadius(16)
          .backgroundColor($r('app.color.chip_off_bg'))
        } else {
          Text('编辑待办')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
        }
        Blank()
        Text(this.busy ? '保存中…' : '保存')
          .fontSize(16)
          .fontColor(this.busy ? $r('app.color.text_hint') : $r('app.color.brand'))
          .fontWeight(FontWeight.Medium)
          .textAlign(TextAlign.End)
          .constraintSize({ minWidth: 44, minHeight: 44 })
          .padding({ left: 6, right: 6, top: 10, bottom: 10 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            this.save();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      // ===== 中间表单：整页可滚动（样式、间距与日程编辑页完全对齐）=====
      Scroll(this.formScroller) {
        Column({ space: 8 }) {
          // 标题（必填）
          TextInput({ text: this.title, placeholder: '标题（必填）' })
            .height(46)
            .fontSize(16)
            .backgroundColor($r('app.color.card_bg'))
            .borderRadius(12)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_hint'))
            .caretColor($r('app.color.brand'))
            .onChange((v: string) => {
              this.title = v;
            })

          // 全天
          Row() {
            Text('全天')
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
            Blank()
            Toggle({ type: ToggleType.Switch, isOn: this.allDay })
              .selectedColor($r('app.color.brand'))
              .switchPointColor(Color.White)
              .margin({ right: 0 })
              .onChange((isOn: boolean) => {
                this.handleAllDayChange(isOn);
              })
          }
          .width('100%')
          .padding({ left: 14, right: 10, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 时间卡片（开始与截止独立两行，样式与日程页完全一致）
          Column({ space: 2 }) {
            // 开始时间行
            Row({ space: 8 }) {
              Text('开始')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .width(36)
              Text(this.hasStart
                ? (this.allDay ? this.fmtDateWithWeek(new Date(this.startMs)) : this.fmtDue(this.startMs))
                : '无开始时间')
                .fontSize(15)
                .fontColor(this.hasStart ? $r('app.color.brand') : $r('app.color.text_hint'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.hasStart) {
                Text('清除')
                  .fontSize(13)
                  .fontColor($r('app.color.brand_text'))
                  .padding({ left: 6, right: 4 })
                  .onClick(() => {
                    this.hasStart = false;
                    this.startMs = 0;
                  })
              }
              Text('›')
                .fontSize(16)
                .fontColor($r('app.color.text_hint'))
            }
            .width('100%')
            .padding({ left: 8, right: 8, top: 10, bottom: 10 })
            .onClick(() => {
              this.openTimePicker('start');
            })

            Divider().strokeWidth(0.5).color($r('app.color.shadow_color')).margin({ left: 8, right: 8 })

            // 截止时间行
            Row({ space: 8 }) {
              Text('截止')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .width(36)
              Text(this.hasDue
                ? (this.allDay ? this.fmtDateWithWeek(new Date(this.dueMs)) : this.fmtDue(this.dueMs))
                : '无截止时间')
                .fontSize(15)
                .fontColor(this.hasDue ? $r('app.color.brand') : $r('app.color.text_hint'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              if (this.hasDue) {
                Text('清除')
                  .fontSize(13)
                  .fontColor($r('app.color.brand_text'))
                  .padding({ left: 6, right: 4 })
                  .onClick(() => {
                    this.hasDue = false;
                    this.dueMs = 0;
                  })
              }
              Text('›')
                .fontSize(16)
                .fontColor($r('app.color.text_hint'))
            }
            .width('100%')
            .padding({ left: 8, right: 8, top: 10, bottom: 10 })
            .onClick(() => {
              this.openTimePicker('due');
            })
          }
          .width('100%')
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 重复
          Column({ space: 6 }) {
            Text('重复')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Scroll() {
              Row({ space: 8 }) {
                ForEach(this.recurOpts, (o: RecurOpt) => {
                  Text(o.label)
                    .fontSize(12)
                    .fontColor(this.recur === o.v
                      ? $r('app.color.button_text') : $r('app.color.text_primary'))
                    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                    .borderRadius(14)
                    .backgroundColor(this.recur === o.v
                      ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.recur = o.v;
                    })
                }, (o: RecurOpt) => `rc_${o.v}`)
                Text(this.isCustomRecur() ? '自定义 ✎' : '自定义')
                  .fontSize(12)
                  .fontColor(this.isCustomRecur()
                    ? $r('app.color.button_text') : $r('app.color.text_primary'))
                  .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                  .borderRadius(14)
                  .backgroundColor(this.isCustomRecur()
                    ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                  .onClick(() => {
                    this.sheetMode = 'customRepeat';
                    this.sheetShow = true;
                  })
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
            if (this.recur !== '') {
              Row({ space: 8 }) {
                Text(`当前规则：${RruleUtil.describe(this.recur)}`)
                  .fontSize(12)
                  .fontColor($r('app.color.brand'))
                  .layoutWeight(1)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('调整 ›')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .width('100%')
              .padding({ top: 4 })
              .onClick(() => {
                this.sheetMode = 'customRepeat';
                this.sheetShow = true;
              })
              Text('说明：规则按标准 CalDAV 同步；群晖网页端任务不显示循环，循环推进由本应用与其他 CalDAV 客户端生效')
                .fontSize(11)
                .fontColor($r('app.color.text_hint'))
                .width('100%')
            }
            if (this.recur !== '' && !this.hasDue) {
              Text('提示：循环任务需要有截止时间，才能算出下一次')
                .fontSize(11)
                .fontColor($r('app.color.error'))
                .width('100%')
            }
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 提醒（可多选，与日程页保持一致）
          Column({ space: 6 }) {
            Text('提醒（可多选）')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Scroll() {
              Row({ space: 8 }) {
                this.reminderChip(0)
                this.reminderChip(-1)
                this.reminderChip(5)
                this.customReminderChip()
                this.reminderChip(1440)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
            Text('说明：有开始时间时按开始时间提醒，否则按截止时间提醒')
              .fontSize(11)
              .fontColor($r('app.color.text_hint'))
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 日历本选择：自适应宽度完整展示日历本名称
          if (this.creating) {
            Column({ space: 8 }) {
              Row({ space: 6 }) {
                Text('日历本')
                  .fontSize(14)
                  .fontColor($r('app.color.text_secondary'))
                Text('同步到 CalDAV')
                  .fontSize(11)
                  .fontColor($r('app.color.text_hint'))
              }
              .width('100%')

              if (this.books.length === 0) {
                Text('没有可写入的 CalDAV 日历本。请先到「更多 → 账号管理」添加账号。')
                  .fontSize(12)
                  .fontColor($r('app.color.error'))
                  .width('100%')
              } else {
                Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                  ForEach(this.books, (b: CalSource) => {
                    Row({ space: 6 }) {
                      Text('').width(8).height(8).borderRadius(4).backgroundColor(b.color)
                      Text(b.name)
                        .fontSize(12)
                        .maxLines(1)
                        .fontColor(this.bookKey === b.calKey
                          ? $r('app.color.button_text') : $r('app.color.text_primary'))
                    }
                    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                    .borderRadius(14)
                    .margin({ right: 8, bottom: 8 })
                    .backgroundColor(this.bookKey === b.calKey ? b.color : $r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.bookKey = b.calKey;
                    })
                  }, (b: CalSource) => `bk_${b.calKey}`)
                }
                .width('100%')
              }
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .padding({ left: 14, right: 14, top: 10, bottom: 10 })
            .borderRadius(12)
            .backgroundColor($r('app.color.card_bg'))
          } else if (this.bookName !== '') {
            Row({ space: 6 }) {
              Text('日历本')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
              Blank()
              Text(this.bookName).fontSize(14).fontColor($r('app.color.text_primary'))
              if (this.writable && this.moveTargets().length > 0) {
                Select(this.moveTargets().map((b: CalSource): SelectOption => ({ value: b.name })))
                  .value('移动至').enabled(!this.busy)
                  .onSelect((i: number) => { this.askMove(this.moveTargets()[i]); })
              }
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 12, bottom: 12 })
            .borderRadius(12)
            .backgroundColor($r('app.color.card_bg'))
          }

          // 地点
          TextInput({ text: this.location, placeholder: '地点（可选）' })
            .height(44)
            .fontSize(14)
            .backgroundColor($r('app.color.card_bg'))
            .borderRadius(12)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_hint'))
            .caretColor($r('app.color.brand'))
            .onChange((v: string) => {
              this.location = v;
            })

          // 备注
          TextArea({ text: this.desc, placeholder: '备注（可选）' })
            .height(90)
            .fontSize(14)
            .backgroundColor($r('app.color.card_bg'))
            .borderRadius(12)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_hint'))
            .caretColor($r('app.color.brand'))
            .onChange((v: string) => {
              this.desc = v;
            })

          // 优先级
          Column({ space: 6 }) {
            Text('优先级')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Row({ space: 8 }) {
              ForEach(this.priorityOpts, (o: PriorityOpt) => {
                Row({ space: 4 }) {
                  Text('').width(7).height(7).borderRadius(4).backgroundColor(o.color)
                  Text(o.label)
                    .fontSize(13)
                    .fontColor(this.priority === o.v
                      ? $r('app.color.button_text') : $r('app.color.text_primary'))
                }
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .borderRadius(14)
                .backgroundColor(this.priority === o.v
                  ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                .onClick(() => {
                  this.priority = o.v;
                })
              }, (o: PriorityOpt) => `pr_${o.v}`)
              Blank()
            }
            .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 标签
          TextInput({ text: this.categories, placeholder: '标签（可选，多个用逗号分隔）' })
            .height(44)
            .fontSize(14)
            .backgroundColor($r('app.color.card_bg'))
            .borderRadius(12)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_hint'))
            .caretColor($r('app.color.brand'))
            .onChange((v: string) => {
              this.categories = v;
            })

          // 父任务
          Row({ space: 8 }) {
            Text('父任务')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Text(this.parentName())
              .fontSize(14)
              .fontColor(this.parentUid === ''
                ? $r('app.color.text_hint') : $r('app.color.text_primary'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.End)
            if (this.parentUid !== '') {
              Text('清除')
                .fontSize(13)
                .fontColor($r('app.color.brand_text'))
                .onClick(() => {
                  this.parentUid = '';
                })
            } else {
              Text('›')
                .fontSize(16)
                .fontColor($r('app.color.text_hint'))
            }
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 12, bottom: 12 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))
          .onClick(() => {
            this.sheetMode = 'parent';
            this.sheetShow = true;
          })

          // 附件
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Text('附件')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
              Blank()
              if (this.attachList().length < 3) {
                Text('添加文件')
                  .fontSize(13)
                  .fontColor($r('app.color.brand'))
                  .onClick(() => {
                    const c = this.getUIContext().getHostContext();
                    if (c !== undefined) {
                      this.pickAttachment(c);
                    }
                  })
              }
            }
            .width('100%')

            ForEach(this.attachList(), (m: AttachMeta, idx: number) => {
              Row({ space: 8 }) {
                Text(m.name)
                  .fontSize(13)
                  .fontColor($r('app.color.text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text('✕')
                  .fontSize(13)
                  .fontColor($r('app.color.text_hint'))
                  .onClick(() => {
                    this.removeAttach(idx);
                  })
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .borderRadius(8)
              .backgroundColor($r('app.color.chip_off_bg'))
            }, (m: AttachMeta, idx: number) => `at_${idx}_${m.name}`)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(12)
          .backgroundColor($r('app.color.card_bg'))

          // 智能解析（新建态，放表单最底部，与日程页一致）
          if (this.creating) {
            Row({ space: 8 }) {
              TextInput({ text: this.smartInput, placeholder: '⚡ 粘贴整句智能识别，如：明天下午3点开会' })
                .layoutWeight(1)
                .height(40)
                .fontSize(13)
                .backgroundColor(Color.Transparent)
                .placeholderColor($r('app.color.text_hint'))
                .fontColor($r('app.color.text_primary'))
                .onChange((val: string) => {
                  this.smartInput = val;
                })
                .onSubmit(() => {
                  this.applySmartParse();
                })
              Button('智能解析')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.button_text'))
                .backgroundColor($r('app.color.brand'))
                .height(32)
                .borderRadius(8)
                .padding({ left: 10, right: 10 })
                .onClick(() => {
                  this.applySmartParse();
                })
            }
            .width('100%')
            .padding({ left: 10, right: 8, top: 4, bottom: 4 })
            .borderRadius(10)
            .backgroundColor($r('app.color.card_bg'))
            .border({ width: 1, color: $r('app.color.shadow_color') })
          }

          // 删除（编辑态，放表单最底部，与日程页一致）
          if (!this.creating && this.writable) {
            Button('删除待办')
              .width('100%')
              .height(44)
              .borderRadius(12)
              .fontSize(15)
              .fontColor($r('app.color.error'))
              .backgroundColor($r('app.color.error_bg'))
              .onClick(() => {
                this.askDelete();
              })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 30 })
        .constraintSize({ minHeight: '100%' })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.Top)
      }
      .width('100%')
      .height('100%')
      .padding({ top: 12 })
      .backgroundColor($r('app.color.page_bg'))
      // ⭐ 沉浸式：背景延伸到状态栏/导航条区域（与 EventEditPage 一致）
      //    只扩绘制范围、不移动子组件 → 状态栏区域同色，不再是割裂的白条
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])

      // ===== 居中弹层（浮在内容之上）=====
      if (this.sheetShow) {
        // 遮罩：半透明，点空白关闭
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#66000000')
          .onClick(() => {
            this.sheetShow = false;
          })
        // 居中卡片
        this.centerDialog()
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /**
   * 居中弹层（自绘覆盖层，不用 bindSheet）。
   *
   * 为什么不用 bindSheet：SDK 的 SheetOptions 没有 position/alignment，
   * 只能从底部弹，无法居中。而用户要求"在中间弹出来更方便"。
   * 本工程既有的 tipsOverlay 也是自绘覆盖层（系统弹层在本环境不可靠），
   * 这里沿用同一套做法。
   */
  @Builder
  centerDialog() {
    if (this.sheetMode === 'parent') {
      this.parentDialog()
    } else if (this.sheetMode === 'customRepeat') {
      Column() {
        CustomRruleSheet({
          initRrule: this.recur,
          anchorMs: this.hasStart && this.startMs > 0 ? this.startMs : (this.hasDue && this.dueMs > 0 ? this.dueMs : Date.now()),
          isAllDay: this.allDay,
          isTodo: true,
          onCancel: () => {
            this.sheetShow = false;
          },
          onConfirm: (rule: string) => {
            this.recur = IcsUtil.normalizeRruleForAllDay(rule, this.allDay);
            this.sheetShow = false;
          }
        })
      }
      .width('86%')
      .padding(18)
      .borderRadius(16)
      .backgroundColor($r('app.color.card_bg'))
    } else if (this.sheetMode === 'customReminder') {
      this.customReminderSheet()
    } else {
      this.dueDialog()
    }
  }

  private reminderLabel(m: number): string {
    if (m === 0) {
      return '不提醒';
    }
    if (m === -1) {
      return '开始时';
    }
    if (m === 1440) {
      return '提前1天';
    }
    return `提前${m}分钟`;
  }

  @Builder
  reminderChip(minutes: number) {
    Text(this.reminderLabel(minutes))
      .fontSize(12)
      .fontColor(this.reminderActive(minutes)
        ? $r('app.color.button_text') : $r('app.color.text_primary'))
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .borderRadius(14)
      .backgroundColor(this.reminderActive(minutes) ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
      .onClick(() => {
        this.toggleReminder(minutes);
      })
  }

  @Builder
  customReminderChip() {
    Text(this.reminders.some((m: number): boolean => m > 0 && m !== 5 && m !== 1440)
      ? `提前${this.reminders.find((m: number): boolean => m > 0 && m !== 5 && m !== 1440)}分钟`
      : '提前X分钟')
      .fontSize(12)
      .fontColor(this.reminders.some((m: number): boolean => m > 0 && m !== 5 && m !== 1440)
        ? $r('app.color.button_text') : $r('app.color.text_primary'))
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .borderRadius(14)
      .backgroundColor(this.reminders.some((m: number): boolean => m > 0 && m !== 5 && m !== 1440)
        ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
      .onClick(() => {
        const cur = this.reminders.find((m: number): boolean => m > 0 && m !== 5 && m !== 1440);
        this.customReminderInput = cur !== undefined ? String(cur) : String(this.customReminderMinutes);
        this.sheetMode = 'customReminder';
        this.sheetShow = true;
      })
  }

  @Builder
  customReminderSheet() {
    Column({ space: 16 }) {
      Text('自定义提前提醒')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 12 })

      Text('设置在待办开始/到期前多少分钟发出提醒')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .textAlign(TextAlign.Center)

      Row({ space: 10 }) {
        Button('-5')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.chip_off_bg'))
          .width(44)
          .height(40)
          .borderRadius(8)
          .onClick(() => {
            const cur = Math.max(1, (parseInt(this.customReminderInput, 10) || 10) - 5);
            this.customReminderInput = String(cur);
          })

        Row() {
          TextInput({ text: this.customReminderInput })
            .type(InputType.Number)
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .textAlign(TextAlign.Center)
            .width(90)
            .height(40)
            .backgroundColor(Color.Transparent)
            .onChange((val: string) => {
              this.customReminderInput = val;
            })
          Text('分钟')
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .margin({ right: 8 })
        }
        .padding({ left: 4, right: 4 })
        .borderRadius(8)
        .backgroundColor($r('app.color.chip_off_bg'))
        .border({ width: 1, color: $r('app.color.shadow_color') })

        Button('+5')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.chip_off_bg'))
          .width(44)
          .height(40)
          .borderRadius(8)
          .onClick(() => {
            const cur = Math.min(10080, (parseInt(this.customReminderInput, 10) || 10) + 5);
            this.customReminderInput = String(cur);
          })
      }
      .justifyContent(FlexAlign.Center)
      .width('100%')

      Column({ space: 6 }) {
        Text('常用预设')
          .fontSize(12)
          .fontColor($r('app.color.text_hint'))
          .width('100%')
        Flex({ wrap: FlexWrap.Wrap, space: { main: { value: 6, unit: 1 }, cross: { value: 6, unit: 1 } } }) {
          this.quickPresetChip(10, '10分钟')
          this.quickPresetChip(15, '15分钟')
          this.quickPresetChip(20, '20分钟')
          this.quickPresetChip(30, '30分钟')
          this.quickPresetChip(45, '45分钟')
          this.quickPresetChip(120, '2小时')
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      Row({ space: 12 }) {
        if (this.reminders.some((m: number): boolean => m > 0 && m !== 5 && m !== 1440)) {
          Button('移除此项')
            .fontSize(14)
            .fontColor('#E64545')
            .backgroundColor($r('app.color.chip_off_bg'))
            .layoutWeight(1)
            .height(38)
            .borderRadius(19)
            .onClick(() => {
              this.reminders = this.reminders.filter((m: number): boolean => m === -1 || m === 5 || m === 1440);
              this.sheetShow = false;
            })
        } else {
          Button('取消')
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .backgroundColor($r('app.color.chip_off_bg'))
            .layoutWeight(1)
            .height(38)
            .borderRadius(19)
            .onClick(() => {
              this.sheetShow = false;
            })
        }

        Button('确定')
          .fontSize(14)
          .fontColor($r('app.color.button_text'))
          .backgroundColor($r('app.color.brand'))
          .layoutWeight(1)
          .height(38)
          .borderRadius(19)
          .onClick(() => {
            const val = parseInt(this.customReminderInput.trim(), 10);
            if (Number.isNaN(val) || val <= 0 || val > 10080) {
              this.getUIContext().getPromptAction().showToast({ message: '请输入1至10080之间的分钟数' });
              return;
            }
            const list: number[] = this.reminders.filter((m: number): boolean => m === -1 || m === 5 || m === 1440);
            list.push(val);
            this.reminders = list;
            this.customReminderMinutes = val;
            this.sheetShow = false;
            this.getUIContext().getPromptAction().showToast({ message: `已设置提前 ${val} 分钟提醒` });
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 12 })
    }
    .width('86%')
    .padding(18)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
  }

  @Builder
  quickPresetChip(minutes: number, label: string) {
    Text(label)
      .fontSize(12)
      .fontColor((parseInt(this.customReminderInput, 10) === minutes)
        ? $r('app.color.brand') : $r('app.color.text_secondary'))
      .backgroundColor((parseInt(this.customReminderInput, 10) === minutes)
        ? $r('app.color.chip_off_bg') : Color.Transparent)
      .border({
        width: 1,
        color: (parseInt(this.customReminderInput, 10) === minutes)
          ? $r('app.color.brand') : $r('app.color.shadow_color')
      })
      .borderRadius(12)
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      .onClick(() => {
        this.customReminderInput = String(minutes);
      })
  }

  /** 时间选择弹层（居中卡片：日期 + 时间，支持开始时间与截止时间） */
  @Builder
  dueDialog() {
    Column({ space: 10 }) {
      Column({ space: 4 }) {
        Text(this.sheetMode === 'start' ? '选择开始时间' : '选择截止时间')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.fmtDateWithWeek(this.pickDate))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand'))
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ top: 12 })
      Row({ space: 6 }) {
        DatePicker({
          start: new Date(2000, 0, 1),
          end: new Date(2050, 11, 31),
          selected: this.pickDate
        })
          .onDateChange((value: Date) => {
            this.pickDate = value;
          })
          // 滚轮文字显式指定颜色：默认取系统主题色，深色模式下会与弹层底色撞色
          .textStyle({ color: $r('app.color.text_secondary'), font: { size: 14 } })
          .selectedTextStyle({
            color: $r('app.color.text_primary'),
            font: { size: 16, weight: FontWeight.Medium }
          })
          .disappearTextStyle({ color: $r('app.color.text_hint'), font: { size: 14 } })
          .layoutWeight(1)
          .height(210)
        if (!this.allDay) {
          TimePicker({
            selected: new Date(2000, 0, 1, this.pickHour, this.pickMin)
          })
            .onChange((value: TimePickerResult) => {
              this.pickHour = value.hour;
              this.pickMin = value.minute;
            })
            .textStyle({ color: $r('app.color.text_secondary'), font: { size: 14 } })
            .selectedTextStyle({
              color: $r('app.color.text_primary'),
              font: { size: 16, weight: FontWeight.Medium }
            })
            .disappearTextStyle({ color: $r('app.color.text_hint'), font: { size: 14 } })
            .layoutWeight(1)
            .height(210)
        }
      }
      .width('100%')

      Row({ space: 10 }) {
        Button('取消')
          .layoutWeight(1)
          .height(44)
          .borderRadius(12)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.chip_off_bg'))
          .onClick(() => {
            this.sheetShow = false;
          })

        Button('确定')
          .layoutWeight(1)
          .height(44)
          .borderRadius(12)
          .fontSize(15)
          .fontColor($r('app.color.button_text'))
          .backgroundColor($r('app.color.brand'))
          .onClick(() => {
            this.confirmDue();
            this.sheetShow = false;
          })
      }
      .width('100%')
    }
    .width('86%')
    .padding(18)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
  }

  /** 父任务选择弹层（居中卡片） */
  @Builder
  parentDialog() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text('选择父任务')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text('无父任务')
          .fontSize(14)
          .fontColor($r('app.color.brand'))
          .onClick(() => {
            this.parentUid = '';
            this.sheetShow = false;
          })
      }
      .width('100%')
      .padding({ top: 12 })

      if (this.parentCandidates().length === 0) {
        Text('没有可选的顶层任务')
          .fontSize(13)
          .fontColor($r('app.color.text_hint'))
          .padding(20)
      } else {
        List({ space: 6 }) {
          ForEach(this.parentCandidates(), (c: DisplayEvent) => {
            ListItem() {
              Row({ space: 8 }) {
                Text('').width(8).height(8).borderRadius(4).backgroundColor(c.color)
                Text(c.title === '' ? '(无标题待办)' : c.title)
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                if (this.parentUid === c.uid) {
                  Text('✓')
                    .fontSize(14)
                    .fontColor($r('app.color.brand'))
                }
              }
              .width('100%')
              .padding(12)
              .borderRadius(10)
              .backgroundColor($r('app.color.chip_off_bg'))
            }
            .width('100%')
            .onClick(() => {
              this.parentUid = c.uid;
              this.sheetShow = false;
            })
          }, (c: DisplayEvent) => `pc_${c.uid}`)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }

      Button('取消')
        .width('100%')
        .height(44)
        .borderRadius(12)
        .fontSize(15)
        .fontColor($r('app.color.text_primary'))
        .backgroundColor($r('app.color.chip_off_bg'))
        .onClick(() => {
          this.sheetShow = false;
        })
    }
    .width('86%')
    .padding(18)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
  }

  private openTimePicker(mode: string): void {
    const baseMs: number = mode === 'start'
      ? (this.hasStart && this.startMs > 0 ? this.startMs : Date.now())
      : (this.hasDue && this.dueMs > 0 ? this.dueMs : Date.now());
    const d = new Date(baseMs);
    this.pickDate = new Date(d.getFullYear(), d.getMonth(), d.getDate());
    this.pickHour = d.getHours();
    this.pickMin = d.getMinutes();
    this.sheetMode = mode;
    this.sheetShow = true;
  }

  /** 确认开始/截止时间：把滚轮值合成毫秒并保持合理先后顺序 */
  private confirmDue(): void {
    const d: Date = this.pickDate;
    const h: number = this.allDay ? 0 : this.pickHour;
    const m: number = this.allDay ? 0 : this.pickMin;
    const picked: number = new Date(d.getFullYear(), d.getMonth(), d.getDate(), h, m).getTime();
    if (this.sheetMode === 'start') {
      this.startMs = picked;
      this.hasStart = true;
      if (this.hasDue && this.dueMs < this.startMs) {
        this.dueMs = this.allDay ? picked + 86399999 : picked + 3600000;
      }
    } else {
      this.dueMs = this.allDay ? picked + 86399999 : picked;
      this.hasDue = true;
      if (this.hasStart && this.dueMs < this.startMs) {
        this.startMs = this.allDay ? picked : (picked >= 3600000 ? picked - 3600000 : picked);
      }
    }
  }

  /** 字段小标题 */
  @Builder
  formLabel(txt: string) {
    Text(txt)
      .fontSize(13)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .textAlign(TextAlign.Start)
  }
}
