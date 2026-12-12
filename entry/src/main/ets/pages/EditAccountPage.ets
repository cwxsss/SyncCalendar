// entry/src/main/ets/pages/EditAccountPage.ets
// 编辑账号：查看/重选该账号下的日历本、修改账户名
// 保存后清理失效日历本的本地数据，并触发一次重新同步
//
// ⚠️ 取消勾选某个日历本会改变**后面所有本的序号**（calKey = accId_序号）。因此保存时还要检查：
//    被取消的那个本是不是「系统日历 → CalDAV」的备份目标 —— 是的话当场把该功能关闭，
//    否则用户会以为备份还在工作，实际却可能把系统日程导进别的本（用户实测反馈）。
import { curves, router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { buffer } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { DavAccount, AccountStore } from '../common/AccountStore';
import { DavDiscovery, DiscoverResult } from '../common/DavDiscovery';
import { DavClient, DavCalendarDiscovery, DavCalendarEntry } from '../common/DavClient';
import { EventDb } from '../common/EventDb';
import { AppSettings } from '../common/AppSettings';
import { SyncEngine } from '../common/SyncEngine';
import { BackupTargetCheck, SystemCalendarMirror } from '../common/SystemCalendarMirror';
import { LogUtil } from '../common/LogUtil';

/**
 * 日历本条目（@Observed 使勾选状态变化能刷新 UI）
 */
@Observed
export class EditCalendarItem {
  href: string;
  name: string;
  color: string; // 服务器定义的颜色（calendar-color），可能为空
  /** ⭐ COMP_SET 'event' / 'todo' / 'both' / 'unknown'（见 DavCalendarEntry.comps） */
  comps: string;
  selected: boolean;

  constructor(href: string, name: string, color: string, comps: string = 'unknown') {
    this.href = href;
    this.name = name;
    this.color = color;
    this.comps = comps;
    this.selected = false;
  }

  /** 是否待办本（纯待办或混合） */
  isTodoBook(): boolean {
    return this.comps === 'todo' || this.comps === 'both';
  }

  /** 是否日历本（纯日历、混合、或服务器未声明） */
  isEventBook(): boolean {
    return this.comps === 'event' || this.comps === 'both' || this.comps === 'unknown';
  }
}

/**
 * 路由参数（AppStorage 的兜底通道）
 */
export class EditNavParams {
  accId: string = '';
}

@Entry
@Component
struct EditAccountPage {
  @State accountName: string = '';
  @State serverUrl: string = '';
  @State username: string = '';
  @State calendarList: EditCalendarItem[] = [];
  @State isLoading: boolean = true;
  @State statusMsg: string = '正在获取日历列表…';
  @State statusOk: boolean = false;
  @State isSaving: boolean = false;
  @State selectedCount: number = 0;
  @State allSelected: boolean = false;
  private acc: DavAccount = new DavAccount();
  private found: boolean = false;

  aboutToAppear(): Promise<void> {
    return this.initPage();
  }

  private async initPage(): Promise<void> {
    try {
      // 1) 读取目标账号 id（AppStorage 为主，路由参数兜底）
      let accId: string | undefined = AppStorage.get<string>('pendingEditAccountId');
      if (accId === undefined || accId === '') {
        const rawParams: Object | undefined = this.getUIContext().getRouter().getParams();
        if (rawParams instanceof EditNavParams && rawParams.accId !== '') {
          accId = rawParams.accId;
        }
      }
      console.info(`编辑账号 initPage: accId=${accId ?? '(undefined)'}`);
      if (accId === undefined || accId === '') {
        this.isLoading = false;
        this.statusMsg = '未指定要编辑的账号，请返回账号列表重新点击';
        this.statusOk = false;
        return;
      }
      // 2) 获取应用上下文（getHostContext 过早调用可能为 undefined，getContext 兜底）
      let context: common.Context | undefined = undefined;
      try {
        context = this.getUIContext().getHostContext();
      } catch (err) {
        console.info('getHostContext 异常，使用 getContext 兜底');
      }
      if (context === undefined) {
        context = getContext(this);
      }
      if (context === undefined) {
        this.isLoading = false;
        this.statusMsg = '无法获取应用上下文';
        this.statusOk = false;
        return;
      }
      // 3) 从账号列表里找到该账号
      const accounts: DavAccount[] = await AccountStore.loadAll(context);
      const foundAcc = accounts.find((a: DavAccount): boolean => a.id === accId);
      if (foundAcc === undefined) {
        this.isLoading = false;
        this.statusMsg = `账号不存在（id=${accId}），可能已被删除`;
        this.statusOk = false;
        return;
      }
      this.acc = foundAcc;
      this.found = true;
      this.accountName = foundAcc.name;
      this.serverUrl = foundAcc.serverUrl;
      this.username = foundAcc.username;
      LogUtil.write(`编辑账号 id=${foundAcc.id}：当前已选 ${foundAcc.calendarHrefs.length} 个日历本`);
      for (let i = 0; i < foundAcc.calendarHrefs.length; i++) {
        const nm: string = i < foundAcc.calendarNames.length ? foundAcc.calendarNames[i] : '';
        LogUtil.write(`  已选日历本[${i}]「${nm}」${foundAcc.calendarHrefs[i]}`);
      }
      await this.fetchCalendars();
    } catch (err) {
      const e = err as BusinessError;
      console.error(`编辑账号初始化失败: ${e.code} - ${e.message}`);
      this.isLoading = false;
      this.statusMsg = `页面初始化失败：${e.message}`;
      this.statusOk = false;
    }
  }

  private encodeBasicAuth(): string {
    try {
      return buffer.from(`${this.acc.username}:${this.acc.password}`).toString('base64');
    } catch (err) {
      const e = err as BusinessError;
      console.error(`Base64 编码失败: ${e.message}`);
      return '';
    }
  }

  private async fetchCalendars(): Promise<void> {
    const token: string = this.encodeBasicAuth();
    if (token === '') {
      this.isLoading = false;
      this.statusMsg = '凭据编码失败：请在真机或模拟器上运行';
      this.statusOk = false;
      return;
    }
    // PROPFIND 与解析统一走 DavClient.listCalendars（与「添加账号」页共用同一实现）
    const auth: string = 'Basic ' + token;
    // ⭐ 0.0.7：地址自动发现/智能补全（老账号可能当初填的是 DAV 根或已失效的路径）
    try {
      const resolved: DiscoverResult = await DavDiscovery.resolve(
        this.acc.serverUrl,
        this.acc.username,
        auth,
        async (u: string): Promise<boolean> => {
          const d: DavCalendarDiscovery = await DavClient.listCalendars(u, auth);
          return d.entries !== undefined && d.entries.length > 0;
        });
      if (resolved.ok && resolved.url !== '' && resolved.url !== this.acc.serverUrl) {
        LogUtil.write(`编辑账号：服务地址自动修正 ${this.acc.serverUrl} → ${resolved.url}（${resolved.via}）`);
        this.acc.serverUrl = resolved.url;
      } else if (!resolved.ok && resolved.hint !== '') {
        this.isLoading = false;
        this.statusMsg = resolved.hint;
        this.statusOk = false;
        return;
      }
    } catch (err) {
      LogUtil.write(`编辑账号：地址发现异常，回退原地址 ${(err as BusinessError).message}`);
    }
    try {
      const disc: DavCalendarDiscovery = await DavClient.listCalendars(this.acc.serverUrl, auth);
      this.isLoading = false;
      if (disc.statusCode === 401) {
        this.statusMsg = '服务器拒绝凭据（401）：请检查用户名与密码。若服务器开启了二次验证，请使用「应用密码」';
        this.statusOk = false;
        return;
      }
      if (disc.statusCode !== 207 && disc.statusCode !== 200) {
        this.statusMsg = DavDiscovery.statusHint(disc.statusCode);
        this.statusOk = false;
        return;
      }
      const list: EditCalendarItem[] = disc.entries.map((e: DavCalendarEntry): EditCalendarItem =>
        new EditCalendarItem(e.href, e.displayName, e.color, e.comps));
      if (list.length === 0) {
        LogUtil.write('编辑账号：未发现任何日历本');
        this.statusMsg = DavDiscovery.emptyHint(this.acc.serverUrl, this.acc.username);
        this.statusOk = false;
      } else {
        // 已勾选的日历本按账号当前配置预选
        for (const item of list) {
          item.selected = this.acc.calendarHrefs.includes(item.href);
          LogUtil.write(`编辑账号发现日历本：「${item.name}」${item.href} 颜色=${item.color === '' ? '(无)' : item.color} 预选=${item.selected}`);
        }
        this.calendarList = list;
        this.initialSelection = this.selectionKey();
        this.updateSelectionState();
        this.statusMsg = `该账号共 ${list.length} 个日历本，当前已选 ${this.selectedCount} 个`;
        this.statusOk = true;
      }
    } catch (err) {
      const e = err as BusinessError;
      console.error(`获取日历列表失败: ${e.code} - ${e.message}`);
      this.isLoading = false;
      this.statusMsg = `获取日历列表失败：${e.message}`;
      this.statusOk = false;
    }
  }

  /** 保存：更新账号的日历本选择与名称，清理失效数据，触发重新同步 */
  private async saveSelection(dirtyRemovalConfirmed: boolean = false): Promise<void> {
    if (this.isSaving || !this.found) {
      return;
    }
    if (this.accountName.trim() === '') {
      this.statusMsg = '账户名不能为空';
      this.statusOk = false;
      return;
    }
    const selectedItems: EditCalendarItem[] = this.calendarList.filter((c: EditCalendarItem) => c.selected);
    if (selectedItems.length === 0) {
      this.statusMsg = '请至少勾选一个日历本';
      this.statusOk = false;
      return;
    }
    this.isSaving = true;
    const context = this.getUIContext().getHostContext();
    const leaseId = 'edit-' + Date.now().toString();
    let leased = false;
    try {
      if (context === undefined) {
        this.statusMsg = '无法获取应用上下文';
        this.statusOk = false;
        this.isSaving = false;
        return;
      }
      const accounts: DavAccount[] = await AccountStore.loadAll(context);
      const target = accounts.find((a: DavAccount): boolean => a.id === this.acc.id);
      if (target === undefined) {
        this.statusMsg = '账号不存在，可能已被删除';
        this.statusOk = false;
        this.isSaving = false;
        return;
      }
      // 保存前的旧序号（calKey = accId_序号，序号=勾选顺序）：
      // 服务器上新增日历本后，新本可能插在列表中间导致后续序号整体位移，
      // 若不迁移，已落库的日程会挂错日历本（表现为色块颜色不对）。
      const oldHrefs: string[] = target.calendarHrefs.slice();
      target.name = this.accountName.trim();
      const newHrefs: string[] = selectedItems.map((c: EditCalendarItem): string => c.href);
      target.calendarHrefs = newHrefs;
      target.calendarNames = selectedItems.map((c: EditCalendarItem): string => c.name);
      target.calendarColors = selectedItems.map((c: EditCalendarItem): string => c.color);
      target.calendarComps = selectedItems.map((c: EditCalendarItem): string => c.comps);
      LogUtil.write(`编辑账号保存：id=${target.id}，新勾选 ${selectedItems.length}/${this.calendarList.length} 个日历本`);
      // 按 href 求出「旧序号 → 新序号」，迁移已落库日程到正确的 calKey
      // ⭐ 迁移前必须先删掉被取消勾选日历本的行（按 href）：
      //    序号收窄后，被取消本的旧 calKey 会被前面位移下来的本"接管"，
      //    不先删的话旧行会与新主的行混在同一个 calKey 里（2026-09-29 实测：
      //    服务器删除「读书」后重选，其 988 行混进「轻舟」的 calKey，镜像一直复活幽灵数据）。
      const newHrefSet: Set<string> = new Set<string>();
      for (const c of newHrefs) {
        newHrefSet.add(c);
      }
      const removedHrefs: string[] = [];
      for (const h of oldHrefs) {
        if (!newHrefSet.has(h)) {
          removedHrefs.push(h);
        }
      }
      // 取消勾选会删除本地日程。先保护尚未推送的修改，避免用户误操作造成数据丢失。
      if (removedHrefs.length > 0 && !dirtyRemovalConfirmed) {
        const dirtyCount: number = await EventDb.countDirtyByHrefs(context, target.id, removedHrefs);
        if (dirtyCount > 0) {
          this.isSaving = false;
          this.getUIContext().showAlertDialog({
            title: '删除未同步修改？',
            message: `已取消 ${removedHrefs.length} 个日历本，其中有 ${dirtyCount} 条本地修改尚未同步。继续保存会删除这些修改。`,
            primaryButton: { value: '返回检查', action: () => {} },
            secondaryButton: {
              value: '继续并删除',
              fontColor: $r('app.color.error'),
              action: () => { this.saveSelection(true); }
            }
          });
          return;
        }
      }
      // 先让正在运行的旧轮在安全边界退出，并确认锁已释放，避免它在清理后把取消的本重新写回。
      if (!(await this.stopSyncBeforeSave(target.id))) {
        this.isSaving = false;
        return;
      }
      leased = SyncEngine.acquireProcessLease(context, target.id, leaseId);
      if (!leased) {
        this.statusMsg = '后台同步仍在收尾，请稍后再保存';
        this.statusOk = false;
        return;
      }
      // 与日历本绑定的元数据必须一起移动，旧序号的同步标记不能用于新日历本。
      target.calendarWritable = newHrefs.map((href: string): string =>
        target.calendarWritable[oldHrefs.indexOf(href)] ?? '');
      target.calendarFailCount = newHrefs.map((href: string): number => 0);
      target.calendarNextRetry = newHrefs.map((href: string): number => 0);
      if (JSON.stringify(oldHrefs) !== JSON.stringify(newHrefs)) {
        const tags = await AppSettings.getCalendarCtags(context);
        tags['resume:' + target.id] = '';
        for (let k = 0; k < Math.max(oldHrefs.length, newHrefs.length); k++) {
          tags[target.id + '_' + k.toString()] = '';
        }
        await AppSettings.setCalendarCtags(context, tags);
      }
      if (removedHrefs.length > 0) {
        const pruned: number = await EventDb.pruneByHrefs(context, target.id, removedHrefs);
        LogUtil.write(`编辑账号保存：取消勾选/已失效 ${removedHrefs.length} 个日历本，清理本地日程 ${pruned} 行`);
      }
      // ⭐ 被取消勾选的日历本，其系统日历镜像账户也要一并删掉（否则取消同步后系统日历仍有幽灵账户）。
      //    此时账号配置即将被改写、listBooks 已解析不到它，故用 href 直接算稳定 bookId（与镜像侧同算法）。
      //    ⚠️ 用稳定 bookId 删 —— 不同账号下有同名日历本时，bookId 里带 accId 前缀，绝不会删错。
      for (let oi: number = 0; oi < oldHrefs.length; oi++) {
        const oh: string = oldHrefs[oi];
        if (newHrefSet.has(oh)) {
          continue;
        }
        const bookId: string = SystemCalendarMirror.bookIdOf(target.id, oh, `${target.id}_${oi}`);
        try {
          await SystemCalendarMirror.removeById(context, bookId);
        } catch (err) {
          // 镜像账户删除失败不阻断保存（下次镜像前的孤儿清理还会兜底）
        }
      }
      const remapPairs: Array<[string, string]> = [];
      for (let oi: number = 0; oi < oldHrefs.length; oi++) {
        const oldNorm: string = DavClient.normalizeHref(oldHrefs[oi]);
        let ni: number = -1;
        for (let k: number = 0; k < newHrefs.length; k++) {
          if (DavClient.normalizeHref(newHrefs[k]) === oldNorm) {
            ni = k;
            break;
          }
        }
        if (ni >= 0 && ni !== oi) {
          remapPairs.push([`${target.id}_${oi}`, `${target.id}_${ni}`]);
        }
      }
      if (remapPairs.length > 0) {
        const moved: number = await EventDb.remapCalKeys(context, remapPairs);
        LogUtil.write(`编辑账号保存：日历本序号变动，迁移日程 ${moved} 行（${remapPairs.length} 个日历本）`);
      }
      await AccountStore.updateLatest(context, (latest: DavAccount[]): boolean => {
        const index = latest.findIndex((a: DavAccount): boolean => a.id === target.id);
        if (index < 0) { throw new Error('账号已被删除'); }
        latest[index] = target;
        return true;
      });
      // 重选后 calKey（accId_序号）会变化，清理已取消勾选的日历本数据
      const validKeys: string[] =
        selectedItems.map((c: EditCalendarItem, i: number): string => `${target.id}_${i}`);
      await EventDb.pruneAccountEvents(context, target.id, validKeys);
      AppStorage.setOrCreate<string>('pendingSyncAccountId', target.id);
      // ⭐ 若刚被取消勾选的本正是「系统日历 → CalDAV」的备份目标，**当场**判它失效并关闭备份功能。
      //    不这么做的话，要等下一次同步才会发现目标没了；这期间开关还显示"备份到 CalDAV"，
      //    用户会以为备份仍在正常工作，而实际已经导不进去（或更糟：导进了别的本）。
      const backupCheck: BackupTargetCheck = await SystemCalendarMirror.checkBackupTarget(context);
      this.getUIContext().getPromptAction().showToast({
        message: backupCheck.closed
          ? '原系统日历备份目标已被取消同步，备份功能已自动关闭'
          : `已保存，同步 ${selectedItems.length} 个日历本`
      });
      this.getUIContext().getRouter().back();
    } catch (err) {
      const e = err as BusinessError;
      console.error(`保存失败: ${e.code} - ${e.message}`);
      this.statusMsg = `保存失败：${e.message}`;
      this.statusOk = false;
    } finally {
      if (leased && context !== undefined) {
        SyncEngine.releaseProcessLease(context, this.acc.id, leaseId);
      }
      this.isSaving = false;
    }
  }

  private updateSelectionState(): void {
    const count: number = this.calendarList.filter((c: EditCalendarItem): boolean => c.selected).length;
    this.selectedCount = count;
    this.allSelected = this.calendarList.length > 0 && count === this.calendarList.length;
  }

  private handleItemToggle(item: EditCalendarItem): void {
    // 选中状态已在 EditCalendarRow 内部直接翻转，这里只刷新计数
    this.updateSelectionState();
  }

  private toggleAll(): void {
    const target: boolean = !this.allSelected;
    this.calendarList.forEach((c: EditCalendarItem) => {
      c.selected = target;
    });
    this.updateSelectionState();
  }

  private initialSelection: string = '';

  private selectionKey(): string {
    return JSON.stringify([this.accountName, this.calendarList.filter((item: EditCalendarItem) => item.selected)
      .map((item: EditCalendarItem) => item.href).join('\n')]);
  }

  /** 请求旧轮在安全边界退出，并等待锁释放后再改写账号配置。 */
  private async stopSyncBeforeSave(accId: string): Promise<boolean> {
    SyncEngine.requestStop(accId);
    const deadline: number = Date.now() + 15000;
    while (SyncEngine.isSyncing(accId) && Date.now() < deadline) {
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, 100);
      });
    }
    if (SyncEngine.isSyncing(accId)) {
      this.statusMsg = '同步任务仍在收尾，请稍后再保存，避免覆盖正在写入的数据';
      this.statusOk = false;
      return false;
    }
    return true;
  }

  onBackPress(): boolean {
    if (this.isSaving) { return true; }
    if (!this.initialSelection || this.initialSelection === this.selectionKey()) { return false; }
    this.getUIContext().showAlertDialog({
      title: '放弃修改？', message: '本次修改的名称和勾选范围将不会保存。',
      primaryButton: { value: '继续编辑', action: () => {} },
      secondaryButton: { value: '放弃', action: () => { this.getUIContext().getRouter().back(); } }
    });
    return true;
  }

  build() {
    Column({ space: 14 }) {
      Row({ space: 6 }) {
        Text('←')
          .fontSize(18)
          .fontColor($r('app.color.brand'))
        Text('返回')
          .fontSize(16)
          .fontColor($r('app.color.brand'))
      }
      .width('100%')
      .constraintSize({ minHeight: 44 }).accessibilityGroup(true).accessibilityText('返回')
      .onClick(() => {
        if (!this.onBackPress()) { this.getUIContext().getRouter().back(); }
      })

      Column({ space: 6 }) {
        Text('编辑账号')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.username !== '' ? `${this.serverUrl} · ${this.username}` : this.serverUrl)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')

      Column({ space: 8 }) {
        Row({ space: 4 }) {
          Text('日历账户名称')
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
            .fontWeight(FontWeight.Medium)
          Text('*')
            .fontSize(15)
            .fontColor($r('app.color.error'))
        }
        TextInput({ text: this.accountName, placeholder: '例如：我的群晖日历' })
          .height(46)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_hint'))
          .caretColor($r('app.color.brand'))
          .backgroundColor($r('app.color.input_bg'))
          .borderRadius(10)
          .border({ width: 1.5, color: $r('app.color.brand') })
          .padding({ left: 12, right: 12 })
          .onChange((value: string) => {
            this.accountName = value;
          })
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor($r('app.color.card_bg'))
      .border({ width: 1, color: $r('app.color.shadow_color') })

      Row({ space: 8 }) {
        Text(this.calendarList.length > 0
          ? `已选 ${this.selectedCount} / ${this.calendarList.length}` : ' ')
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
        Blank()
        if (this.calendarList.length > 0) {
          Button(this.allSelected ? '取消全选' : '全选')
            .fontSize(13)
            .fontColor($r('app.color.brand'))
            .backgroundColor(Color.Transparent)
            .border({ width: 1, color: $r('app.color.brand'), radius: 14 })
            .height(30)
            .padding({ left: 14, right: 14 })
            .onClick(() => {
              this.toggleAll();
            })
        }
      }
      .width('100%')

      Scroll() {
        Column({ space: 4 }) {
          if (this.isLoading) {
            Column({ space: 12 }) {
              LoadingProgress()
                .width(36)
                .height(36)
                .color($r('app.color.brand'))
              Text('正在从服务器获取日历列表…')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            .padding(32)
          } else if (this.calendarList.length === 0) {
            Text(this.statusMsg)
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .padding(24)
              .textAlign(TextAlign.Center)
          } else {
            ForEach(this.calendarList, (item: EditCalendarItem) => {
              EditCalendarRow({
                item: item,
                onSelect: (selectedItem: EditCalendarItem): void => {
                  this.handleItemToggle(selectedItem);
                }
              })
              // key 只用 href（稳定标识）：若把选中态也拼进 key，勾选一次就会导致整行销毁重建
            }, (item: EditCalendarItem) => item.href)
          }
        }
        .width('100%')
        .padding(8)
        .constraintSize({ minHeight: '100%' })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.Top)
      .borderRadius(16)
      .backgroundColor($r('app.color.card_bg'))
      .shadow({ radius: 12, color: $r('app.color.shadow_color'), offsetX: 0, offsetY: 4 })

      if (this.statusMsg !== '' && !this.isLoading) {
        Row({ space: 6 }) {
          Text(this.statusOk ? '✓' : '✕')
            .fontSize(14)
            .fontColor(this.statusOk ? $r('app.color.success') : $r('app.color.error'))
          Text(this.statusMsg)
            .fontSize(14)
            .fontColor(this.statusOk ? $r('app.color.success') : $r('app.color.error'))
        }
        .width('100%')
        .padding(12)
        .borderRadius(8)
        .backgroundColor(this.statusOk ? $r('app.color.success_bg') : $r('app.color.error_bg'))
      }

      Button() {
        Text(this.isSaving ? '保存中…' : '保存并同步')
          .fontSize(17)
          .fontColor($r('app.color.button_text'))
          .fontWeight(FontWeight.Medium)
      }
      .width('100%')
      .height(48)
      .borderRadius(24)
      .backgroundColor(this.isSaving ? $r('app.color.brand_disabled') : $r('app.color.brand'))
      .enabled(!this.isSaving && !this.isLoading && this.found)
      .onClick(() => {
        this.saveSelection();
      })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 24, right: 24, top: 16, bottom: 24 })
    .backgroundColor($r('app.color.page_bg'))
    // 沉浸式：背景延伸到状态栏/导航条区域（只扩绘制、不移动子组件）
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * 页面转场：淡入淡出。
   * 不做左右平移 / 上下位移（不调用 .slide() / .translate()），只做透明度变化，
   * 避免单帧直接切换；曲线使用弹簧曲线（springMotion）。
   */
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 300, curve: curves.springMotion(0.35, 0.75) })
      .opacity(0);
    PageTransitionExit({ type: RouteType.None, duration: 250, curve: curves.springMotion(0.35, 0.75) })
      .opacity(0);
  }

}

