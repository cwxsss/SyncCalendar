import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

export class SyncRecord {
  account: string = '';
  time: number = 0;
  result: string = '';
}

// 只存账号 ID、时间和分类结果，不记录服务器响应和联系人内容。
export class SyncHistory {
  private static queue: Promise<void> = Promise.resolve();

  static explain(message: string): string {
    if (/401|403|认证|密码|授权/i.test(message)) { return '请检查账号、密码或访问权限'; }
    if (/404|不存在/.test(message)) { return '请检查服务器地址或重新选择同步范围'; }
    if (/5\d\d|服务器异常/.test(message)) { return '服务器暂时不可用'; }
    if (/network|timeout|connect|DNS|网络|超时/i.test(message)) { return '网络异常或连接超时'; }
    return '同步未完成，请重试';
  }

  static async read(ctx: common.Context): Promise<SyncRecord[]> {
    try {
      const store = await preferences.getPreferences(ctx, 'sync_history');
      const rows = JSON.parse(await store.get('recent', '[]') as string) as SyncRecord[];
      return Array.isArray(rows) ? rows : [];
    } catch (_) { return []; }
  }

  static record(ctx: common.Context, account: string, result: string): Promise<void> {
    SyncHistory.queue = SyncHistory.queue.then(async () => {
      const item = new SyncRecord();
      item.account = account;
      item.result = result;
      item.time = Date.now();
      const store = await preferences.getPreferences(ctx, 'sync_history');
      const rows = await SyncHistory.read(ctx);
      rows.unshift(item);
      await store.put('recent', JSON.stringify(rows.slice(0, 32)));
      await store.flush();
    }).catch(() => {});
    return SyncHistory.queue;
  }
}
