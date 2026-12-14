const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');

// 运行真实的布局、卡片组装和推送代码。两次 factory() 对应主进程和卡片扩展。
const src = ['TimelineUtil', 'CardDataService'].map(name =>
  readFileSync(join(__dirname, '../entry/src/main/ets/common', name + '.ets'), 'utf8')
    .replace(/^import .*$/gm, '').replace(/^export /gm, '')).join('\n');
const ctx = { filesDir: '/app' };
const files = new Map();
let saved = 'desktop';
let running = ['desktop', 'negative'];
let eventReads = 0, todoReads = 0, send, hold;
const writes = [], logs = [];
const start = new Date().setHours(10, 0, 0, 0);
const base = { id: 1, title: '旧标题', calName: '工作', color: 'red', startTime: start,
  endTime: start + 3600000, isAllDay: false, location: '办公室', writable: true };
const todo = { ...base, id: 2, kind: 'todo', completed: false };
const deps = {
  fs: { OpenMode: {}, accessSync: path => files.has(path), readTextSync: path => files.get(path),
    openSync: path => ({ fd: path }), writeSync: (fd, data) => files.set(fd, data), closeSync() {},
    renameSync: (from, to) => { files.set(to, files.get(from)); files.delete(from); }, unlinkSync: p => files.delete(p) },
  preferences: { getPreferences: async () => ({ get: async () => saved, put: async (_, value) => { saved = value; }, flush: async () => {} }) },
  formBindingData: { createFormBindingData: data => data },
  formProvider: {
    getPublishedRunningFormInfos: async () => running.map(formId => ({ formId })),
    updateForm: async (id, data) => { if (send) await send(id); writes.push({id, data}); },
    setFormNextRefreshTime: async () => {}
  },
  CalendarDataService: {
    loadSources: async () => [],
    loadTodos: async () => { todoReads++; return [{ ...todo }]; },
    loadEvents: async () => { eventReads++; const snap = [{ ...base }]; if (hold) await hold(); return snap; }
  },
  AppSettings: { getCardDaysRange: async () => 3, getShowTodosInCalendar: async () => true, getDisplayStyle: async () => 'timeline' },
  LogUtil: { init() {}, write: msg => logs.push(msg) }, LunarUtil: { lunarDayText: () => '' },
  normalizeSingleDayIfFestival: () => null,
  addLocalDays: (ms, n) => { const date = new Date(ms); return date.setDate(date.getDate() + n); }
};
const factory = Function(...Object.keys(deps), stripTypeScriptTypes(src) + '\nreturn CardDataService');
const create = () => factory(...Object.values(deps));
const latest = id => writes.findLast(w => w.id === id).data;
// ArkUI 会按分组 key 复用旧视图。起止时间相同的事件编辑后也要重新渲染。
for (const size of [4, 6]) {
  const widget = readFileSync(join(__dirname, '../entry/src/main/ets/pages/widget/Widget' + size + 'x4.ets'), 'utf8');
  const method = 'w' + size + 'GroupKey';
  const begin = widget.indexOf('  private ' + method + '(');
  assert.ok(begin >= 0);
  const end = widget.indexOf('\n  }', begin);
  const View = Function(stripTypeScriptTypes('class View {\n' + widget.slice(begin, end) + '\n  }\n}') + '\nreturn View;')();
  const view = new View();
  const key = changes => view[method]({blocks: [{eventKey: 'l1_10', ...base, ...changes}]}, 0.2, 0.3);
  for (const change of [{title: '不同标题'}, {location: '另一地点'}, {color: 'blue'}, {isNow: true}]) {
    assert.notEqual(key(change), key({}));
  }
}
async function run() {
  const app = create(), extension = create();
  await app.pushToAllForms(ctx);
  assert.deepEqual(writes.map(w => w.id).sort(), ['desktop', 'negative'], logs.join('\n'));
  assert.equal(eventReads, 1);
  assert.equal(todoReads, 1);
  await extension.registerForm(ctx, 'negative');
  assert.equal(saved, 'desktop,negative');
  await extension.registerForm(ctx, 'preview');
  await extension.unregisterForm(ctx, 'preview');
  running = null; // 系统查询暂时失败，模拟进程重启后只唤醒负一屏
  await create().onSystemUpdate(ctx, 'negative');
  assert.deepEqual(writes.slice(-2).map(w => w.id).sort(), ['desktop', 'negative']);
  running = ['desktop', 'negative'];
  extension.setCardDays('negative', 1);
  extension.setDayOffset('negative', 1);
  extension.saveView(ctx, 'negative');
  await app.pushToAllForms(ctx);
  assert.equal(latest('negative').dayOffset, 1);
  assert.equal(latest('negative').cardDays, 1);
  assert.equal(latest('desktop').cardDays, 3);
  assert.equal(latest('desktop').dayOffset, 0);
  app.setPendingTodo(2, true);
  await app.pushToAllForms(ctx);
  for (const id of running) {
    assert.equal(latest(id).todoCount, 0);
    assert.equal(JSON.parse(latest(id).monthGridJson).find(d => d.isToday).todoCount, 0);
  }
  app.setPendingTodo(2);
  await app.pushToAllForms(ctx);
  assert.equal(latest('negative').todoCount, 1);
  let release, signal;
  const started = new Promise(r => { signal = r; });
  hold = () => new Promise(r => { release = r; signal(); });
  const first = app.pushForm(ctx, 'desktop');
  await started;
  hold = undefined;
  base.title = '新标题';
  const burst = Array.from({ length: 10 }, () => app.pushToAllForms(ctx));
  const before = todoReads;
  release();
  await Promise.all([first, ...burst]);
  assert.equal(todoReads - before, 1);
  assert.equal(JSON.parse(latest('desktop').timelineJson)[0].title, '新标题');
  let attempts = 0;
  send = id => { if (id === 'negative' && !attempts++) throw { code: 16500050 }; };
  await app.pushToAllForms(ctx);
  assert.equal(attempts, 2);
  send = id => { if (id === 'negative') throw { code: 16501001 }; };
  await extension.pushToAllForms(ctx);
  assert.equal(saved, 'desktop');
  assert.equal(latest('desktop').dayOffset, 0);
  const now = Date.now;
  Date.now = () => start;
  try {
    assert.equal(app.calcNextRefreshMinutes([{...base, endTime: start + 45 * 60000}]), 5);
    assert.equal(app.calcNextRefreshMinutes([], []), 30);
    assert.equal(app.calcNextRefreshMinutes([], [{...todo, endTime: start + 7 * 60000}]), 7);
    assert.equal(app.calcNextRefreshMinutes([{...base, endTime: start + 60000}]), 5);
  } finally { Date.now = now; }
  console.log('桌面/负一屏发现、跨进程视图、勾选回滚、并发刷新、临时错误重试与截止时间通过');
}
run().catch(err => { console.error(err, logs.slice(-5)); process.exitCode = 1; });
