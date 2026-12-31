const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');

const src = readFileSync(join(__dirname, '../entry/src/main/ets/common/ReminderService.ets'), 'utf8')
  .replace(/^import .*$/gm, '')
  .replace(/^export /gm, '');

const publishedAgents = [];
const publishedNotifications = [];
const queryCalls = [];
let eventList = [];
let todoList = [];
let mutedKeys = [];
let mirroredSet = new Set();
let lastTick = 0;
let mirrorClearCount = 0;
let mirrorSyncCalls = [];
let managedSet = new Set();
let mirrorHasPerm = true;
let publishError = null;

const deps = {
  hilog: { warn: () => {}, error: () => {}, info: () => {} },
  reminderAgentManager: {
    ReminderType: { REMINDER_TYPE_CALENDAR: 1 },
    cancelAllReminders: async () => {},
    getValidReminders: async () => [],
    publishReminder: async req => {
      if (publishError !== null) {
        throw publishError;
      }
      publishedAgents.push(req);
    }
  },
  TodoReminderMirror: {
    hasPermission: async () => mirrorHasPerm,
    isManaged: (kind, id) => managedSet.has(`${kind}_${id}`),
    wasScheduled: () => false,
    sync: async (_, rows, mirrored, muted) => {
      mirrorSyncCalls.push({ rows, mirrored, muted });
      managedSet = new Set(rows.filter(e => !muted.includes(e.calKey) && (e.kind === 'todo' || !mirrored.has(e.calKey))).map(e => `${e.kind}_${e.id}`));
      return managedSet.size;
    },
    clearAll: async () => { mirrorClearCount++; }
  },
  notificationManager: {
    SlotType: { SOCIAL_COMMUNICATION: 1 },
    ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 1 },
    addSlot: async () => {},
    cancelAll: async () => {},
    publish: async req => { publishedNotifications.push(req); }
  },
  EventDb: {
    queryRemindable: async (_, from, to) => {
      queryCalls.push({ kind: 'event', from, to });
      return eventList.filter(e => e.startTime >= from && e.startTime <= to);
    },
    queryRemindableTodos: async (_, from, to) => {
      queryCalls.push({ kind: 'todo', from, to });
      return todoList.filter(e => {
        const base = e.dtstart > 0 ? e.dtstart : e.startTime;
        return base >= from && base <= to;
      });
    }
  },
  AppSettings: {
    getMutedReminderKeys: async () => mutedKeys,
    getReminderTick: async () => lastTick,
    setReminderTick: async (_, v) => { lastTick = v; }
  },
  AccountStore: {
    loadAll: async () => [{ id: 1, name: '群晖日历', calendarNames: ['Inbox', 'Muted'] , calendarHrefs: ['/a', '/b'] }]
  },
  SystemCalendarMirror: {
    mirroredCalKeys: async () => mirroredSet
  },
  LogUtil: { write: () => {} }
};

const ReminderService = Function(...Object.keys(deps), stripTypeScriptTypes(src) + '\nreturn ReminderService')(...Object.values(deps));

