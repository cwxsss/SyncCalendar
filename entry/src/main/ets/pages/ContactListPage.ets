import { ContactSearch } from '../common/ContactSearch';
// entry/src/main/ets/pages/ContactListPage.ets
// 联系人列表：展示 CardDAV 同步下来的联系人，支持搜索、同步、进入详情
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { DavAccount, AccountStore, TYPE_CARDDAV } from '../common/AccountStore';
import { ContactDb, ContactRow } from '../common/ContactDb';
import { ContactService, ContactSyncResult } from '../common/ContactService';
import { VCardPhone, VCardEmail, VCardUtil } from '../common/VCardUtil';
import { DavClient } from '../common/DavClient';
import { LogUtil } from '../common/LogUtil';
import { ScreenKeeper } from '../common/ScreenKeeper';
import { SyncHistory } from '../common/SyncHistory';
import { ContactFavorites } from '../common/ContactFavorites';

// 加载时解析一次，搜索和渲染都使用实际值，避免匹配到类型标签。
class ContactItem {
  id: number;
  displayName: string;
  subtitle: string;
  searchText: string;
  initial: string;
  bookKey: string;
  favorite: boolean;

  constructor(row: ContactRow, favorite: boolean = false) {
    this.id = row.id;
    this.bookKey = row.bookKey;
    this.favorite = favorite;
    this.displayName = row.displayName;
    const phones = ContactDb.parsePhonesOf(row.phonesJson).map((p: VCardPhone): string => p.value);
    const emails = ContactDb.parseEmailsOf(row.emailsJson).map((e: VCardEmail): string => e.value);
    this.subtitle = phones.length > 0 ? phones[0] : (row.org || emails[0] || '');
    const spelling = ContactSearch.spelling(row.displayName.trim());
    this.initial = /^[a-z]/i.test(spelling) ? spelling.charAt(0).toUpperCase() : '#';
    this.searchText = [row.displayName, row.org, spelling].concat(phones, emails).join('\n').toLowerCase();
  }
}

class ContactAccountOption {
  key: string;
  label: string;

  constructor(key: string, label: string) {
    this.key = key;
    this.label = label;
  }
}

@Entry
@Component
struct ContactListPage {
  @State rows: ContactItem[] = [];
  @State keyword: string = '';
  @State syncing: boolean = false;
  @State statusMsg: string = '';
  @State noAccount: boolean = false;
  @State totalCount: number = 0;
  @State accountFilter: string = '';
  @State accountOptions: ContactAccountOption[] = [];
  @State initialFilter: string = '';
  @State favoriteOnly: boolean = false;

  onPageShow(): void {
    // 从详情页返回后刷新（可能编辑或删除了）
    const retry = AppStorage.get<string>('retryContactAccount');
    this.reload().then(() => {
      if (retry !== undefined && retry !== '') {
        this.doSync();
      }
    });
  }

