// Node 22.13+。加载实际 ArkTS 方法，替换测试不需要的系统界面依赖。
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const assert = require('node:assert/strict');
const source = name => readFileSync(join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
function compile(code, deps, result) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, ''));
  return Function(...Object.keys(deps), js + '\nreturn ' + result)(...Object.values(deps));
}
const { addLocalDays, dayStartMs } = compile(source('common/LunarUtil'), {}, '{addLocalDays, dayStartMs}');
const timeline = compile(source('common/TimelineUtil'), { addLocalDays }, 'TimelineUtil');
const rules = compile(source('common/RruleUtil'), { addLocalDays }, 'RruleUtil');
const ics = compile(source('common/IcsUtil'), { addLocalDays }, 'IcsUtil');
const index = source('pages/Index');
function method(signature) {
  const start = index.indexOf('  private ' + signature + '(');
  assert.notEqual(start, -1);
  return index.slice(start, index.indexOf('\n  }', start) + 4);
}
const Grid = compile('class Grid {\n' + ['buildMonthCells', 'weekStripDays', 'buildEventsByDay',
  'eventsOfDate'].map(method).join('\n') + '}', {
  addLocalDays, MonthCell: class {}, LunarUtil: { lunarDayText: () => '' }, normalizeSingleDayIfFestival: () => null,
  HolidayUtil: { getHoliday: () => null }, LogUtil: { write() {} }
}, 'Grid');
const grid = Object.assign(new Grid(), { startOfDay: dayStartMs });
const local = (m, d, h = 0) => new Date(2026, m - 1, d, h).getTime();
for (const zone of ['America/New_York', 'Asia/Shanghai']) {
  process.env.TZ = zone;
  for (const [month, day, hours] of [[3, 8, 23], [11, 1, 25]]) {
    const start = local(month, day);
    const end = local(month, day + 1);
    assert.equal((end - start) / 3600000, zone === 'Asia/Shanghai' ? 24 : hours);
    grid.selectedDate = start;
    grid.events = [{ startTime: local(month, day - 1, 21), endTime: end }];
    grid.buildEventsByDay();
    const cells = grid.buildMonthCells(2026, month - 1);
    assert.deepEqual(cells.filter(c => c.hasEvents).map(c => c.dateMs), [local(month, day - 1), start]);
    assert.equal(cells.length, 42);
    const first = new Date(cells[0].dateMs);
    assert.equal(first.getDay(), 1);
    cells.forEach((c, i) => assert.equal(c.dateMs,
      new Date(first.getFullYear(), first.getMonth(), first.getDate() + i).getTime()));
    assert.deepEqual(grid.weekStripDays().map(c => c.dateMs),
      Array.from({length: 7}, (_, i) => local(month, day - 6 + i)));
    const weekly = rules.expand('FREQ=WEEKLY;BYDAY=SU;COUNT=3', local(month, day - 7, 9),
      local(month, day - 8), local(month, day + 9), [], 10);
    assert.deepEqual(weekly, [-7, 0, 7].map(offset => local(month, day + offset, 9)));
    assert.equal(ics.incForRrule('FREQ=DAILY', local(month, day - 1, 9)), local(month, day, 9));
    assert.equal(ics.incForRrule('FREQ=WEEKLY', local(month, day - 7, 9)), local(month, day, 9));
    assert.equal(ics.incForRrule('FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR', local(month, day - 2, 9)),
      local(month, day + 1, 9));
    const blocks = timeline.build([{startTime: local(month, day, 23), endTime: end},
      {startTime: end, endTime: end + 3600000}], start).blocks;
    assert.equal(blocks.length, 1);
    assert.equal(blocks[0].topRatio, 23 / 24);
    assert.equal(blocks[0].topRatio + blocks[0].heightRatio, 1);
    assert.equal(timeline.nowRatio(local(month, day, 12)), 0.5);
  }
  console.log(zone, '月格、周条、重复事件、跨日裁切、时间轴通过');
}