async function run() {
  const realNow = Date.now;
  const now = new Date('2026-12-22T22:55:05+08:00').getTime();
  Date.now = () => now;
  try {
    mirroredSet = new Set(['1_0']);
    mutedKeys = ['1_1'];

    // 1) refreshReminders：
    //    - 已镜像本的日程跳过，已镜像本的待办不跳过，静音本的待办仍跳过
    //    - 有 dtstart 的待办按 dtstart 触发（文案含「开始」）；无 dtstart 的回退 startTime（文案含「到期」）
    eventList = [
      { id: 1, kind: 'event', calKey: '1_0', title: '镜像日程', dtstart: 0, startTime: now + 600000, reminder: -1, reminders: [-1] }
    ];
    const startTarget = now + 600000; // +10m
    const dueLater = now + 4200000;   // +70m（模拟 21:55 开始 / 22:55 截止）
    todoList = [
      { id: 2, kind: 'todo', calKey: '1_0', title: '起止镜像待办', dtstart: startTarget, startTime: dueLater, reminder: -1, reminders: [-1] },
      { id: 3, kind: 'todo', calKey: '1_1', title: '静音待办', dtstart: 0, startTime: now + 600000, reminder: -1, reminders: [-1] },
      { id: 4, kind: 'todo', calKey: '1_0', title: '仅截止待办', dtstart: 0, startTime: startTarget, reminder: -1, reminders: [-1] }
    ];
    const count = await ReminderService.refreshReminders({});
    assert.equal(count, 2);
    const startAgent = publishedAgents.find(r => r.content.includes('起止镜像待办'));
    const dueAgent = publishedAgents.find(r => r.content.includes('仅截止待办'));
    const expectedStart = new Date(startTarget);
    assert.ok(startAgent);
    assert.equal(startAgent.title, '待办提醒');
    assert.equal(startAgent.dateTime.hour, expectedStart.getHours());
    assert.equal(startAgent.dateTime.minute, expectedStart.getMinutes());
    assert.match(startAgent.content, /现在开始/);
    assert.ok(dueAgent);
    assert.equal(dueAgent.title, '待办提醒');
    assert.match(dueAgent.content, /现在到期/);

    // 2) tickReminders（应用内降级模式）：
    //    - 下界必须是 from（不能是 now），刚过点的提醒必须触发
    //    - 已镜像本的待办不跳过，日程跳过
    //    - 有 dtstart 的待办按 dtstart 触发（即使截止在 1 小时后）
    //    - 未到点的提醒不提前触发
    ReminderService.agentAvailable = false;
    lastTick = now - 15000;
    const justPassed = now - 5000; // 刚过 5 秒
    eventList = [
      { id: 10, kind: 'event', calKey: '1_0', title: '镜像已到日程', dtstart: 0, startTime: justPassed, reminder: -1, reminders: [-1] },
      { id: 11, kind: 'event', calKey: '2_0', title: '普通已到日程', dtstart: 0, startTime: justPassed, reminder: -1, reminders: [-1] }
    ];
    todoList = [
      { id: 12, kind: 'todo', calKey: '1_0', title: '建行贺岁币', dtstart: justPassed, startTime: now + 3600000, reminder: -1, reminders: [-1] },
      { id: 13, kind: 'todo', calKey: '1_0', title: '未来待办', dtstart: now + 600000, startTime: now + 4200000, reminder: -1, reminders: [-1] },
      { id: 14, kind: 'todo', calKey: '1_1', title: '静音已到待办', dtstart: 0, startTime: justPassed, reminder: -1, reminders: [-1] },
      { id: 15, kind: 'todo', calKey: '1_0', title: '仅截止已到待办', dtstart: 0, startTime: justPassed, reminder: -1, reminders: [-1] }
    ];
    queryCalls.length = 0;
    const fired = await ReminderService.tickReminders({});
    assert.equal(fired, 3);
    assert.equal(queryCalls.find(c => c.kind === 'event').from, now - 15000);
    assert.equal(queryCalls.find(c => c.kind === 'todo').from, now - 15000);

    const eventNotif = publishedNotifications.find(n => n.content.normal.text.includes('普通已到日程'));
    const todoStartNotif = publishedNotifications.find(n => n.content.normal.text.includes('建行贺岁币'));
    const todoDueNotif = publishedNotifications.find(n => n.content.normal.text.includes('仅截止已到待办'));
    assert.ok(eventNotif, '未镜像的刚过点日程应触发通知');
    assert.equal(eventNotif.content.normal.title, '日程提醒');
    assert.match(eventNotif.content.normal.text, /现在开始/);
    assert.ok(todoStartNotif, '有开始时间的待办应按开始时间触发通知');
    assert.equal(todoStartNotif.content.normal.title, '待办提醒');
    assert.match(todoStartNotif.content.normal.text, /现在开始/);
    assert.ok(todoDueNotif, '仅截止时间的待办应回退按截止时间触发通知');
    assert.equal(todoDueNotif.content.normal.title, '待办提醒');
    assert.match(todoDueNotif.content.normal.text, /现在到期/);
    assert.equal(publishedNotifications.some(n => n.content.normal.text.includes('镜像已到日程')), false);
    assert.equal(publishedNotifications.some(n => n.content.normal.text.includes('静音已到待办')), false);
    assert.equal(publishedNotifications.some(n => n.content.normal.text.includes('未来待办')), false);

    // 3) 代理提醒可用时应清理系统日历兜底
    ReminderService.agentAvailable = null;
    publishError = null;
    mirrorClearCount = 0;
    eventList = [];
    todoList = [{ id: 20, kind: 'todo', calKey: '1_0', title: '代理正常待办', dtstart: startTarget, startTime: dueLater, reminder: -1, reminders: [-1] }];
    const okCount = await ReminderService.refreshReminders({});
    assert.equal(okCount, 1);
    assert.equal(mirrorClearCount, 1);

    // 4) 1700002 且池内为 0 时自动切换为系统日历兜底；已托管条目不再走应用内通知（不重复提醒）
    ReminderService.agentAvailable = null;
    publishError = { code: 1700002, message: 'quota zero' };
    mirrorSyncCalls = [];
    publishedNotifications.length = 0;
    lastTick = now - 15000;
    eventList = [
      { id: 30, kind: 'event', calKey: '2_0', title: '已托管日程', dtstart: 0, startTime: startTarget, reminder: -1, reminders: [-1] }
    ];
    todoList = [
      { id: 31, kind: 'todo', calKey: '1_0', title: '已托管待办', dtstart: startTarget, startTime: dueLater, reminder: -1, reminders: [-1] }
    ];
    const fallbackCount = await ReminderService.refreshReminders({});
    assert.equal(ReminderService.agentAvailable, false);
    assert.equal(fallbackCount, 2);
    assert.equal(mirrorSyncCalls.length, 1);
    assert.match(ReminderService.statusSummary(), /系统日历/);
    eventList[0].startTime = justPassed;
    todoList[0].dtstart = justPassed;
    const dupFired = await ReminderService.tickReminders({});
    assert.equal(dupFired, 0, '已由系统日历托管的条目不应再发应用内通知');

    console.log('提醒服务（开始时间优先/截止回退、镜像待办保留、降级模式待办查询与过点窗口、文案区分、系统日历兜底与防重复）验证通过');
  } finally {
    Date.now = realNow;
  }
}

run().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
