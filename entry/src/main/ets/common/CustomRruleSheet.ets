// entry/src/main/ets/common/CustomRruleSheet.ets
// 通用自定义循环规则配置弹层（供 EventEditPage 与 TodoEditPage 复用）
// 生成标准 RFC 5545 RRULE（兼容 Synology Calendar / Nextcloud / Apple / Thunderbird）
import { IcsUtil } from './IcsUtil';
import { ByDaySpec, ParsedRrule, RruleUtil } from './RruleUtil';

class StrOpt {
  v: string = '';
  label: string = '';
}

class NumOpt {
  v: number = 0;
  label: string = '';
}

@Component
export struct CustomRruleSheet {
  /** 初始 RRULE（为空时按 anchorMs 默认初始化为每年定期） */
  initRrule: string = '';
  /** 锚点时间戳（用于初始化默认月/日/星期） */
  anchorMs: number = 0;
  /** 是否全天（决定 UNTIL 输出纯日期 YYYYMMDD 还是本地时间 YYYYMMDDTHHMMSS） */
  isAllDay: boolean = false;
  /** 是否显示待办兼容性弱提示 */
  isTodo: boolean = false;
  onCancel: () => void = () => {};
  onConfirm: (rrule: string) => void = () => {};

  @State private freq: string = 'YEARLY'; // DAILY | WEEKLY | MONTHLY | YEARLY
  @State private interval: number = 1;
  // WEEKLY: 选中的星期代码（MO..SU）
  @State private weekDays: string[] = [];
  // MONTHLY: 'day' (每月N日) | 'last' (每月最后一天) | 'nth' (第N个周几)
  @State private monthMode: string = 'day';
  @State private monthDay: number = 1;
  // YEARLY: 'date' (固定某月某日) | 'nth' (某月第N个周几)
  @State private yearMode: string = 'date';
  @State private yearMonth: number = 1; // 1..12
  @State private yearDay: number = 1;   // 1..31
  // 第 N 个周几（月/年共用）：ord = 1|2|3|4|-1, weekdayCode = 'MO'..'SU'
  @State private nthOrd: number = 1;
  @State private nthDay: string = 'MO';
  // 结束条件：'never' | 'count' | 'until'
  @State private endMode: string = 'never';
  @State private endCount: number = 5;
  @State private untilDate: Date = new Date();
  @State private showUntilPicker: boolean = false;

  private readonly freqOpts: StrOpt[] = [
    { v: 'DAILY', label: '天' },
    { v: 'WEEKLY', label: '周' },
    { v: 'MONTHLY', label: '月' },
    { v: 'YEARLY', label: '年' }
  ];
  private readonly weekOpts: StrOpt[] = [
    { v: 'MO', label: '一' },
    { v: 'TU', label: '二' },
    { v: 'WE', label: '三' },
    { v: 'TH', label: '四' },
    { v: 'FR', label: '五' },
    { v: 'SA', label: '六' },
    { v: 'SU', label: '日' }
  ];
  private readonly ordOpts: NumOpt[] = [
    { v: 1, label: '第1个' },
    { v: 2, label: '第2个' },
    { v: 3, label: '第3个' },
    { v: 4, label: '第4个' },
    { v: -1, label: '最后1个' }
  ];
  private readonly months: number[] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
  private readonly pickerStart: Date = new Date(2000, 0, 1);
  private readonly pickerEnd: Date = new Date(2060, 11, 31);

  private codeFromGetDay(wd: number): string {
    const arr: string[] = ['SU', 'MO', 'TU', 'WE', 'TH', 'FR', 'SA'];
    return wd >= 0 && wd < arr.length ? arr[wd] : 'MO';
  }

  private unitLabel(): string {
    if (this.freq === 'DAILY') { return '天'; }
    if (this.freq === 'WEEKLY') { return '周'; }
    if (this.freq === 'MONTHLY') { return '个月'; }
    return '年';
  }