@Component
struct EditCalendarRow {
  @ObjectLink item: EditCalendarItem;
  onSelect: (item: EditCalendarItem) => void = (selectedItem: EditCalendarItem): void => {};

  build() {
    Row({ space: 12 }) {
      // ⭐ SVG_ICON 类型图标：放在颜色圆点**前面**，
      //    让用户先看清"这本是日历还是待办"，再看它是什么颜色。
      //
      //    用 SVG 而不是字符：字符图标（▦ / ✓）依赖系统字体字形，
      //    笔画粗细与视觉重量不统一，跨设备还可能缺字形变成方框。
      //    这两个 SVG 共用同一套笔触（stroke 2、round 端点、24×24），
      //    渲染成 16vp 时重量一致。
      //
      //    混合本（both）：显示待办图标（它确实能存待办），
      //    但用户看名字/颜色仍能分辨，不必塞两个图标挤在一行。
      Image(this.item.comps === 'todo' || this.item.comps === 'both'
        ? $r('app.media.ic_todo_book')
        : $r('app.media.ic_event_book'))
        .width(16)
        .height(16)
        .objectFit(ImageFit.Contain)
      if (this.item.color !== '') {
        Row().borderRadius(6)
          .width(12)
          .height(12)
          .backgroundColor(this.item.color)
      }
      Text(this.item.name)
        .layoutWeight(1)
        .fontSize(16)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.item.comps === 'todo'
        ? '待办'
        : (this.item.comps === 'both' ? '日历+待办' : (this.item.comps === 'event' ? '日历' : '未声明')))
        .fontSize(11)
        .fontColor($r('app.color.text_secondary'))
        .padding({ left: 4, right: 4, top: 2, bottom: 2 })
        .borderRadius(4)
        .backgroundColor($r('app.color.page_bg'))
      if (this.item.selected) {
        Text('✓')
          .fontSize(14)
          .fontColor($r('app.color.button_text'))
          .width(24)
          .height(24)
          .textAlign(TextAlign.Center)
          .borderRadius(12)
          .backgroundColor($r('app.color.brand'))
      } else {
        Text('')
          .width(24)
          .height(24)
          .borderRadius(12)
          .border({ width: 1.5, color: $r('app.color.text_hint') })
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 14, bottom: 14 })
    .borderRadius(8)
    .onClick(() => {
      // 直接翻转 @ObjectLink 属性，子组件自身即可触发刷新
      this.item.selected = !this.item.selected;
      this.onSelect(this.item);
    })
  }
}
