const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');

function load(name, deps) {
  const src = readFileSync(join(__dirname, '../entry/src/main/ets/common', name + '.ets'), 'utf8')
    .replace(/^import .*$/gm, '').replace(/^export /gm, '');
  return Function(...Object.keys(deps), stripTypeScriptTypes(src) + '\nreturn ' + name)(...Object.values(deps));
}

async function run() {
  const now = Date.now();
  const later = now + 60 * 60000;
  let writes = 0;
  let reads = 0;
  const stored = [{ id: 1, identifier: 'personal' }];
  const cal = {
    getAccount: () => ({ name: 'synccalendar.todo.reminder', type: 1 }),
    getConfig: () => ({ color: 0xff6a4c93 | 0, enableReminder: false }),
    setConfig: async () => { throw Error('不应重设提醒'); },
    getEvents: async () => { reads++; return stored.slice(); },
    addEvent: async e => { writes++; stored.push({ ...e, id: 2 }); },
    updateEvent: async () => { writes++; },
    deleteEvents: async ids => {
      for (const id of ids) {
        assert.equal(id, 2);
        stored.splice(stored.findIndex(e => e.id === id), 1);
      }
    }
  };
  const cm = { getAllCalendars: async () => [cal] };
  const deps = {
    calendarManager: { getCalendarManager: () => cm, CalendarType: { LOCAL: 1 }, EventType: { NORMAL: 1 } },
    hilog: { warn() {}, error() {} }, LogUtil: { write() {} },
    normalizeSingleDayIfFestival: () => null
  };
  const fallback = load('TodoReminderMirror', deps);
  fallback.hasPermission = async () => true;
  const mirror = load('SystemCalendarMirror', deps);
  const backup = load('SystemCalendarImport', {
    ...deps, AppSettings: { getSysCalMode: async () => 'backup' },
    TodoReminderMirror: fallback, SystemCalendarMirror: mirror
  });
  mirror.backupTargetRef = async () => ({ calKey: 'a_0', href: '/a/' });
  assert.equal(await backup.importIfNeeded({}), 0);
  assert.equal(reads, 0, '备份不读取托管日历');
  const todo = { id: 12, kind: 'todo', calKey: 'a_0', title: '测试', location: '', description: '',
    dtstart: later, startTime: later + 60000, isAllDay: false, reminders: [-1, -1] };
  for (let i = 0; i < 3; i++) {
    assert.equal(await fallback.sync({}, [todo], new Set(), []), 1);
  }
  assert.equal(writes, 1);
  assert.deepEqual(stored[1].reminderTime, [0]);
  stored[1].startTime = now - 1000;
  await fallback.clearAll({});
  assert.deepEqual(stored.map(e => e.id), [1]);
  assert(fallback.wasScheduled('todo', 12, now - 1000));
  assert(!fallback.wasScheduled('todo', 12, later));

  await mirror.ensureCalendar(cm, cal.getAccount().name, { color: '#6A4C93' }, 0);
  const src = { ...todo, kind: 'event', reminders: [5, 5, 15] };
  const want = mirror.toSystemEvent(src, 'book|uid@1', later, later + 1000);
  assert.deepEqual(want.reminderTime, [5, 15]);
  const snap = { sysId: 10, reminderPlan: mirror.planKey(src, want) };
  const cur = { ...want, id: 10, reminderTime: [5] };
  mirror.respectDismissal(cur, want, snap, snap.reminderPlan);
  assert.deepEqual(want.reminderTime, [5], '同一实例不重排已移除的提醒');
  assert.equal(mirror.diffOf(cur, want), '');
  const changed = { ...src, reminders: [10] };
  const edited = mirror.toSystemEvent(changed, 'book|uid@1', later, later + 1000);
  mirror.respectDismissal(cur, edited, snap, mirror.planKey(changed, edited));
  assert.deepEqual(edited.reminderTime, [10]);
  const next = mirror.toSystemEvent(src, 'book|uid@2', later + 86400000, later + 86401000);
  mirror.respectDismissal(cur, next, snap, mirror.planKey(src, next));
  assert.deepEqual(next.reminderTime, [5, 15]);
  const passed = mirror.toSystemEvent(src, 'book|uid@1', now + 60000, later);
  assert.equal(mirror.diffOf({ ...passed, reminderTime: [5, 15] }, passed), '');
  console.log('已验证托管隔离、过期回收、重复刷新、单次取消和下期提醒');
}
run().catch(err => { console.error(err); process.exitCode = 1; });
