// 新建联系人：保存到选中的 CardDAV 地址簿并立即尝试推送服务器。
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { DavAccount, AccountStore, TYPE_CARDDAV } from '../common/AccountStore';
import { ContactDb } from '../common/ContactDb';
import { ContactService } from '../common/ContactService';
import { DavClient } from '../common/DavClient';
import { VCardContact, VCardPhone, VCardEmail } from '../common/VCardUtil';
import { LogUtil } from '../common/LogUtil';

@Entry
@Component
struct ContactCreatePage {
  @State name: string = '';
  @State phones: string = '';
  @State emails: string = '';
  @State org: string = '';
  @State note: string = '';
  @State saving: boolean = false;
  @State statusMsg: string = '';
  @State bookChoices: string[] = [];
  @State bookHrefs: string[] = [];
  @State bookIndex: number = 0;

  private draftKey(): string {
    return JSON.stringify([this.name, this.phones, this.emails, this.org, this.note]);
  }

  onBackPress(): boolean {
    if (this.saving) {
      return true;
    }
    if (this.draftKey() === '["","","","",""]') {
      return false;
    }
    this.getUIContext().showAlertDialog({
      title: '放弃未保存的联系人？',
      message: '当前内容尚未保存，确定退出吗？',
      primaryButton: { value: '继续编辑', action: () => {} },
      secondaryButton: { value: '放弃', action: () => this.getUIContext().getRouter().back() }
    });
    return true;
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext();
    if (ctx !== undefined) {
      AccountStore.loadAll(ctx).then((accounts: DavAccount[]) => {
        const choices: string[] = [];
        const hrefs: string[] = [];
        for (const account of accounts) {
          if (account.type !== TYPE_CARDDAV) {
            continue;
          }
          for (let i = 0; i < account.calendarHrefs.length; i++) {
            hrefs.push(account.calendarHrefs[i]);
            choices.push((account.name === '' ? '通讯录' : account.name) +
              (account.calendarNames[i] === undefined || account.calendarNames[i] === ''
                ? '' : ' · ' + account.calendarNames[i]));
          }
        }
        this.bookHrefs = hrefs;
        this.bookChoices = choices;
        const key = AppStorage.get<string>('newContactBook') ?? '';
        this.bookIndex = Math.max(0, hrefs.findIndex((h: string) => DavClient.normalizeHref(h) === key));
      });
    }
  }

  private async save(): Promise<void> {
    if (this.saving) {
      return;
    }
    const name = this.name.trim();
    if (name === '') {
      this.statusMsg = '姓名不能为空';
      return;
    }
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    this.saving = true;
    this.statusMsg = '正在保存…';
    try {
      const accounts: DavAccount[] = await AccountStore.loadAll(ctx);
      const href = this.bookHrefs[this.bookIndex];
      if (href === undefined || href === '') {
        this.statusMsg = '还没有可用的 CardDAV 地址簿';
        return;
      }
      const bookHref = href;
      const bookKey = DavClient.normalizeHref(bookHref);
      const uid = 'local-' + Date.now().toString(36);
      const c = new VCardContact();
      c.uid = uid;
      c.bookHref = bookHref;
      c.displayName = name;
      c.org = this.org.trim();
      c.note = this.note.trim();
      for (const value of this.phones.split('\n').map((v: string): string => v.trim())) {
        if (value !== '') {
          const phone = new VCardPhone();
          phone.value = value;
          c.phones.push(phone);
        }
      }
      for (const value of this.emails.split('\n').map((v: string): string => v.trim())) {
        if (value !== '') {
          const email = new VCardEmail();
          email.value = value;
          c.emails.push(email);
        }
      }
      c.raw = '';
      await ContactDb.upsert(ctx, c, bookKey, '', null);
      const row = await ContactDb.findByUid(ctx, bookKey, uid);
      if (row === null) {
        this.statusMsg = '本地保存失败';
        return;
      }
      const pushed = await ContactService.pushContact(ctx, row.id);
      AppStorage.setOrCreate<number>('pendingContactId', row.id);
      this.getUIContext().getPromptAction().showToast({
        message: pushed ? '联系人已保存并同步' : '已保存到本地，服务器同步待重试'
      });
      this.getUIContext().getRouter().back();
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write(`新建联系人失败：${e.message}`);
      this.statusMsg = `保存失败：${e.message}`;
    } finally {
      this.saving = false;
    }
  }

  build() {
    Column({ space: 14 }) {
      Row({ space: 6 }) {
        Text('←').fontSize(18).fontColor($r('app.color.brand'))
        Text('返回').fontSize(16).fontColor($r('app.color.brand'))
      }
      .height(44)
      .width('100%')
      .accessibilityGroup(true)
      .accessibilityText('返回')
      .onClick(() => {
        if (!this.onBackPress()) {
          this.getUIContext().getRouter().back();
        }
      })
      Text('新建联系人').fontSize(26).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary')).width('100%')
      if (this.bookChoices.length > 1) {
        Select(this.bookChoices.map((value: string): SelectOption => ({ value })) as SelectOption[])
          .selected(this.bookIndex)
          .value(this.bookChoices[this.bookIndex])
          .onSelect((index: number) => this.bookIndex = index)
          .width('100%')
      }
      Scroll() {
        Column({ space: 12 }) {
          this.input('姓名', this.name, '必填', (v: string) => this.name = v)
          this.input('公司', this.org, '选填', (v: string) => this.org = v)
          this.area('电话', this.phones, '每行一个号码', (v: string) => this.phones = v)
          this.area('邮箱', this.emails, '每行一个邮箱', (v: string) => this.emails = v)
          this.area('备注', this.note, '选填', (v: string) => this.note = v)
          if (this.statusMsg !== '') {
            Text(this.statusMsg).fontSize(13).fontColor($r('app.color.text_secondary'))
              .width('100%').padding(10)
          }
          Button(this.saving ? '保存中…' : '保存').width('100%').height(46)
            .enabled(!this.saving).onClick(() => this.save())
        }
        .width('100%').padding({ bottom: 30 })
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)
    }
    .width('100%').height('100%').padding({ left: 16, right: 16, top: 12 })
    .backgroundColor($r('app.color.page_bg'))
  }

  @Builder input(label: string, value: string, hint: string, change: (v: string) => void) {
    Column({ space: 4 }) {
      Text(label).fontSize(13).fontColor($r('app.color.text_secondary'))
      TextInput({ text: value, placeholder: hint }).height(42).fontSize(15)
        .backgroundColor($r('app.color.input_bg')).borderRadius(10)
        .padding({ left: 12, right: 12 }).onChange(change)
    }.alignItems(HorizontalAlign.Start).width('100%')
  }

  @Builder area(label: string, value: string, hint: string, change: (v: string) => void) {
    Column({ space: 4 }) {
      Text(label).fontSize(13).fontColor($r('app.color.text_secondary'))
      TextArea({ text: value, placeholder: hint }).height(label === '备注' ? 90 : 70)
        .fontSize(15).backgroundColor($r('app.color.input_bg')).borderRadius(10)
        .padding({ left: 12, right: 12, top: 8, bottom: 8 }).onChange(change)
    }.alignItems(HorizontalAlign.Start).width('100%')
  }
}
