// 直接执行 ArkTS 业务方法，替换网络、系统 UI 与数据库。
const assert = require('node:assert/strict');
const { join } = require('node:path');
const { readFileSync } = require('node:fs');
const { stripTypeScriptTypes } = require('node:module');
const src = file => readFileSync(join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8');
function load(code, deps, result) {
  const js = stripTypeScriptTypes(code.replace(/^import .*$/gm, '').replace(/^export /gm, ''));
  return Function(...Object.keys(deps), js + '\nreturn ' + result)(...Object.values(deps));
}
const LogUtil = { write() {} };
const ics = load(src('common/IcsUtil'), {}, 'IcsUtil');
const sample = ['BEGIN:VCALENDAR', 'BEGIN:VTODO', 'UID:a', 'SUMMARY:A', 'LOCATION:room',
  'CATEGORIES:work', 'DTSTART:20260606T121500Z', 'RRULE:FREQ=DAILY', 'END:VTODO',
  'BEGIN:VTODO', 'UID:b', 'LOCATION:other', 'END:VTODO', 'END:VCALENDAR'].join('\r\n');
const untouched = ics.rewriteTodoFields(sample, 'a', 'edited', '', 0);
assert.match(untouched, /LOCATION:room/);
assert.match(untouched, /CATEGORIES:work/);
const cleared = ics.rewriteTodoFields(sample, 'a', 'edited', '', 0, 0, '', '', [], '', '',
  false, false, -1, true, true);
assert.doesNotMatch(cleared, /LOCATION:room|CATEGORIES:/);
assert.match(cleared, /LOCATION:other/);
const removed = ics.rewriteTodoRecurrence(sample, 'a', '', 0, 0);
assert.doesNotMatch(removed, /RRULE:/);
assert.match(removed, /DTSTART:20260606T121500Z/);

async function run() {
  const { DavClient, DavHttpError } = load(src('common/DavClient'), {}, '{DavClient,DavHttpError}');
  const wrap = s => '<d:multistatus xmlns:d="DAV:">' + s + '</d:multistatus>';
  const block = '<d:response><d:href>/a</d:href></d:response>';
  DavClient.checkReport(wrap(''), 0);
  DavClient.checkReport('<d:multistatus xmlns:d="DAV:"/>', 0);
  DavClient.checkReport(wrap(block), 1);
  for (const body of ['<html>error</html>', wrap(block).slice(0, -3), wrap(block),
    wrap('<d:response>'), wrap('<d:number-of-matches-within-limits/>')]) {
    assert.throws(() => DavClient.checkReport(body, 0));
  }
  const deletions = [];
  let cards = [];
  const contactCode = src('common/ContactService');
  const contacts = load(contactCode.slice(contactCode.indexOf('export class BookSyncResult')), {
    TYPE_CARDDAV: 'card', LogUtil, DavHttpError, VCardUtil: { parse: () => null },
    DavClient: { authHeader: () => '', normalizeHref: s => s },
    DavCardDavClient: { reportCards: async () => cards },
    ContactDb: {
      listByBookForSync: async () => [{ id: 42, href: 'draft', dirty: 1 }, { href: 'gone', dirty: 0 }],
      removeByHrefs: async (_, book, hrefs) => deletions.push([book, hrefs]), count: async () => 1
    }
  }, 'ContactService');
  const book = { type: 'card', calendarHrefs: ['book'], calendarNames: ['A'] };
  const retries = [];
  contacts.pushContact = async (_, id) => { retries.push(id); return true; };
  await contacts.syncAccount({}, book, false);
  assert.deepEqual(retries, [42]);
  assert.deepEqual(deletions, [['book', ['gone']]]);
  cards = [{ href: 'bad', ics: 'truncated' }];
  assert.equal((await contacts.syncAccount({}, book, false)).ok, false);
  assert.equal(deletions.length, 1);
  assert.deepEqual(retries, [42], 'incomplete remote reports must not trigger uploads');

  const acc = { id: 'a', calendarHrefs: ['todos'], calendarNames: ['tasks'], calendarColors: ['red'],
    calendarWritable: ['1'], calendarComps: ['todo'], calendarFailCount: [0], calendarNextRetry: [0] };
  const latest = structuredClone(acc);
  latest.calendarHrefs.unshift('new');
  latest.calendarColors.unshift('green');
  let tags = { a_0: 'old' };
  let requests = 0;
  const engine = load(src('common/SyncEngine'), {
    LogUtil, DavHttpError,
    DavClient: { authHeader: () => '', propfindCtag: async () => 'new',
      reportTodos: async () => { if (++requests === 1) throw Error('timeout'); return []; } },
    AppSettings: { isFullRefetchPending: async () => false, getCalendarCtags: async () => ({...tags}),
      setCalendarCtags: async (_, value) => { tags = value; } },
    AccountStore: { updateLatest: async (_, fn) => fn([latest]) },
    EventDb: { applyRemote: async () => 'ok' }
  }, 'SyncEngine');
  engine.refreshCalendarColors = async () => true;
  engine.pushDirtyForAccount = async () => {};
  await engine.syncAccountInner({}, acc);
  assert.equal(tags.a_0, '');
  assert.equal(latest.calendarFailCount[1], 1);
  assert.deepEqual(latest.calendarColors, ['green', 'red']);
  assert.deepEqual(latest.calendarHrefs, ['new', 'todos']);
  acc.calendarNextRetry[0] = 0;
  await engine.syncAccountInner({}, acc);
  assert.equal(requests, 2);
  assert.equal(tags.a_0, 'new');
  assert.equal(latest.calendarFailCount[1], 0);
  const parent = { id: 1, kind: 'todo', calKey: 'book1', uid: 'a', rrule: '' };
  const rows = [parent, { id: 2, parentUid: 'a', calKey: 'book1' },
    { id: 3, parentUid: 'a', calKey: 'book2' }, { id: 4, parentUid: 'a', calKey: 'book1' }];
  const service = load(src('common/TodoService'), { LogUtil,
    EventDb: { queryById: async () => parent, queryTodos: async () => rows }
  }, 'TodoService');
  const writes = [];
  rows.forEach(row => { row.rrule = ''; });
  service.setCompleted = async (_, id) => { writes.push(id); return id !== 4; };
  const result = await service.completeTodo({}, 1);
  assert.deepEqual(writes, [1, 2, 4]);
  assert.equal(result.childrenTotal, 2);
  assert.equal(result.childrenCompleted, 1);
  parent.rrule = 'FREQ=DAILY';
  let rounds = 0;
  service.completeRecurringRound = async () => { rounds++; return 12345; };
  const results = await Promise.all([service.completeTodo({}, 1), service.completeTodo({}, 1)]);
  assert.equal(rounds, 1);
  assert.deepEqual(results.map(r => r.nextDue), [12345, 12345]);
  assert.deepEqual(writes, [1, 2, 4]);

  const page = src('pages/TodoEditPage');
  const save = page.slice(page.indexOf('  private async save()'), page.indexOf('  private hrefOf('));
  const calls = [];
  const Editor = load('class Editor {\n' + save + '}', {
    AppStorage: { setOrCreate() {} },
    TodoService: {
      createTodo: async () => { calls.push('create'); return 7; },
      updateTodo: async () => { calls.push('update'); return true; },
      setRecurrence: async (_, id) => { calls.push(id); return calls.length > 2; }
    }
  }, 'Editor');
  const editor = Object.assign(new Editor(), {
    title: 'task', creating: true, hasDue: true, dueMs: 12345, reminders: [],
    recur: 'FREQ=DAILY', savedRecur: '', hrefOf: () => '/todos/', bookNameOf: () => 'work',
    refreshCardsAndReminders: async () => {},
    getUIContext: () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast() {} }),
      getRouter: () => ({ back: () => calls.push('back') }) })
  });
  await editor.save();
  assert.deepEqual(calls, ['create', 7]);
  await editor.save();
  assert.deepEqual(calls, ['create', 7, 7, 'back']);
  console.log('列表完整性、字段清空、跨日历隔离、循环推进和失败重试通过');
}
run().catch(err => { console.error(err); process.exitCode = 1; });