  private async reload(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    LogUtil.init(ctx);
    try {
      const accounts: DavAccount[] = await AccountStore.loadAll(ctx);
      const cardAccounts: DavAccount[] = accounts.filter((a: DavAccount): boolean =>
        a.type === TYPE_CARDDAV);
      const options: ContactAccountOption[] = [];
      for (const account of cardAccounts) {
        for (let i = 0; i < account.calendarHrefs.length; i++) {
          const key = DavClient.normalizeHref(account.calendarHrefs[i]);
          const label = account.name !== '' ? account.name : '通讯录';
          if (!options.some((o: ContactAccountOption): boolean => o.key === key)) {
            options.push(new ContactAccountOption(key,
              account.calendarNames[i] !== undefined && account.calendarNames[i] !== ''
                ? label + ' · ' + account.calendarNames[i] : label));
          }
        }
      }
      this.accountOptions = options;
      if (!options.some((o: ContactAccountOption) => o.key === this.accountFilter)) { this.accountFilter = ''; }
      this.noAccount = cardAccounts.length === 0;
      const favoriteIds = await ContactFavorites.read(ctx);
      this.rows = (await ContactDb.listAll(ctx)).map((row: ContactRow): ContactItem =>
        new ContactItem(row, favoriteIds.includes(String(row.id))));
      this.totalCount = this.rows.length;
      if (this.totalCount <= 8 || !this.initials().includes(this.initialFilter)) { this.initialFilter = ''; }
      if (this.noAccount) {
        this.statusMsg = '';
      } else if (this.rows.length === 0) {
        this.statusMsg = '点右上角「同步」拉取联系人';
      } else {
        let latest = '';
        for (const account of cardAccounts) {
          if (account.lastSyncTime > latest) {
            latest = account.lastSyncTime;
          }
        }
        this.statusMsg = latest === '' ? '' : `上次同步 ${latest}`;
      }
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`加载联系人失败：${e.message}`);
      this.statusMsg = `加载失败：${e.message}`;
    }
  }

  private filtered(): ContactItem[] {
    const k: string = this.keyword.trim().toLowerCase();
    return this.rows.filter((r: ContactItem): boolean =>
      (this.accountFilter === '' || r.bookKey === this.accountFilter) &&
      (this.initialFilter === '' || this.initialOf(r) === this.initialFilter) &&
      (!this.favoriteOnly || r.favorite) &&
      (k === '' || r.searchText.includes(k)));
  }

  private async doSync(): Promise<void> {
    if (this.syncing) {
      return;
    }
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    this.syncing = true;
    this.statusMsg = '正在同步…';
    const uiCtx = ctx as common.UIAbilityContext;
    // 同步期间保持屏幕常亮（与日历同步一致，熄屏会挂起进程）
    await ScreenKeeper.acquire(uiCtx);
    try {
      const accounts: DavAccount[] = await AccountStore.loadAll(ctx);
      const cardAccounts: DavAccount[] = accounts.filter((a: DavAccount): boolean =>
        a.type === TYPE_CARDDAV);
      if (cardAccounts.length === 0) {
        this.statusMsg = '还没有 CardDAV 通讯录账号，请先在账号页添加';
        this.syncing = false;
        await ScreenKeeper.release(uiCtx);
        return;
      }
      // 先探测本构建有没有"写系统通讯录"的能力：
      //   unsupported = 清单里没声明 system_basic 的通讯录权限（默认构建就是这样）
      //   denied      = 声明了但用户还没同意 → 可以申请
      //   granted     = 已授权
      let cap: string = await ContactService.detectContactCapability(ctx);
      let writeSystem: boolean = (cap === 'granted');
      if (cap === 'denied') {
        writeSystem = await ContactService.requestContactPermission(ctx);
      }
      const retryId: string | undefined = AppStorage.get<string>('retryContactAccount');
      if (retryId !== undefined && retryId !== '') {
        AppStorage.setOrCreate<string>('retryContactAccount', '');
      }
      const syncAccounts: DavAccount[] = retryId !== undefined && retryId !== ''
        ? cardAccounts.filter((a: DavAccount): boolean => a.id === retryId)
        : cardAccounts;
      if (syncAccounts.length === 0) {
        this.statusMsg = '找不到需要重试的通讯录账号，请重新同步';
        await ScreenKeeper.release(uiCtx);
        this.syncing = false;
        return;
      }
      let total: number = 0;
      let failMsg: string = '';
      let pushedUp: number = 0;
      let conflicts: number = 0;
      for (const acc of syncAccounts) {
        LogUtil.write(`开始同步 CardDAV 账号「${acc.name}」（写系统通讯录=${writeSystem}）`);
        const r: ContactSyncResult = await ContactService.syncAccount(ctx, acc, writeSystem);
        if (r.ok) {
          acc.lastSyncTime = this.formatNow();
          await AccountStore.recordSyncTimes(ctx, [acc]);
        }
        if (!r.ok) {
          failMsg = r.message;
        }
        await SyncHistory.record(ctx, acc.id,
          r.ok ? '同步完成' : SyncHistory.explain(r.message));
        total += r.total;
        pushedUp += r.pushedUp;
        conflicts += r.conflicts;
      }
      const favoriteIds = await ContactFavorites.read(ctx);
      this.rows = (await ContactDb.listAll(ctx)).map((row: ContactRow): ContactItem =>
        new ContactItem(row, favoriteIds.includes(String(row.id))));
      this.totalCount = this.rows.length;
      if (this.totalCount <= 8 || !this.initials().includes(this.initialFilter)) { this.initialFilter = ''; }
      // 反向同步的补充说明（有才拼，避免平时文案变长）
      let extra: string = '';
      if (pushedUp > 0) {
        extra += `；已上传 ${pushedUp} 条`;
      }
      if (conflicts > 0) {
        extra += `；${conflicts} 条存在同步冲突，请检查`;
      }
      if (failMsg !== '') {
        this.statusMsg = failMsg + extra;
      } else if (writeSystem) {
        this.statusMsg = `同步完成，共 ${this.rows.length} 位联系人（已写入手机通讯录）${extra}`;
      } else if (cap === 'unsupported') {
        this.statusMsg = `同步完成，共 ${this.rows.length} 位联系人。\n`
          + '当前版本仅在本应用内查看（写入手机通讯录需要系统级权限，本版本未包含）';
      } else {
        this.statusMsg = `同步完成，共 ${this.rows.length} 位联系人（未授予通讯录权限，仅本应用内可见）`;
      }
      LogUtil.write(`联系人同步结束：${this.statusMsg}`);
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`联系人同步异常：${e.message}`);
      this.statusMsg = `同步失败：${e.message}`;
    }
    await ScreenKeeper.release(uiCtx);
    this.syncing = false;
  }

  private formatNow(): string {
    const d = new Date();
    const pad = (n: number): string => n < 10 ? '0' + n : String(n);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} `
      + `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  private async exportVcf(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined || this.rows.length === 0) {
      return;
    }
    try {
      const visibleIds = new Set<number>(this.filtered().map((r: ContactItem) => r.id));
      const rows = (await ContactDb.listAll(ctx)).filter((row: ContactRow) => visibleIds.has(row.id));
      if (rows.length === 0) { this.statusMsg = '当前没有可导出的联系人'; return; }
      const raw = rows.map((row: ContactRow): string =>
        row.raw !== '' && !row.dirty ? row.raw : VCardUtil.build(ContactDb.toModel(row), row.uid)).join('\r\n');
      const view = new picker.DocumentViewPicker(ctx);
      const uris = await view.save({ newFileNames: ['联系人.vcf'], fileSuffixChoices: ['vCard|.vcf'] });
      if (uris.length === 0) {
        return;
      }
      const file = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try { fs.writeSync(file.fd, raw); } finally { fs.closeSync(file.fd); }
      this.getUIContext().getPromptAction().showToast({ message: `已导出 ${rows.length} 位联系人` });
    } catch (err) {
      LogUtil.write(`导出联系人失败：${(err as Error).message}`);
      this.statusMsg = '导出失败，请重试';
    }
  }

  private async importVcf(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined || this.accountOptions.length === 0) {
      this.statusMsg = '请先添加 CardDAV 地址簿';
      return;
    }
    if (this.accountOptions.length > 1 && this.accountFilter === '') {
      this.statusMsg = '请先选择要导入的地址簿';
      return;
    }
    try {
      const view = new picker.DocumentViewPicker(ctx);
      const uris = await view.select({ maxSelectNumber: 1, fileSuffixFilters: ['vCard|.vcf,.vcard'] });
      if (uris.length === 0) {
        return;
      }
      const file = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      let raw = '';
      try {
        const stat = fs.statSync(file.fd);
        if (stat.size > 5 * 1024 * 1024) {
          this.statusMsg = 'VCF 文件不能超过 5MB';
          return;
        }
        const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
        const size = fs.readSync(file.fd, buffer);
        if (size !== stat.size) { this.statusMsg = '文件读取不完整，请重试'; return; }
        raw = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buffer));
      } finally { fs.closeSync(file.fd); }
      const cards = raw.match(/BEGIN:VCARD[\s\S]*?END:VCARD/gi) ?? [];
      let imported = 0;
      let skipped = 0;
      const target = this.accountFilter !== '' ? this.accountFilter : this.accountOptions[0].key;
      const account = (await AccountStore.loadAll(ctx)).find((a: DavAccount): boolean =>
        a.type === TYPE_CARDDAV && a.calendarHrefs.some((href: string): boolean => DavClient.normalizeHref(href) === target));
      if (account === undefined) {
        this.statusMsg = '找不到可用的 CardDAV 地址簿';
        return;
      }
      for (const card of cards) {
        const contact = VCardUtil.parse(card);
        if (contact === null || contact.displayName.trim() === '') {
          continue;
        }
        if (contact.uid === '') {
          contact.uid = 'import-' + Date.now().toString(36) + '-' + imported;
        }
        // 同 UID 的远端联系人不自动覆盖，避免导入文件悄悄改掉同步数据。
        if (await ContactDb.findByUid(ctx, target, contact.uid) !== null) {
          skipped++;
          continue;
        }
        contact.href = '';
        contact.etag = '';
        await ContactDb.upsert(ctx, contact, target, '', null);
        imported++;
      }
      await this.reload();
      this.getUIContext().getPromptAction().showToast({
        message: skipped > 0 ? `已导入 ${imported} 位，跳过 ${skipped} 位重复联系人` : `已导入 ${imported} 位联系人`
      });
    } catch (err) {
      LogUtil.write(`导入联系人失败：${(err as Error).message}`);
      this.statusMsg = '导入失败，请确认文件是 VCF 格式';
    }
  }

  private initialOf(r: ContactItem): string {
    return r.initial;
  }

  private initials(): string[] {
    const values: string[] = [];
    for (const row of this.rows) {
      const value = this.initialOf(row);
      if (!values.includes(value)) {
        values.push(value);
      }
    }
    values.sort((a: string, b: string): number => a.localeCompare(b, 'zh'));
    return values;
  }

  @Builder
  contactRow(r: ContactItem) {
    Row({ space: 12 }) {
      // 头像占位：姓名首字
      Text(r.displayName.trim().charAt(0) || '#')
        .width(42)
        .height(42)
        .borderRadius(21)
        .backgroundColor($r('app.color.brand'))
        .fontColor(Color.White)
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .textAlign(TextAlign.Center)

      Column({ space: 3 }) {
        Text(r.displayName === '' ? '(未命名)' : r.displayName)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .fontWeight(FontWeight.Medium)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (r.subtitle !== '') {
          Text(r.subtitle)
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Text('›')
        .fontSize(18)
        .fontColor($r('app.color.text_hint'))
      if (r.favorite) {
        Text('★')
          .fontSize(16)
          .fontColor($r('app.color.brand'))
      }
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .borderRadius(12)
    .backgroundColor($r('app.color.card_bg'))
    .onClick(() => {
      AppStorage.setOrCreate<number>('pendingContactId', r.id);
      this.getUIContext().getRouter().pushUrl({ url: 'pages/ContactDetailPage' });
    })
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 6 }) {
        Row({ space: 6 }) {
          Text('←')
            .fontSize(18)
            .fontColor($r('app.color.brand'))
          Text('返回')
            .fontSize(16)
            .fontColor($r('app.color.brand'))
        }
        .height(44)
        .padding({ right: 10 })
        .accessibilityGroup(true)
        .accessibilityText('返回')
        .onClick(() => {
          this.getUIContext().getRouter().back();
        })
        Blank()
        if (!this.noAccount) {
          Text('导入').height(44).enabled(!this.syncing)
            .fontSize(14)
            .fontColor($r('app.color.brand'))
            .margin({ right: 10 })
            .onClick(() => this.importVcf())
          Text('导出').height(44)
            .fontSize(14)
            .fontColor(this.rows.length === 0 ? $r('app.color.text_hint') : $r('app.color.brand'))
            .margin({ right: 10 })
            .onClick(() => {
              if (this.rows.length > 0) {
                this.exportVcf();
              }
            })
        }
        if (!this.noAccount) {
          Text('新建').height(44)
            .fontSize(15)
            .fontColor($r('app.color.brand'))
            .margin({ right: 14 })
            .onClick(() => {
              AppStorage.setOrCreate<string>('newContactBook', this.accountFilter);
              this.getUIContext().getRouter().pushUrl({ url: 'pages/ContactCreatePage' });
            })
        }
        if (!this.noAccount) {
          Text(this.syncing ? '同步中…' : '同步').height(44)
            .fontSize(15)
            .fontColor(this.syncing ? $r('app.color.text_hint') : $r('app.color.brand'))
            .onClick(() => {
              if (!this.syncing) {
                this.doSync();
              }
            })
        }
      }
      .width('100%')

      Column({ space: 4 }) {
        Text('联系人')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
        Text(this.totalCount > 0 ? `共 ${this.totalCount} 位` : '通讯录同步')
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')

      if (this.rows.length > 0) {
        Row({ space: 6 }) {
          TextInput({ text: this.keyword, placeholder: '姓名、拼音、公司、电话或邮箱' })
            .height(42)
            .fontSize(15)
            .backgroundColor($r('app.color.input_bg'))
            .borderRadius(10)
            .padding({ left: 12, right: 12 })
            .layoutWeight(1)
            .onChange((v: string) => {
              this.keyword = v;
            })
          if (this.keyword !== '') {
            Text('清除')
              .fontSize(13)
              .fontColor($r('app.color.brand'))
              .padding({ left: 8, right: 8 })
              .onClick(() => {
                this.keyword = '';
              })
          }
        }
        .width('100%')
      }

      if (this.accountOptions.length > 1) {
        Scroll() {
          Row({ space: 8 }) {
            Text('全部')
              .fontSize(13)
              .fontColor(this.accountFilter === '' ? Color.White : $r('app.color.brand'))
              .backgroundColor(this.accountFilter === '' ? $r('app.color.brand') : $r('app.color.card_bg'))
              .padding({ left: 12, right: 12, top: 7, bottom: 7 })
              .borderRadius(14)
              .onClick(() => this.accountFilter = '')
            ForEach(this.accountOptions, (option: ContactAccountOption) => {
              Text(option.label)
                .fontSize(13)
                .fontColor(this.accountFilter === option.key ? Color.White : $r('app.color.brand'))
                .backgroundColor(this.accountFilter === option.key ? $r('app.color.brand') : $r('app.color.card_bg'))
                .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                .borderRadius(14)
                .onClick(() => this.accountFilter = option.key)
            }, (option: ContactAccountOption) => option.key)
          }
        }
        .width('100%').scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
      }

      if (this.rows.length > 8) {
        Scroll() {
          Row({ space: 4 }) {
            Text('全部')
              .fontSize(12)
              .fontColor(this.initialFilter === '' ? Color.White : $r('app.color.brand'))
              .backgroundColor(this.initialFilter === '' ? $r('app.color.brand') : $r('app.color.card_bg'))
              .padding({ left: 8, right: 8, top: 5, bottom: 5 })
              .borderRadius(12)
              .onClick(() => this.initialFilter = '')
            ForEach(this.initials(), (initial: string) => {
              Text(initial)
                .fontSize(12)
                .fontColor(this.initialFilter === initial ? Color.White : $r('app.color.brand'))
                .backgroundColor(this.initialFilter === initial ? $r('app.color.brand') : $r('app.color.card_bg'))
                .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                .borderRadius(12)
                .onClick(() => this.initialFilter = initial)
            }, (initial: string) => initial)
          }
        }
        .width('100%').scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
      }

      if (this.favoriteOnly || this.rows.some((row: ContactItem): boolean => row.favorite)) {
        Text(this.favoriteOnly ? '显示全部联系人' : '只看收藏')
          .fontSize(13)
          .fontColor($r('app.color.brand'))
          .onClick(() => this.favoriteOnly = !this.favoriteOnly)
      }

      if (this.statusMsg !== '') {
        Text(this.statusMsg)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding(10)
          .borderRadius(10)
          .backgroundColor($r('app.color.card_bg'))
      }

      if (this.noAccount) {
        Column({ space: 8 }) {
          Text('还没有 CardDAV 通讯录账号')
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
          Text('添加地址簿后，即可在这里查看和同步联系人')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
          Button('去添加')
            .fontSize(15)
            .height(40)
            .onClick(() => {
              AppStorage.setOrCreate<string>('pendingAccountType', TYPE_CARDDAV);
              this.getUIContext().getRouter().pushUrl({ url: 'pages/AddAccountPage' });
            })
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding(16)
        .borderRadius(14)
        .backgroundColor($r('app.color.card_bg'))
      }

      Scroll() {
        Column({ space: 6 }) {
          if (this.rows.length > 0 && this.filtered().length === 0) {
            Column({ space: 8 }) {
              Text('没有找到匹配的联系人')
                .fontSize(15)
                .fontColor($r('app.color.text_secondary'))
              Text('试试姓名、公司、电话号码或邮箱')
                .fontSize(13)
                .fontColor($r('app.color.text_hint'))
            }
            .width('100%')
            .padding(32)
          }
          ForEach(this.filtered(), (r: ContactItem) => {
            this.contactRow(r)
          }, (r: ContactItem) => JSON.stringify([String(r.id), r.displayName, r.subtitle, String(r.favorite)]))
        }
        .width('100%')
        .padding({ bottom: 20 })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 12 })
    .backgroundColor($r('app.color.page_bg'))
  }
}
