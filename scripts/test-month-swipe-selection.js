// 用首页的实际翻页方法，覆盖循环翻页、选日和异步刷新。
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const index = readFileSync(join(__dirname, '../entry/src/main/ets/pages/Index.ets'), 'utf8');
function method(name) {
  const start = index.indexOf('  private ' + name + '(');
  assert.ok(start >= 0, name);
  return index.slice(start, index.indexOf('\n  }', start) + 4);
}
const methods = ['addMonths', 'handleSwiperChange', 'rebuildPagesFor', 'selectDayCell',
  'switchDay', 'switchWeek', 'finishDayPan', 'scheduleMonthReload', 'cancelMonthReload', 'monthPageKey',
  'async reloadEvents'].map(method);
const timers = new Map();
let id = 0;
const data = {};
const Page = Function('setTimeout', 'clearTimeout', 'addLocalDays', 'CalendarDataService',
  'AppSettings', 'LogUtil', 'return ' + stripTypeScriptTypes('class Page {\n' + methods.join('\n') + '\n}'))(
  fn => { timers.set(++id, fn); return id; }, key => timers.delete(key),
  (ms, days) => { const d = new Date(ms); return d.setDate(d.getDate() + days); },
  data, { getShowTodosInCalendar: async () => false }, { write() {} });

function makePage(year, month, day) {
  timers.clear();
  const page = Object.assign(new Page(), {
    displayYear: year, displayMonth: month, monthSlot: 1, monthDataVersion: 0,
    monthReloadTimer: -1, builds: 0, todos: [], events: [], loading: false,
    buildMonthCells(y, m) { this.builds++; return [{ year: y, month: m }]; },
    rebuildDayTimeline() {}, buildEventsByDay() {}, async readTodos() {},
    getUIContext() { return { getHostContext: () => ({}) }; },
    startOfDay(ms) { return new Date(ms).setHours(0, 0, 0, 0); }
  });
  page.rebuildPagesFor(year, month);
  page.selectDayCell(new Date(year, month, day).getTime());
  return page;
}
function checkPages(page) {
  for (const offset of [-1, 0, 1]) {
    const d = new Date(page.displayYear, page.displayMonth + offset, 1);
    const cells = page.monthPages[(page.monthSlot + offset + 3) % 3];
    assert.deepEqual(cells, [{ year: d.getFullYear(), month: d.getMonth() }]);
  }
}
function swipe(page, delta) {
  const slot = (page.monthSlot + delta + 3) % 3;
  const current = page.monthPages[slot];
  const before = page.builds;
  page.handleSwiperChange(slot);
  page.handleSwiperChange(slot); // 重复回调不应二次翻月
  assert.equal(page.builds, before + 1);
  assert.equal(page.monthPages[slot], current);
  checkPages(page);
  assert.equal(timers.size, 1);
}
function migrate(preferredDay, y, m, delta) {
  const page = makePage(y, m, 1);
  page.preferredDay = preferredDay;
  swipe(page, delta);
  return { ms: page.selectedDate, y: page.displayYear, m: page.displayMonth };
}

const page = makePage(2026, 11, 31);
for (const [step, date] of [[1, '2027-01-31'], [1, '2027-02-28'], [1, '2027-03-31'],
  [-1, '2027-02-28'], [-1, '2027-01-31'], [-1, '2026-12-31'], [-1, '2026-11-30']]) {
  swipe(page, step);
  assert.equal(fmt(page.selectedDate), date);
  page.rebuildPagesFor(page.displayYear, page.displayMonth);
  checkPages(page);
}
page.selectDayCell(new Date(2026, 10, 15).getTime());
swipe(page, 1);
assert.equal(fmt(page.selectedDate), '2026-12-15');
page.selectDayCell(new Date(2026, 11, 31).getTime());
page.finishDayPan({ offsetX: 22, offsetY: 0 });
page.finishDayPan({ offsetX: -60, offsetY: 90 });
assert.equal(fmt(page.selectedDate), '2026-12-31');
for (const mode of ['3days', '7days']) {
  page.topRangeMode = mode;
  page.finishDayPan({ offsetX: -120, offsetY: 1 });
  assert.equal(fmt(page.selectedDate), '2026-12-31');
}
page.topRangeMode = '';
page.finishDayPan({ offsetX: -120, offsetY: 5 });
assert.equal(fmt(page.selectedDate), '2027-01-01');
page.finishDayPan({ offsetX: 120, offsetY: 5 });
assert.equal(fmt(page.selectedDate), '2026-12-31');
page.switchDay(1);
assert.equal(fmt(page.selectedDate), '2027-01-01');
checkPages(page);
page.switchWeek(-1);
assert.equal(fmt(page.selectedDate), '2026-12-25');
checkPages(page);
page.cancelMonthReload();
assert.equal(timers.size, 0);

