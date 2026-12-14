// entry/src/main/ets/entryformability/EntryFormAbility.ets
// 服务卡片 FormExtensionAbility：添加卡片时注入初始数据，定时/触发时更新
import { FormExtensionAbility, formBindingData } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import process from '@ohos.process';
import { AccountStore } from '../common/AccountStore';
import { CardDataService, CardData } from '../common/CardDataService';
import { BackgroundSyncRunner } from '../common/BackgroundSyncRunner';
import { TodoService } from '../common/TodoService';
import { ReminderService } from '../common/ReminderService';
import { LogUtil } from '../common/LogUtil';

export default class EntryFormAbility extends FormExtensionAbility {
  /** 当前进程 pid（取不到返回 -1）：用于判断卡片回调是否与主 App 同进程 */
  private static pidOf(): number {
    try {
      return process.pid;
    } catch (err) {
      return -1;
    }
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    LogUtil.init(this.context);
    let formId: string = '';
    if (want.parameters !== undefined) {
      const raw = want.parameters['ohos.extra.param.key.form_identity'] ??
        want.parameters['form_id'] ??
        want.parameters['ohos.extra.param.key.form_id'];
      if (raw !== undefined && raw !== null) {
        formId = String(raw);
      }
    }
    LogUtil.write(`添加卡片: formId=${formId}`);
    // 先返回空壳初始数据，异步查库后推送真实数据
    if (formId !== '') {
      CardDataService.registerForm(this.context, formId);
      CardDataService.pushForm(this.context, formId);
    }
    const initial = new CardData();
    return formBindingData.createFormBindingData(initial);
  }

  onCastToNormalForm(formId: string): void {
    LogUtil.init(this.context);
    LogUtil.write(`卡片转为常态卡片: formId=${formId}`);
    CardDataService.registerForm(this.context, formId);
    CardDataService.pushForm(this.context, formId);
  }

  onChangeFormVisibility(newStatus: Record<string, number>): void {
    LogUtil.init(this.context);
    for (const key of Object.keys(newStatus)) {
      if (newStatus[key] === 1) { // 1 代表卡片变为可见（如划入负一屏或返回桌面）
        LogUtil.write(`卡片变为可见: formId=${key}`);
        CardDataService.registerForm(this.context, key);
        CardDataService.pushForm(this.context, key);
      }
    }
  }

  onUpdateForm(formId: string): void {
    LogUtil.init(this.context);
    LogUtil.write(`系统触发卡片更新: formId=${formId}（进程 pid=${EntryFormAbility.pidOf()}）`);
    CardDataService.registerForm(this.context, formId);
    // 桌面和负一屏的系统唤醒时间不同。任意一张被唤醒时，补刷所有实例。
    AccountStore.invalidateCache();
    CardDataService.onSystemUpdate(this.context, formId);
    // runOnce 在同步完成后负责再次推送，节流跳过时不重复查库。
    BackgroundSyncRunner.runOnceThrottledByCard(this.context);
  }

  onRemoveForm(formId: string): void {
    LogUtil.init(this.context);
    LogUtil.write(`移除卡片: formId=${formId}`);
    CardDataService.unregisterForm(this.context, formId);
  }

