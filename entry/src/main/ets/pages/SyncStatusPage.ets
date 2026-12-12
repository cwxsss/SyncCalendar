import { AccountStore, DavAccount, TYPE_CARDDAV } from '../common/AccountStore';
import { EventDb, LocalEvent } from '../common/EventDb';
import { ContactDb, ContactRow } from '../common/ContactDb';
import { DavClient } from '../common/DavClient';
import { SyncHistory, SyncRecord } from '../common/SyncHistory';

@Entry
@Component
struct SyncStatusPage {
  @State accounts: DavAccount[] = [];
  @State history: SyncRecord[] = [];
  @State loading: boolean = true;
  @State error: string = '';
  @State dirty: LocalEvent[] = [];
  @State contacts: ContactRow[] = [];

  onPageShow(): void { this.refresh(); }

  private async refresh(): Promise<void> {
    const ctx = this.getUIContext().getHostContext();
    if (!ctx) { return; }
    this.loading = true;
    this.error = '';
    try {
      this.accounts = await AccountStore.loadAll(ctx);
      this.dirty = await EventDb.getDirty(ctx);
      this.contacts = await ContactDb.listDirty(ctx);
      const records = await SyncHistory.read(ctx);
      this.history = records.filter((r: SyncRecord) => this.accounts.some((a: DavAccount) => a.id === r.account));
    } catch (_) {
      this.error = '读取同步状态失败，请下拉重试';
    } finally { this.loading = false; }
  }

  private pending(a: DavAccount): string {
    if (a.type === TYPE_CARDDAV) {
      const keys = a.calendarHrefs.map((h: string) => DavClient.normalizeHref(h));
      return '联系人 ' + this.contacts.filter((r: ContactRow) => keys.includes(r.bookKey)).length;
    }
    const rows = this.dirty.filter((e: LocalEvent) => e.calKey.startsWith(a.id + '_'));
    const count = rows.filter((e: LocalEvent) => e.kind === 'todo').length;
    return '日程 ' + (rows.length - count) + ' · 待办 ' + count;
  }

  private retry(a: DavAccount): void {
    if (a.type === TYPE_CARDDAV) {
      AppStorage.setOrCreate<string>('retryContactAccount', a.id);
      this.getUIContext().getRouter().pushUrl({ url: 'pages/ContactListPage' });
    } else {
      AppStorage.setOrCreate<string>('pendingSyncAccountId', a.id);
      this.getUIContext().getRouter().back();
    }
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text('← 返回').height(44).fontColor($r('app.color.brand')).onClick(() => {
          this.getUIContext().getRouter().back();
        })
        Blank()
        Text('同步状态').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
      }.width('100%')
      Refresh({ refreshing: $$this.loading }) {
        List({ space: 12 }) {
          if (this.error !== '') {
            ListItem() { Text(this.error).fontColor($r('app.color.error')) }
          } else if (!this.loading) {
            if (this.accounts.length === 0) {
              ListItem() { Text('尚未添加同步账号').fontColor($r('app.color.text_secondary')) }
            }
            ForEach(this.accounts, (a: DavAccount) => {
              ListItem() {
                Column({ space: 6 }) {
                  Row() {
                    Text(a.name).layoutWeight(1).fontSize(16).fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                    Button('立即同步').fontSize(13).onClick(() => { this.retry(a); })
                  }.width('100%')
                  Text('最近成功  ' + (a.lastSyncTime || '暂无记录')).fontSize(13).fontColor($r('app.color.text_secondary'))
                  Text('待上传  ' + this.pending(a)).fontSize(13).fontColor($r('app.color.text_primary'))
                  ForEach(this.history.filter((r: SyncRecord) => r.account === a.id).slice(0, 1), (r: SyncRecord) => {
                    Text(r.result).fontSize(13).fontColor(r.result === '同步完成' ? $r('app.color.brand') : $r('app.color.error'))
                  })
                }.width('100%').alignItems(HorizontalAlign.Start).padding(14).borderRadius(14)
                .backgroundColor($r('app.color.card_bg'))
              }
            })
            ListItem() { Text('最近同步记录').fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary')) }
            if (this.history.length === 0) {
              ListItem() { Text('暂无记录').fontColor($r('app.color.text_hint')) }
            }
            ForEach(this.history, (r: SyncRecord) => {
              ListItem() {
                Column({ space: 3 }) {
                  Text((this.accounts.find((a: DavAccount) => a.id === r.account)?.name ?? '') + ' · ' + r.result)
                    .fontSize(14).fontColor($r('app.color.text_primary'))
                  Text(new Date(r.time).toLocaleString()).fontSize(12).fontColor($r('app.color.text_secondary'))
                }.alignItems(HorizontalAlign.Start)
              }
            })
          }
        }.width('100%').height('100%')
      }.layoutWeight(1).onRefreshing(() => { this.refresh(); })
    }.width('100%').height('100%').padding(16).backgroundColor($r('app.color.page_bg'))
  }
}
