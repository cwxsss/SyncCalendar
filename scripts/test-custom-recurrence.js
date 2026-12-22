// 验证自定义循环日程与待办的全链路协议合规性（面向 Synology Calendar / RFC 5545）
// 直接加载真实 ArkTS 源文件执行测试（Node 22+ stripTypeScriptTypes）
const assert = require('node:assert/strict');
const { join } = require('node:path');
const { readFileSync } = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');

const src = file => readFileSync(join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8');
function load(code, deps, result) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, ''));
  return Function(...Object.keys(deps), js + '\nreturn ' + result)(...Object.values(deps));
}

const { addLocalDays, normalizeAllDayRange, normalizeSingleDayIfFestival } = load(
  src('common/LunarUtil'), {}, '{addLocalDays, normalizeAllDayRange, normalizeSingleDayIfFestival}'
);
const { RruleUtil } = load(src('common/RruleUtil'), { addLocalDays }, '{RruleUtil}');
const IcsUtil = load(
  src('common/IcsUtil'),
  { addLocalDays, normalizeAllDayRange, normalizeSingleDayIfFestival,
    LocalEvent: class {}, RemoteEvent: class { constructor() { this.reminders = []; } } },
  'IcsUtil'
);

const dt = (y, m, d, h = 0, mi = 0, s = 0) => new Date(y, m - 1, d, h, mi, s).getTime();
const ymd = ms => {
  const d = new Date(ms);
  const p = n => (n < 10 ? '0' : '') + n;
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`;
};

// ===== 1. RruleUtil 复杂展开（每年定期、每2年、BYMONTH/BYMONTHDAY、BYDAY序号、负BYMONTHDAY、2/29闰年）=====
{
  // 1a) 每 2 年 5 月 1 日（劳动节双数年）
  const occs = RruleUtil.expand(
    'FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1',
    dt(2026, 5, 1), dt(2026, 1, 1), dt(2032, 12, 31), [], 20
  );
  assert.deepEqual(occs.map(ymd), ['2026-05-01', '2028-05-01', '2030-05-01', '2032-05-01']);

  // 1b) 每年 5 月第 2 个周日（母亲节：BYMONTH=5;BYDAY=2SU）
  const mothers = RruleUtil.expand(
    'FREQ=YEARLY;BYMONTH=5;BYDAY=2SU',
    dt(2026, 5, 10, 9, 0), dt(2026, 1, 1), dt(2029, 12, 31), [], 20
  );
  assert.deepEqual(mothers.map(ymd), ['2026-05-10', '2027-05-09', '2028-05-14', '2029-05-13']);

  // 1c) 每月最后一天（BYMONTHDAY=-1）：跨 28/29/30/31 天月份
  const lastDays = RruleUtil.expand(
    'FREQ=MONTHLY;BYMONTHDAY=-1',
    dt(2028, 1, 31), dt(2028, 1, 1), dt(2028, 5, 31), [], 20
  );
  assert.deepEqual(lastDays.map(ymd), ['2028-01-31', '2028-02-29', '2028-03-31', '2028-04-30', '2028-05-31']);

  // 1d) 每月最后一个周五（BYDAY=-1FR）
  const lastFridays = RruleUtil.expand(
    'FREQ=MONTHLY;BYDAY=-1FR',
    dt(2026, 1, 30, 18, 0), dt(2026, 1, 1), dt(2026, 4, 30), [], 20
  );
  assert.deepEqual(lastFridays.map(ymd), ['2026-01-30', '2026-02-27', '2026-03-27', '2026-04-24']);

  // 1e) 闰年 2/29 每年重复：平年跳过而非溢出到 3/1
  const leaps = RruleUtil.expand(
    'FREQ=YEARLY',
    dt(2024, 2, 29), dt(2024, 1, 1), dt(2029, 12, 31), [], 20
  );
  assert.deepEqual(leaps.map(ymd), ['2024-02-29', '2028-02-29']);

  // 1f) 首月早于 DTSTART 的日期不消耗 COUNT
  const countCheck = RruleUtil.expand(
    'FREQ=MONTHLY;BYMONTHDAY=1,15;COUNT=3',
    dt(2026, 3, 15, 9, 0), dt(2026, 3, 1), dt(2026, 6, 30), [], 20
  );
  assert.deepEqual(countCheck.map(ymd), ['2026-03-15', '2026-04-01', '2026-04-15']);

  // 1g) weekdayFromCode 支持带序号与负序号
  assert.equal(RruleUtil.weekdayFromCode('2TU'), 2);
  assert.equal(RruleUtil.weekdayFromCode('-1FR'), 5);
  assert.equal(RruleUtil.weekdayFromCode('SU'), 0);

  // 1h) presetMode 保护复杂规则不被误判为简单预设
  assert.equal(RruleUtil.presetMode('FREQ=YEARLY'), 'yearly');
  assert.equal(RruleUtil.presetMode('FREQ=YEARLY;COUNT=5'), 'yearly');
  assert.equal(RruleUtil.presetMode('FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR'), 'workday');
  assert.equal(RruleUtil.presetMode('FREQ=YEARLY;INTERVAL=2'), 'custom');
  assert.equal(RruleUtil.presetMode('FREQ=YEARLY;BYMONTH=5;BYMONTHDAY=1'), 'custom');
  assert.equal(RruleUtil.presetMode('FREQ=MONTHLY;BYMONTHDAY=-1'), 'custom');
  assert.equal(RruleUtil.presetMode('FREQ=MONTHLY;BYDAY=-1FR'), 'custom');
  assert.equal(RruleUtil.presetMode('FREQ=WEEKLY;BYDAY=MO,WE,FR'), 'custom');

  // 1i) 中文描述
  assert.equal(RruleUtil.describeShort('FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1'), '每2年5月1日');
  assert.equal(RruleUtil.describe('FREQ=YEARLY;INTERVAL=2;COUNT=3'), '每2年 · 共3次');
  assert.equal(RruleUtil.describeShort('FREQ=MONTHLY;BYMONTHDAY=-1'), '每月最后一天');
  assert.equal(RruleUtil.describeShort('FREQ=MONTHLY;BYDAY=-1FR'), '每月最后一个周五');
}

// ===== 2. RFC 5545 / Synology Calendar 协议合规：全天 UNTIL / DTSTART / DUE 值类型一致 =====
{
  // 2a) 全天日程 UNTIL 必须为纯日期 YYYYMMDD（禁止 YYYYMMDDTHHMMSS）
  const allDayEvent = {
    uid: 'ev-yearly-allday',
    title: '结婚纪念日',
    description: '',
    location: '',
    startTime: dt(2026, 5, 1),
    endTime: dt(2026, 5, 2) - 1000,
    isAllDay: true,
    rrule: 'FREQ=YEARLY;INTERVAL=2;UNTIL=20320501T235959',
    exdate: '',
    recurrenceId: 0,
    reminder: 0,
    reminders: []
  };
  const icsAllDay = IcsUtil.buildSeries(allDayEvent, []);
  assert.match(icsAllDay, /DTSTART;VALUE=DATE:20260501\r\n/);
  assert.match(icsAllDay, /DTEND;VALUE=DATE:20260502\r\n/);
  assert.match(icsAllDay, /RRULE:FREQ=YEARLY;INTERVAL=2;UNTIL=20320501\r\n/);

  // 2b) 定时日程 UNTIL 必须为浮动本地时间 YYYYMMDDTHHMMSS（与浮动 DTSTART 一致）
  const timedEvent = {
    uid: 'ev-yearly-timed',
    title: '年度体检',
    description: '',
    location: '',
    startTime: dt(2026, 10, 15, 9, 0),
    endTime: dt(2026, 10, 15, 11, 0),
    isAllDay: false,
    rrule: 'FREQ=YEARLY;UNTIL=20301015',
    exdate: '',
    recurrenceId: 0,
    reminder: 0,
    reminders: []
  };
  const icsTimed = IcsUtil.buildSeries(timedEvent, []);
  assert.match(icsTimed, /DTSTART:20261015T090000\r\n/);
  assert.match(icsTimed, /RRULE:FREQ=YEARLY;UNTIL=20301015T235959\r\n/);

  // 2c) rruleWithUntil 按 dateOnly 生成正确格式
  assert.equal(
    IcsUtil.rruleWithUntil('FREQ=YEARLY;COUNT=10', dt(2028, 4, 30, 23, 59, 59), true),
    'FREQ=YEARLY;UNTIL=20280430'
  );
  assert.equal(
    IcsUtil.rruleWithUntil('FREQ=YEARLY;COUNT=10', dt(2028, 4, 30, 23, 59, 59), false),
    'FREQ=YEARLY;UNTIL=20280430T235959'
  );

  // 2d) 全天循环 VTODO：单次 buildTodo 同时含 DTSTART;VALUE=DATE、DUE;VALUE=DATE、RRULE(UNTIL=YYYYMMDD)
  const todoAllDayIcs = IcsUtil.buildTodo(
    'todo-annual', '续费域名', '检查自动续费', dt(2026, 12, 22), true,
    1, '运维', '', [], '', '', dt(2026, 12, 22), 'FREQ=YEARLY;INTERVAL=2;UNTIL=20321222T235959'
  );
  assert.match(todoAllDayIcs, /DTSTART;VALUE=DATE:20261222\r\n/);
  assert.match(todoAllDayIcs, /DUE;VALUE=DATE:20261222\r\n/);
  assert.match(todoAllDayIcs, /RRULE:FREQ=YEARLY;INTERVAL=2;UNTIL=20321222\r\n/);

  // 2e) rewriteTodoRecurrence / rewriteTodoFields 保留全天 VALUE=DATE 不被覆盖成 DATE-TIME
  const rewrittenTodo = IcsUtil.rewriteTodoRecurrence(
    todoAllDayIcs, 'todo-annual', 'FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=22;UNTIL=20341222T235959',
    dt(2026, 12, 22), dt(2026, 12, 22), true
  );
  assert.match(rewrittenTodo, /DTSTART;VALUE=DATE:20261222\r\n/);
  assert.match(rewrittenTodo, /DUE;VALUE=DATE:20261222\r\n/);
  assert.match(rewrittenTodo, /RRULE:FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=22;UNTIL=20341222\r\n/);

  const editedTodo = IcsUtil.rewriteTodoFields(
    rewrittenTodo, 'todo-annual', '续费域名(改)', '更新备注', dt(2026, 12, 23),
    1, '运维', '', [], '', '', false, false, dt(2026, 12, 23), false, false, true
  );
  assert.match(editedTodo, /DTSTART;VALUE=DATE:20261223\r\n/);
  assert.match(editedTodo, /DUE;VALUE=DATE:20261223\r\n/);
  assert.match(editedTodo, /RRULE:FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=22;UNTIL=20341222\r\n/);

  // 2f) buildTodoFromLocal 保留全天、优先级、标签、地点、父任务、规范化 RRULE
  const localTodoIcs = IcsUtil.buildTodoFromLocal({
    uid: 'todo-local-1', title: '年审', description: '带材料',
    dtstart: dt(2026, 6, 1), startTime: dt(2026, 6, 1), isAllDay: true,
    completed: false, rrule: 'FREQ=YEARLY;INTERVAL=2;UNTIL=20300601T235959',
    priority: 1, categories: '车务', location: '车管所', parentUid: 'parent-1',
    attachments: '', reminders: [1440]
  });
  assert.match(localTodoIcs, /DTSTART;VALUE=DATE:20260601\r\n/);
  assert.match(localTodoIcs, /DUE;VALUE=DATE:20260601\r\n/);
  assert.match(localTodoIcs, /RRULE:FREQ=YEARLY;INTERVAL=2;UNTIL=20300601\r\n/);
  assert.match(localTodoIcs, /PRIORITY:1\r\n/);
  assert.match(localTodoIcs, /CATEGORIES:车务\r\n/);
  assert.match(localTodoIcs, /LOCATION:车管所\r\n/);
  assert.match(localTodoIcs, /RELATED-TO;RELTYPE=PARENT:parent-1\r\n/);
}

// ===== 3. 循环待办推进（INTERVAL / BYMONTH / BYDAY / COUNT 递减完结 / UNTIL 截止完结）=====
{
  // 3a) 每 2 年一次 + COUNT=3：第1次推到+2年且 COUNT=2，第2次推到+4年且 COUNT=1，第3次直接 finished=true
  const r1 = RruleUtil.advanceTodoRecurrence('FREQ=YEARLY;INTERVAL=2;COUNT=3', dt(2026, 5, 1, 9, 0), false);
  assert.equal(r1.finished, false);
  assert.equal(ymd(r1.nextBase), '2028-05-01');
  assert.equal(r1.nextRrule, 'FREQ=YEARLY;INTERVAL=2;COUNT=2');

  const r2 = RruleUtil.advanceTodoRecurrence(r1.nextRrule, r1.nextBase, false);
  assert.equal(r2.finished, false);
  assert.equal(ymd(r2.nextBase), '2030-05-01');
  assert.equal(r2.nextRrule, 'FREQ=YEARLY;INTERVAL=2;COUNT=1');

  const r3 = RruleUtil.advanceTodoRecurrence(r2.nextRrule, r2.nextBase, false);
  assert.equal(r3.finished, true);
  assert.equal(r3.nextBase, 0);

  // 3b) 每年 5 月第 2 个周日 + UNTIL=20270510：2026→2027-05-09 有效，再推到 2028 超过 UNTIL → finished=true
  const m1 = RruleUtil.advanceTodoRecurrence('FREQ=YEARLY;BYMONTH=5;BYDAY=2SU;UNTIL=20270510', dt(2026, 5, 10), true);
  assert.equal(m1.finished, false);
  assert.equal(ymd(m1.nextBase), '2027-05-09');
  const m2 = RruleUtil.advanceTodoRecurrence('FREQ=YEARLY;BYMONTH=5;BYDAY=2SU;UNTIL=20270510', m1.nextBase, true);
  assert.equal(m2.finished, true);

  // 3c) IcsUtil.incForRrule 也支持 INTERVAL
  assert.equal(ymd(IcsUtil.incForRrule('FREQ=YEARLY;INTERVAL=3', dt(2026, 2, 15, 9, 0))), '2029-02-15');
  assert.equal(ymd(IcsUtil.incForRrule('FREQ=MONTHLY;INTERVAL=3', dt(2026, 1, 31, 9, 0))), '2026-04-30');
}

// ===== 4. EventEditPage 编辑已有重复日程「修改全部」正确回写 rrule / recurring =====
async function runAsync() {
  const evPage = src('pages/EventEditPage');
  const fnStart = evPage.indexOf('  private async applySeriesEdit(');
  const fnEnd = evPage.indexOf('  /** 智能解析用户输入的自然语言描述');
  assert.ok(fnStart > 0 && fnEnd > fnStart);
  let savedMaster = null;
  const Harness = load('class Harness {\n' + evPage.slice(fnStart, fnEnd) + '\n}', {
    EventDb: {
      updateLocal: async (_ctx, row) => { savedMaster = { ...row }; },
      insertLocal: async () => 1
    },
    IcsUtil
  }, 'Harness');
  const masterRow = {
    id: 10, uid: 'u-1', calKey: 'acc_0', href: '/cal/', remotePath: 'u-1.ics',
    title: '旧标题', description: '', location: '', startTime: dt(2026, 1, 1), endTime: dt(2026, 1, 1, 23, 59),
    isAllDay: true, rrule: 'FREQ=MONTHLY', recurring: true, exdate: '20260201', reminders: [], reminder: 0
  };
  const h = Object.assign(new Harness(), {
    original: { ...masterRow },
    occProvided: false,
    occStartMs: masterRow.startTime,
    isSeriesOccurrence: () => true,
    loadMaster: async () => ({ ...masterRow }),
    seriesBoundaries: async () => ({ thisOcc: masterRow.startTime, beforeThis: masterRow.startTime - 1000, nextOcc: 0 })
  });
  const target = { ...masterRow, title: '改每年', rrule: 'FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1', recurring: true };
  await h.applySeriesEdit({}, target, false, 'all');
  assert.equal(savedMaster.rrule, 'FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1');
  assert.equal(savedMaster.recurring, true);

  // 取消重复时清空 rrule / recurring / exdate
  const cancelTarget = { ...masterRow, title: '改单次', rrule: '', recurring: false };
  await h.applySeriesEdit({}, cancelTarget, false, 'all');
  assert.equal(savedMaster.rrule, '');
  assert.equal(savedMaster.recurring, false);
  assert.equal(savedMaster.exdate, '');

  // TodoService.completeRecurringRound：达到 COUNT=1 自动置 COMPLETED 并返回 -1，completeTodo 返回 ok=true & nextDue=0
  let completedCalled = 0;
  const TodoService = load(src('common/TodoService'), {
    LogUtil: { write() {} },
    RruleUtil,
    IcsUtil,
    DavClient: { authHeader: () => '', getRawStrict: async () => '', putEvent: async () => '' },
    DavHttpError: class extends Error {},
    AccountStore: { loadAll: async () => [{ id: 'a', username: 'u', password: 'p', calendarHrefs: ['/t/'], calendarWritable: ['1'] }] },
    EventDb: {
      queryById: async () => ({
        id: 5, kind: 'todo', uid: 't5', calKey: 'a_0', href: '/t/', remotePath: 't5.ics',
        rrule: 'FREQ=YEARLY;COUNT=1', dtstart: dt(2026, 5, 1), startTime: dt(2026, 5, 1), isAllDay: true
      }),
      queryTodos: async () => []
    }
  }, 'TodoService');
  TodoService.setCompleted = async () => { completedCalled++; return true; };
  const compRes = await TodoService.completeTodo({}, 5);
  assert.equal(completedCalled, 1);
  assert.equal(compRes.ok, true);
  assert.equal(compRes.recurring, true);
  assert.equal(compRes.nextDue, 0);

  // 5. CustomRruleSheet 规则回显与合成校验（含按年固定月日、某月第N个周几、每月最后一天、全天 UNTIL）
  const sheetSrc = src('common/CustomRruleSheet');
  const extractMethod = name => {
    const start = sheetSrc.indexOf('  ' + name + '(');
    assert.ok(start > 0, 'missing ' + name);
    let depth = 0, i = sheetSrc.indexOf('{', start);
    for (; i < sheetSrc.length; i++) {
      if (sheetSrc[i] === '{') depth++;
      else if (sheetSrc[i] === '}' && --depth === 0) break;
    }
    return sheetSrc.slice(start, i + 1);
  };
  const SheetLogic = load('class SheetLogic {\n' +
    ['private codeFromGetDay', 'private maxDayOfMonth', 'aboutToAppear', 'private composeRrule']
      .map(extractMethod).join('\n') + '\n}',
    { RruleUtil, IcsUtil }, 'SheetLogic'
  );
  const s1 = Object.assign(new SheetLogic(), {
    initRrule: 'FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1;UNTIL=20320501',
    anchorMs: dt(2026, 5, 1), isAllDay: true
  });
  s1.aboutToAppear();
  assert.equal(s1.composeRrule(), 'FREQ=YEARLY;INTERVAL=2;BYMONTH=5;BYMONTHDAY=1;UNTIL=20320501');

  const s2 = Object.assign(new SheetLogic(), {
    initRrule: 'FREQ=YEARLY;BYMONTH=5;BYDAY=2SU;COUNT=4',
    anchorMs: dt(2026, 5, 10, 9, 0), isAllDay: false
  });
  s2.aboutToAppear();
  assert.equal(s2.composeRrule(), 'FREQ=YEARLY;BYMONTH=5;BYDAY=2SU;COUNT=4');

  const s3 = Object.assign(new SheetLogic(), {
    initRrule: 'FREQ=MONTHLY;BYMONTHDAY=-1',
    anchorMs: dt(2026, 1, 31), isAllDay: true
  });
  s3.aboutToAppear();
  assert.equal(s3.composeRrule(), 'FREQ=MONTHLY;BYMONTHDAY=-1');

  console.log('✅ 自定义循环日程与待办全链路验证通过（展开、RFC 5545 协议、编辑回写、周期推进、自动完结与 UI 规则合成）');
}

runAsync().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