  /**
   * 卡片事件：既处理日程翻页/天数跨度，也处理待办打勾。
   *
   * ⚠️ 不用 JSON.parse 解析 message —— 不同系统版本下格式可能是
   *    `{params:{...}}` 也可能是直接 `{...}`，格式差异会让 JSON 解析拿到 undefined。
   *    统一用**子串匹配**，稳且不依赖具体结构。
   */
  onFormEvent(formId: string, message: string): void {
    LogUtil.init(this.context);

    // ===== 待办打勾：message 里带 todoCheck=<localId> =====
    const checkIdx: number = message.indexOf('todoCheck');
    if (checkIdx >= 0) {
      const m = /todoCheck\D{0,8}(\d+)/.exec(message);
      const localId: number = m !== null ? parseInt(m[1], 10) : 0;
      LogUtil.write(`卡片打勾待办: formId=${formId} localId=${localId} msg=${message}`);
      if (localId > 0) {
        // onFormEvent 是同步回调，这里异步执行但必须兜住 reject，
        // 否则未捕获的 Promise 会让进程异常（FormExtension 生命周期只有 10 秒）
        this.completeTodoFromCard(formId, localId).catch((err: BusinessError): void => {
          LogUtil.write('卡片打勾未捕获异常: ' + err.message);
        });
      }
      return;
    }

    // ===== 日程翻页 =====
    CardDataService.restoreView(this.context, formId);
    const cur: number = CardDataService.getDayOffset(formId);
    // 全局默认跨度不属于单卡设置。优先使用渲染端实际显示的跨度，避免冷启动时按 1 天翻页。
    const span = /pageSpan\D{0,8}([137])/.exec(message);
    let curDays: number = span !== null ? Number(span[1]) : CardDataService.getCardDays(formId);
    if (curDays <= 0) {
      curDays = 1;
    }
    let next: number = cur;
    let nextDays: number = curDays;

    // 支持 1天 / 3天 / 7天 跨度切换及翻页
    if (message.indexOf('days_1') >= 0 || message.indexOf('"cardDays":1') >= 0) {
      nextDays = 1;
      next = 0;
      CardDataService.setCardDays(formId, 1);
    } else if (message.indexOf('days_3') >= 0 || message.indexOf('"cardDays":3') >= 0) {
      nextDays = 3;
      next = 0;
      CardDataService.setCardDays(formId, 3);
    } else if (message.indexOf('days_7') >= 0 || message.indexOf('"cardDays":7') >= 0) {
      nextDays = 7;
      next = 0;
      CardDataService.setCardDays(formId, 7);
    } else if (message.indexOf('prev') >= 0) {
      const step: number = (curDays === 7 ? 7 : (curDays === 3 ? 3 : 1));
      next = cur - step;
    } else if (message.indexOf('next') >= 0) {
      const step: number = (curDays === 7 ? 7 : (curDays === 3 ? 3 : 1));
      next = cur + step;
    } else if (message.indexOf('today') >= 0) {
      next = 0;
    }

    CardDataService.setDayOffset(formId, next);
    CardDataService.saveView(this.context, formId);
    LogUtil.write(`卡片事件: formId=${formId} off=${cur}→${next}, days=${curDays}→${nextDays}`);
    CardDataService.pushForm(this.context, formId);
  }

  private async completeTodoFromCard(formId: string, localId: number): Promise<void> {
    // 预览和刚添加的卡片可能尚未出现在系统实例列表里。
    CardDataService.registerForm(this.context, formId);
    CardDataService.setPendingTodo(localId, true);
    CardDataService.pushToAllForms(this.context);
    let ok: boolean = false;
    try {
      const result = await TodoService.completeTodo(this.context, localId);
      ok = result.ok;
      if (ok && result.childrenCompleted < result.childrenTotal) {
        LogUtil.write('卡片父待办已完成，但子任务仅完成 '
          + result.childrenCompleted + '/' + result.childrenTotal);
      }
      LogUtil.write('卡片打勾结果: localId=' + localId + ' ' + (ok ? '成功' : '失败'));
    } catch (err) {
      const e = err as BusinessError;
      LogUtil.write('卡片打勾异常: localId=' + localId + ' ' + e.message);
    } finally {
      CardDataService.setPendingTodo(localId);
    }
    // 无论成败都按最新的本地数据校正卡片。
    await CardDataService.pushToAllForms(this.context).catch((): void => {
      LogUtil.write('卡片待办刷新失败');
    });
    await ReminderService.refreshReminders(this.context).catch((err: BusinessError): void => {
      LogUtil.write('卡片待办提醒刷新失败: ' + err.message);
    });
  }
}
