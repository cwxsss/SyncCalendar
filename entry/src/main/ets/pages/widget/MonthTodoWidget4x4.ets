// 4x4 月历 + 待办组合卡片：用月历定位日期，同时显示每一天的日程和待办数量。
let storageMonthTodo = new LocalStorage();

class MonthCellCard {
  day: number = 0;
  dateMs: number = 0;
  eventCount: number = 0;
  todoCount: number = 0;
  isToday: boolean = false;
}

@Entry(storageMonthTodo)
@Component
struct MonthTodoWidget4x4Card {
  @LocalStorageProp('monthTitle') monthTitle: string = '';
  @LocalStorageProp('monthGridJson') monthGridJson: string = '[]';
  @LocalStorageProp('todoCount') todoCount: number = 0;
  @LocalStorageProp('todoTodayCount') todoTodayCount: number = 0;
  @LocalStorageProp('todoOverdueCount') todoOverdueCount: number = 0;

  private cells(): MonthCellCard[] {
    try {
      return JSON.parse(this.monthGridJson) as MonthCellCard[];
    } catch (_err) {
      return [];
    }
  }

  private rows(): MonthCellCard[][] {
    const all = this.cells();
    const out: MonthCellCard[][] = [];
    for (let i = 0; i < all.length; i += 7) {
      out.push(all.slice(i, i + 7));
    }
    return out;
  }

  private openDate(dateMs: number): void {
    if (dateMs <= 0) {
      return;
    }
    postCardAction(this, {
      action: 'router',
      abilityName: 'EntryAbility',
      params: { openDate: `${dateMs}` }
    });
  }

  @Builder
  private addTodoButton() {
    Button() {
      Text('＋待办')
        .fontSize(11)
        .fontColor('#FFFFFF')
    }
    .height(28)
    .padding({ left: 8, right: 8 })
    .borderRadius(14)
    .backgroundColor('#6A4C93')
    .onClick(() => {
      postCardAction(this, {
        action: 'router',
        abilityName: 'EntryAbility',
        params: { widgetAction: 'addTodo' }
      });
    })
  }

  @Builder
  private cell(cell: MonthCellCard) {
    Column({ space: 1 }) {
      Text(cell.day === 0 ? '' : `${cell.day}`)
        .fontSize(11)
        .fontWeight(cell.isToday ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(cell.isToday ? '#FFFFFF' : $r('app.color.text_primary'))
        .width(24)
        .height(20)
        .textAlign(TextAlign.Center)
        .borderRadius(12)
        .backgroundColor(cell.isToday ? '#007DFF' : '#00000000')
      if (cell.day > 0) {
        Row({ space: 2 }) {
          if (cell.eventCount > 0) {
            Text('•').fontSize(9).fontColor('#007DFF')
          }
          if (cell.todoCount > 0) {
            Text('•').fontSize(9).fontColor('#6A4C93')
          }
        }
        .height(8)
      }
    }
    .width('14.28%')
    .height('100%')
    .justifyContent(FlexAlign.Start)
    .onClick(() => this.openDate(cell.dateMs))
  }

  build() {
    Column({ space: 4 }) {
      Row({ space: 6 }) {
        Column({ space: 1 }) {
          Text(this.monthTitle === '' ? '月历' : this.monthTitle)
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text(this.todoOverdueCount > 0 ? `待办 ${this.todoCount} 项 · 逾期 ${this.todoOverdueCount} 项`
            : `待办 ${this.todoCount} 项 · 今日到期 ${this.todoTodayCount} 项`)
            .fontSize(10)
            .fontColor(this.todoOverdueCount > 0 ? '#E5484D' : $r('app.color.text_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        this.addTodoButton()
      }
      .width('100%')

      Row() {
        ForEach(['日', '一', '二', '三', '四', '五', '六'], (day: string) => {
          Text(day)
            .fontSize(10)
            .fontColor($r('app.color.text_hint'))
            .width('14.28%')
            .textAlign(TextAlign.Center)
        }, (day: string) => day)
      }
      .width('100%')

      Column({ space: 1 }) {
        ForEach(this.rows(), (row: MonthCellCard[], rowIndex: number) => {
          Row() {
            ForEach(row, (cell: MonthCellCard, cellIndex: number) => {
              this.cell(cell)
            }, (cell: MonthCellCard, cellIndex: number) =>
              `${rowIndex}_${cellIndex}_${cell.dateMs}_${cell.day}_${cell.eventCount}_${cell.todoCount}_${cell.isToday}`)
          }
          .width('100%').layoutWeight(1)
        }, (row: MonthCellCard[], rowIndex: number) => `month_row_${rowIndex}_${JSON.stringify(row)}`)
      }
      .width('100%')
      .layoutWeight(1)

      Row({ space: 8 }) {
        Text('● 日程').fontSize(10).fontColor('#007DFF')
        Text('● 待办').fontSize(10).fontColor('#6A4C93')
        Blank()
        Text('点击日期查看').fontSize(10).fontColor($r('app.color.text_hint'))
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(10)
    .backgroundColor($r('app.color.card_bg'))
    .borderRadius(16)
  }
}