  private maxDayOfMonth(month1: number): number {
    // 2 月允许选到 29（闰年支持），其余按日历天数
    if (month1 === 2) { return 29; }
    if (month1 === 4 || month1 === 6 || month1 === 9 || month1 === 11) { return 30; }
    return 31;
  }

  private fmtDate(d: Date): string {
    const p = (n: number): string => n < 10 ? '0' + n : String(n);
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`;
  }

  aboutToAppear(): void {
    const anchor = new Date(this.anchorMs > 0 ? this.anchorMs : Date.now());
    const anchorCode: string = this.codeFromGetDay(anchor.getDay());
    const anchorMonth: number = anchor.getMonth() + 1;
    const anchorDay: number = anchor.getDate();
    const anchorOrd: number = Math.min(4, Math.floor((anchorDay - 1) / 7) + 1);

    this.freq = 'YEARLY';
    this.interval = 1;
    this.weekDays = [anchorCode];
    this.monthMode = 'day';
    this.monthDay = anchorDay;
    this.yearMode = 'date';
    this.yearMonth = anchorMonth;
    this.yearDay = anchorDay;
    this.nthOrd = anchorOrd;
    this.nthDay = anchorCode;
    this.endMode = 'never';
    this.endCount = 5;
    this.untilDate = new Date(anchor.getFullYear() + 1, anchor.getMonth(), anchor.getDate());
    this.showUntilPicker = false;

    if (this.initRrule.trim() !== '') {
      const p: ParsedRrule = RruleUtil.parse(this.initRrule);
      if (p.freq === 'DAILY' || p.freq === 'WEEKLY' || p.freq === 'MONTHLY' || p.freq === 'YEARLY') {
        this.freq = p.freq;
      }
      this.interval = Math.max(1, Math.min(99, p.interval));

      if (p.freq === 'WEEKLY' && p.byday.length > 0) {
        const clean: string[] = [];
        for (const tok of p.byday) {
          const sp: ByDaySpec | null = RruleUtil.parseByDayToken(tok);
          if (sp !== null && sp.weekday >= 0) {
            const c: string = this.codeFromGetDay(sp.weekday);
            if (!clean.includes(c)) {
              clean.push(c);
            }
          }
        }
        if (clean.length > 0) {
          this.weekDays = clean;
        }
      } else if (p.freq === 'MONTHLY') {
        if (p.bymonthday.length === 1 && p.bymonthday[0] === -1) {
          this.monthMode = 'last';
        } else if (p.bymonthday.length > 0 && p.bymonthday[0] > 0) {
          this.monthMode = 'day';
          this.monthDay = Math.max(1, Math.min(31, p.bymonthday[0]));
        } else if (p.byday.length > 0) {
          const sp: ByDaySpec | null = RruleUtil.parseByDayToken(p.byday[0]);
          if (sp !== null && sp.weekday >= 0) {
            this.monthMode = 'nth';
            this.nthOrd = (sp.ord >= 1 && sp.ord <= 4) || sp.ord === -1 ? sp.ord : 1;
            this.nthDay = this.codeFromGetDay(sp.weekday);
          }
        }
      } else if (p.freq === 'YEARLY') {
        if (p.bymonth.length > 0) {
          this.yearMonth = Math.max(1, Math.min(12, p.bymonth[0]));
        }
        if (p.byday.length > 0) {
          const sp: ByDaySpec | null = RruleUtil.parseByDayToken(p.byday[0]);
          if (sp !== null && sp.weekday >= 0) {
            this.yearMode = 'nth';
            this.nthOrd = (sp.ord >= 1 && sp.ord <= 4) || sp.ord === -1 ? sp.ord : 1;
            this.nthDay = this.codeFromGetDay(sp.weekday);
          }
        } else {
          this.yearMode = 'date';
          if (p.bymonthday.length > 0 && p.bymonthday[0] > 0) {
            this.yearDay = Math.max(1, Math.min(this.maxDayOfMonth(this.yearMonth), p.bymonthday[0]));
          }
        }
      }

      if (p.count > 0) {
        this.endMode = 'count';
        this.endCount = Math.max(1, Math.min(999, p.count));
      } else if (p.until > 0) {
        this.endMode = 'until';
        const ud = new Date(p.until);
        this.untilDate = new Date(ud.getFullYear(), ud.getMonth(), ud.getDate());
      }
    }
  }

  private toggleWeekDay(code: string): void {
    const idx: number = this.weekDays.indexOf(code);
    if (idx >= 0) {
      if (this.weekDays.length <= 1) {
        return; // 至少保留一天
      }
      this.weekDays = this.weekDays.filter((c: string): boolean => c !== code);
    } else {
      const order: string[] = ['MO', 'TU', 'WE', 'TH', 'FR', 'SA', 'SU'];
      const next: string[] = this.weekDays.concat([code]);
      next.sort((a: string, b: string): number => order.indexOf(a) - order.indexOf(b));
      this.weekDays = next;
    }
  }

  /** 按当前界面选项合成标准 RFC 5545 RRULE */
  private composeRrule(): string {
    const parts: string[] = [`FREQ=${this.freq}`];
    const iv: number = Math.max(1, Math.min(99, Math.round(this.interval)));
    if (iv > 1) {
      parts.push(`INTERVAL=${iv}`);
    }
    if (this.freq === 'WEEKLY') {
      if (this.weekDays.length > 0) {
        parts.push(`BYDAY=${this.weekDays.join(',')}`);
      }
    } else if (this.freq === 'MONTHLY') {
      if (this.monthMode === 'last') {
        parts.push('BYMONTHDAY=-1');
      } else if (this.monthMode === 'nth') {
        parts.push(`BYDAY=${this.nthOrd}${this.nthDay}`);
      } else {
        parts.push(`BYMONTHDAY=${Math.max(1, Math.min(31, Math.round(this.monthDay)))}`);
      }
    } else if (this.freq === 'YEARLY') {
      parts.push(`BYMONTH=${Math.max(1, Math.min(12, Math.round(this.yearMonth)))}`);
      if (this.yearMode === 'nth') {
        parts.push(`BYDAY=${this.nthOrd}${this.nthDay}`);
      } else {
        const md: number = Math.max(1, Math.min(this.maxDayOfMonth(this.yearMonth), Math.round(this.yearDay)));
        parts.push(`BYMONTHDAY=${md}`);
      }
    }

    if (this.endMode === 'count') {
      parts.push(`COUNT=${Math.max(1, Math.min(999, Math.round(this.endCount)))}`);
    } else if (this.endMode === 'until') {
      const d = this.untilDate;
      if (this.isAllDay) {
        const ms: number = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
        parts.push(`UNTIL=${IcsUtil.fmtIcsTime(ms, true)}`);
      } else {
        const ms: number = new Date(d.getFullYear(), d.getMonth(), d.getDate(), 23, 59, 59).getTime();
        parts.push(`UNTIL=${IcsUtil.fmtIcsTime(ms, false)}`);
      }
    }
    return parts.join(';');
  }

  build() {
    Column({ space: 12 }) {
      Text('自定义循环规则')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 4 })

      Scroll() {
        Column({ space: 12 }) {
          // 1. 频率选择
          Column({ space: 6 }) {
            Text('重复频率')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
            Row({ space: 8 }) {
              ForEach(this.freqOpts, (o: StrOpt) => {
                Text(`按${o.label}`)
                  .fontSize(13)
                  .fontWeight(this.freq === o.v ? FontWeight.Medium : FontWeight.Normal)
                  .fontColor(this.freq === o.v ? $r('app.color.button_text') : $r('app.color.text_primary'))
                  .backgroundColor(this.freq === o.v ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                  .borderRadius(14)
                  .height(32)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Center)
                  .onClick(() => {
                    this.freq = o.v;
                  })
              }, (o: StrOpt) => o.v)
            }
            .width('100%')
          }
          .width('100%')

          // 2. 间隔步进
          Row({ space: 8 }) {
            Text('间隔')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Blank()
            Text('每')
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
            Text('−')
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.brand'))
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(8)
              .backgroundColor($r('app.color.chip_off_bg'))
              .onClick(() => {
                this.interval = Math.max(1, this.interval - 1);
              })
            Text(String(this.interval))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width(34)
              .textAlign(TextAlign.Center)
            Text('＋')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.brand'))
              .width(34)
              .height(34)
              .textAlign(TextAlign.Center)
              .borderRadius(8)
              .backgroundColor($r('app.color.chip_off_bg'))
              .onClick(() => {
                this.interval = Math.min(99, this.interval + 1);
              })
            Text(this.unitLabel())
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
              .width(36)
          }
          .width('100%')

          // 3. 按周：多选星期
          if (this.freq === 'WEEKLY') {
            Column({ space: 6 }) {
              Text('重复于星期')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')
              Row({ space: 6 }) {
                ForEach(this.weekOpts, (w: StrOpt) => {
                  Text(w.label)
                    .fontSize(13)
                    .fontColor(this.weekDays.includes(w.v) ? $r('app.color.button_text') : $r('app.color.text_primary'))
                    .backgroundColor(this.weekDays.includes(w.v) ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                    .borderRadius(16)
                    .height(32)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .onClick(() => {
                      this.toggleWeekDay(w.v);
                    })
                }, (w: StrOpt) => w.v)
              }
              .width('100%')
            }
            .width('100%')
          }

          // 4. 按月：固定日期 / 最后一天 / 第N个周几
          if (this.freq === 'MONTHLY') {
            Column({ space: 8 }) {
              Row({ space: 6 }) {
                this.modeTab('day', '固定日期', this.monthMode === 'day', () => { this.monthMode = 'day'; })
                this.modeTab('last', '每月最后一天', this.monthMode === 'last', () => { this.monthMode = 'last'; })
                this.modeTab('nth', '第N个周几', this.monthMode === 'nth', () => { this.monthMode = 'nth'; })
              }
              .width('100%')

              if (this.monthMode === 'day') {
                Row({ space: 8 }) {
                  Text('每月日期')
                    .fontSize(13)
                    .fontColor($r('app.color.text_secondary'))
                  Blank()
                  Text('−')
                    .fontSize(18)
                    .fontColor($r('app.color.brand'))
                    .width(34)
                    .height(34)
                    .textAlign(TextAlign.Center)
                    .borderRadius(8)
                    .backgroundColor($r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.monthDay = Math.max(1, this.monthDay - 1);
                    })
                  Text(`${this.monthDay}日`)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .width(48)
                    .textAlign(TextAlign.Center)
                  Text('＋')
                    .fontSize(16)
                    .fontColor($r('app.color.brand'))
                    .width(34)
                    .height(34)
                    .textAlign(TextAlign.Center)
                    .borderRadius(8)
                    .backgroundColor($r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.monthDay = Math.min(31, this.monthDay + 1);
                    })
                }
                .width('100%')
              } else if (this.monthMode === 'nth') {
                this.nthWeekdayPicker()
              }
            }
            .width('100%')
          }

          // 5. 按年：固定月日 / 某月第N个周几
          if (this.freq === 'YEARLY') {
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                this.modeTab('date', '固定月日', this.yearMode === 'date', () => { this.yearMode = 'date'; })
                this.modeTab('nth', '某月第N个周几', this.yearMode === 'nth', () => { this.yearMode = 'nth'; })
              }
              .width('100%')

              // 月份选择（1~12 月）
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                ForEach(this.months, (m: number) => {
                  Text(`${m}月`)
                    .fontSize(12)
                    .fontColor(this.yearMonth === m ? $r('app.color.button_text') : $r('app.color.text_primary'))
                    .backgroundColor(this.yearMonth === m ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
                    .borderRadius(12)
                    .padding({ left: 9, right: 9, top: 5, bottom: 5 })
                    .margin({ right: 6, bottom: 6 })
                    .onClick(() => {
                      this.yearMonth = m;
                      const maxD: number = this.maxDayOfMonth(m);
                      if (this.yearDay > maxD) {
                        this.yearDay = maxD;
                      }
                    })
                }, (m: number) => `ym_${m}`)
              }
              .width('100%')

              if (this.yearMode === 'date') {
                Row({ space: 8 }) {
                  Text('日期')
                    .fontSize(13)
                    .fontColor($r('app.color.text_secondary'))
                  Blank()
                  Text('−')
                    .fontSize(18)
                    .fontColor($r('app.color.brand'))
                    .width(34)
                    .height(34)
                    .textAlign(TextAlign.Center)
                    .borderRadius(8)
                    .backgroundColor($r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.yearDay = Math.max(1, this.yearDay - 1);
                    })
                  Text(`${this.yearDay}日`)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .width(48)
                    .textAlign(TextAlign.Center)
                  Text('＋')
                    .fontSize(16)
                    .fontColor($r('app.color.brand'))
                    .width(34)
                    .height(34)
                    .textAlign(TextAlign.Center)
                    .borderRadius(8)
                    .backgroundColor($r('app.color.chip_off_bg'))
                    .onClick(() => {
                      this.yearDay = Math.min(this.maxDayOfMonth(this.yearMonth), this.yearDay + 1);
                    })
                }
                .width('100%')
              } else {
                this.nthWeekdayPicker()
              }
            }
            .width('100%')
          }

          Divider().strokeWidth(0.5).color($r('app.color.shadow_color'))

          // 6. 结束条件
          Column({ space: 8 }) {
            Text('结束条件')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
            Row({ space: 6 }) {
              this.modeTab('never', '永不结束', this.endMode === 'never', () => {
                this.endMode = 'never';
                this.showUntilPicker = false;
              })
              this.modeTab('count', '共几次', this.endMode === 'count', () => {
                this.endMode = 'count';
                this.showUntilPicker = false;
              })
              this.modeTab('until', '截至某天', this.endMode === 'until', () => {
                this.endMode = 'until';
              })
            }
            .width('100%')

            if (this.endMode === 'count') {
              Row({ space: 8 }) {
                Text('重复次数')
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                Blank()
                Text('−')
                  .fontSize(18)
                  .fontColor($r('app.color.brand'))
                  .width(34)
                  .height(34)
                  .textAlign(TextAlign.Center)
                  .borderRadius(8)
                  .backgroundColor($r('app.color.chip_off_bg'))
                  .onClick(() => {
                    this.endCount = Math.max(1, this.endCount - 1);
                  })
                Text(`${this.endCount}次`)
                  .fontSize(14)
                  .fontColor($r('app.color.text_primary'))
                  .width(54)
                  .textAlign(TextAlign.Center)
                Text('＋')
                  .fontSize(16)
                  .fontColor($r('app.color.brand'))
                  .width(34)
                  .height(34)
                  .textAlign(TextAlign.Center)
                  .borderRadius(8)
                  .backgroundColor($r('app.color.chip_off_bg'))
                  .onClick(() => {
                    this.endCount = Math.min(999, this.endCount + 1);
                  })
              }
              .width('100%')
            }

            if (this.endMode === 'until') {
              Row({ space: 8 }) {
                Text('截止日期')
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                Blank()
                Text(this.fmtDate(this.untilDate))
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.brand'))
                Text(this.showUntilPicker ? '收起' : '选择 ›')
                  .fontSize(12)
                  .fontColor($r('app.color.text_hint'))
              }
              .width('100%')
              .padding({ top: 4, bottom: 4 })
              .onClick(() => {
                this.showUntilPicker = !this.showUntilPicker;
              })

              if (this.showUntilPicker) {
                DatePicker({
                  start: this.pickerStart,
                  end: this.pickerEnd,
                  selected: this.untilDate
                })
                  .onDateChange((value: Date) => {
                    if (value && !isNaN(value.getTime())) {
                      this.untilDate = new Date(value.getFullYear(), value.getMonth(), value.getDate());
                    }
                  })
                  .textStyle({ color: $r('app.color.text_secondary'), font: { size: 13 } })
                  .selectedTextStyle({
                    color: $r('app.color.text_primary'),
                    font: { size: 15, weight: FontWeight.Medium }
                  })
                  .disappearTextStyle({ color: $r('app.color.text_hint'), font: { size: 13 } })
                  .height(150)
                  .width('100%')
              }
            }
          }
          .width('100%')

          // 实时规则预览
          Column({ space: 4 }) {
            Text(`规则预览：${RruleUtil.describe(this.composeRrule())}`)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.brand'))
              .width('100%')
            if (this.isTodo) {
              Text('说明：规则按标准 CalDAV VTODO RRULE 同步；群晖网页端任务不显示循环，循环推进由本应用与其他支持 CalDAV 任务的客户端生效。')
                .fontSize(11)
                .fontColor($r('app.color.text_hint'))
                .width('100%')
            }
          }
          .width('100%')
          .padding(10)
          .borderRadius(10)
          .backgroundColor($r('app.color.chip_off_bg'))
        }
        .width('100%')
      }
      .constraintSize({ maxHeight: 420 })
      .scrollBar(BarState.Off)
      .width('100%')

      Row({ space: 10 }) {
        Button('取消')
          .layoutWeight(1)
          .height(42)
          .borderRadius(12)
          .fontSize(14)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.chip_off_bg'))
          .onClick(() => {
            this.onCancel();
          })

        Button('确定')
          .layoutWeight(1)
          .height(42)
          .borderRadius(12)
          .fontSize(14)
          .fontColor($r('app.color.button_text'))
          .backgroundColor($r('app.color.brand'))
          .onClick(() => {
            this.onConfirm(this.composeRrule());
          })
      }
      .width('100%')
    }
    .width('100%')
  }

  @Builder
  modeTab(key: string, label: string, active: boolean, onTap: () => void) {
    Text(label)
      .fontSize(12)
      .fontColor(active ? $r('app.color.button_text') : $r('app.color.text_primary'))
      .backgroundColor(active ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
      .borderRadius(12)
      .height(30)
      .layoutWeight(1)
      .textAlign(TextAlign.Center)
      .onClick(() => {
        onTap();
      })
  }

  @Builder
  nthWeekdayPicker() {
    Column({ space: 6 }) {
      Row({ space: 4 }) {
        ForEach(this.ordOpts, (o: NumOpt) => {
          Text(o.label)
            .fontSize(11)
            .fontColor(this.nthOrd === o.v ? $r('app.color.button_text') : $r('app.color.text_primary'))
            .backgroundColor(this.nthOrd === o.v ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
            .borderRadius(10)
            .height(28)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.nthOrd = o.v;
            })
        }, (o: NumOpt) => `ord_${o.v}`)
      }
      .width('100%')

      Row({ space: 4 }) {
        ForEach(this.weekOpts, (w: StrOpt) => {
          Text(`周${w.label}`)
            .fontSize(11)
            .fontColor(this.nthDay === w.v ? $r('app.color.button_text') : $r('app.color.text_primary'))
            .backgroundColor(this.nthDay === w.v ? $r('app.color.brand') : $r('app.color.chip_off_bg'))
            .borderRadius(10)
            .height(28)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              this.nthDay = w.v;
            })
        }, (w: StrOpt) => `nw_${w.v}`)
      }
      .width('100%')
    }
    .width('100%')
  }
}