// 月格复用时保留待办进度变化，全月页有日程时重新绑定点击对象。
const cell = { dateMs: 1000, isToday: false, hasEvents: true, todoProgress: '0/2' };
const gridKey = page.monthPageKey([cell], 0, false);
const fullKey = page.monthPageKey([cell], 0, true);
page.monthDataVersion++;
assert.equal(page.monthPageKey([cell], 0, false), gridKey);
assert.notEqual(page.monthPageKey([cell], 0, true), fullKey);
cell.todoProgress = '1/2';
assert.notEqual(page.monthPageKey([cell], 0, false), gridKey);
cell.todoProgress = '0/2';
cell.hasEvents = false;
assert.notEqual(page.monthPageKey([cell], 0, false), gridKey);

async function checkReload() {
  const screen = makePage(2026, 11, 14);
  let finish;
  data.loadEvents = () => new Promise(resolve => { finish = resolve; });
  const request = screen.reloadEvents(true);
  await Promise.resolve();
  swipe(screen, 1);
  swipe(screen, 1);
  finish(['old']);
  await request;
  assert.deepEqual(screen.events, []);
  assert.equal(screen.loading, false);
  data.loadEvents = async () => ['new'];
  await screen.reloadEvents(true);
  assert.deepEqual(screen.events, ['new']);
  assert.equal(timers.size, 0);
  checkPages(screen);
}
function fmt(ms) {
  const d = new Date(ms);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}

let pass = 0, fail = 0;
function ok(name, cond, extra) {
  if (cond) { console.log('  ✅', name); pass++; }
  else { console.log('  ❌', name, extra); fail++; }
}

// 1. 偏好 31 号：1/31 → 2/28 → 3/31（回到 31！）
let pref = 31, y = 2026, m = 0, cur = new Date(2026, 0, 31).getTime(), log = [];
for (let i = 0; i < 4; i++) {
  const r = migrate(pref, y, m, 1);
  cur = r.ms; y = r.y; m = r.m;
  log.push(fmt(cur));
}
console.log('  偏好31号连续翻月:', log.join(' → '));
ok('1/31→2/28→3/31→4/30（月底语义保留）',
  log[0] === '2026-02-28' && log[1] === '2026-03-31' && log[2] === '2026-04-30',
  log.join(','));
ok('第4次翻到5月回到31', log[3] === '2026-05-31', log[3]);

// 2. 偏好 15 号：一直稳定
pref = 15; y = 2026; m = 0; log = [];
for (let i = 0; i < 6; i++) {
  const r = migrate(pref, y, m, 1);
  y = r.y; m = r.m; log.push(fmt(r.ms));
}
ok('偏好15号稳定', log.every(s => s.endsWith('-15')), log.join(','));

// 3. 用户点 2/28 后偏好变 28，翻到 3 月应是 28 号
pref = 28; y = 2026; m = 1;
let r = migrate(pref, y, m, 1);
ok('点过28号后翻月为3/28', fmt(r.ms) === '2026-03-28', fmt(r.ms));

// 4. 闰年偏好 31
pref = 31; y = 2028; m = 0;
r = migrate(pref, y, m, 1);
ok('闰年 1/31 → 2/29', fmt(r.ms) === '2028-02-29', fmt(r.ms));
r = migrate(pref, 2028, 1, 1);
ok('闰年 2/29 → 3/31', fmt(r.ms) === '2028-03-31', fmt(r.ms));

// 5. 往前翻同样保留
pref = 31; y = 2026; m = 2;  // 3月
r = migrate(pref, y, m, -1);
ok('3/31 上月 → 2/28', fmt(r.ms) === '2026-02-28', fmt(r.ms));
r = migrate(pref, 2026, 1, -1);
ok('2/28 再上月 → 1/31', fmt(r.ms) === '2026-01-31', fmt(r.ms));

console.log(`\n结果：通过 ${pass}，失败 ${fail}`);
if (fail) process.exitCode = 1;
checkReload().then(() => console.log("循环翻页、跨月选日和旧请求丢弃验证通过"));
