import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

// 收藏只保存本地联系人 ID，不改变 CardDAV 数据结构，也不会上传到服务器。
export class ContactFavorites {
  private static readonly STORE: string = 'contact_preferences';

  static async read(context: common.Context): Promise<string[]> {
    try {
      const p = await preferences.getPreferences(context, ContactFavorites.STORE);
      return JSON.parse(await p.get('favorites', '[]') as string) as string[];
    } catch (_) {
      return [];
    }
  }

  static async has(context: common.Context, id: number): Promise<boolean> {
    return (await ContactFavorites.read(context)).includes(String(id));
  }

  static async toggle(context: common.Context, id: number): Promise<boolean> {
    const p = await preferences.getPreferences(context, ContactFavorites.STORE);
    const list = await ContactFavorites.read(context);
    const key = String(id);
    const index = list.indexOf(key);
    if (index >= 0) {
      list.splice(index, 1);
    } else {
      list.push(key);
    }
    await p.put('favorites', JSON.stringify(list));
    await p.flush();
    return index < 0;
  }
}
