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
  const todoIcs = load(src('common/IcsUtil'), {
    RemoteEvent: class { constructor() { this.reminders = []; this.reminder = 0; } }
  }, 'IcsUtil');
  const lite = 'BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:probe\r\nEND:VTODO\r\nEND:VCALENDAR';
  const full = lite.replace('END:VTODO', 'BEGIN:VALARM\r\nTRIGGER:PT0S\r\nEND:VALARM\r\nEND:VTODO');
  let gets = 0;
  const alarmEngine = load(src('common/SyncEngine'), {
    IcsUtil: todoIcs,
    DavClient: { fileNameFromHref: DavClient.fileNameFromHref, getRawStrict: async url => {
      assert.equal(url, 'https://example.test/book/one.ics');
      gets++;
      return full;
    } }
  }, 'SyncEngine');
  const item = { href: '/book/one.ics', etag: 'v1', ics: lite };
  const cache = new Map();
  const read = () => alarmEngine.readTodoResource('https://example.test/book/', 'test', item, cache);
  assert.deepEqual((await read())[0].reminders, [-1]);
  cache.set('probe', { remotePath: 'one.ics', etag: 'v1', reminder: -1, reminders: [-1] });
  assert.equal((await read())[0].reminder, -1);
  assert.equal(gets, 1);
  item.etag = 'v2';
  await read();
  assert.equal(gets, 2);
  item.ics = lite.replace('UID:probe', 'UID:other');
  await assert.rejects(read, /原文与列表不一致/);
  const wrap = s => '<d:multistatus xmlns:d="DAV:">' + s + '</d:multistatus>';
  const block = '<d:response><d:href>/a</d:href></d:response>';
  DavClient.checkReport(wrap(''), 0);
  DavClient.checkReport('<d:multistatus xmlns:d="DAV:"/>', 0);
  DavClient.checkReport(wrap(block), 1);
  for (const body of ['<html>error</html>', wrap(block).slice(0, -3), wrap(block),
    wrap('<d:response>'), wrap('<d:number-of-matches-within-limits/>')]) {
    assert.throws(() => DavClient.checkReport(body, 0));
  }
  const acc = { id: 'a', calendarHrefs: ['todos'], calendarNames: ['tasks'], calendarColors: ['red'],
    calendarWritable: ['1'], calendarComps: ['todo'], calendarFailCount: [0], calendarNextRetry: [0] };
  const latest = structuredClone(acc);
  latest.calendarHrefs.unshift('new');
  latest.calendarColors.unshift('green');
  let tags = { a_0: 'old' };
  let requests = 0;
  const engine = load(src('common/SyncEngine'), {
    LogUtil, DavHttpError,
    SystemCalendarMirror: { bookIdOf: (_, href) => href },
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
  // 模拟首轮全量拉取，服务器没有 ctag。中断再启动只请求剩余日历本。
  const books = { ...structuredClone(acc), id: 'multi', calendarHrefs: ['one', 'two'],
    calendarComps: ['event', 'event'], calendarNames: ['A', 'B'], calendarFailCount: [0, 0],
    calendarNextRetry: [0, 0], lastSyncTime: '' };
  const pulled = [], committed = [];
  let mode = 'ok';
  const dav = {
    authHeader: () => '', reportEtags: async href => {
      pulled.push(href);
      return mode === 'ok' ? [] : [{ href: '/a.ics', etag: 'a', ics: '' }];
    },
    fillVerifiedBatch: async () => { if (mode === 'limited') throw new DavHttpError(429, 'limited'); },
    getRawStrict: async () => { throw new Error('offline'); },
    reportTodos: async () => { throw new Error('event books should skip VTODO'); }
  };
  const makeEngine = () => {
    const e = load(src('common/SyncEngine'), {
      LogUtil, DavHttpError, DavClient: dav,
      AppSettings: { isFullRefetchPending: async () => true, getCalendarCtags: async () => ({...tags}),
        setCalendarCtags: async (_, value) => { tags = {...value}; } },
      EventDb: { queryByCalKey: async () => [], applyRemote: async (_, key) => committed.push(key) }
    }, 'SyncEngine');
    e.pushDirtyForAccount = e.saveMetadata = e.refreshCalendarColors = async () => false;
    return e;
  };
  const first = makeEngine();
  first.setProgressListener('multi', p => {
    if (p.phase === 'book-complete') first.requestStop('multi');
  });
  await assert.rejects(first.syncAccountInner({}, books), /SYNC_STOPPED/);
  assert.deepEqual(committed, ['multi_0']);
  const second = makeEngine();
  await second.syncAccountInner({}, books);
  assert.deepEqual(pulled, ['one', 'two']);
  assert.deepEqual(committed, ['multi_0', 'multi_1']);
  assert.deepEqual(books.calendarFailCount, [0, 0]);
  books.calendarFailCount[1] = 1;
  books.calendarNextRetry[1] = Date.now() + 60000;
  mode = 'offline';
  await second.syncAccountInner({}, books, true);
  assert.deepEqual(pulled, ['one', 'two', 'two']);
  assert.equal(committed.length, 2, 'partial GET must not clear a calendar');
  assert.ok(books.calendarNextRetry[1] > Date.now());
  mode = 'limited';
  await second.syncAccountInner({}, books, true);
  assert.equal(committed.length, 2);
  assert.ok(books.calendarNextRetry[1] > Date.now());
  mode = 'ok';
  await second.syncAccountInner({}, books, true);
  assert.deepEqual(books.calendarFailCount, [0, 0]);
  assert.deepEqual(committed, ['multi_0', 'multi_1', 'multi_1']);

  const { createHash } = require('node:crypto');
  const body = ['BEGIN:VCALENDAR','BEGIN:VEVENT','UID:1','BEGIN:VALARM','END:VALARM',
    'END:VEVENT','END:VCALENDAR'].join('\r\n') + '\r\n';
  const hash = createHash('md5').update(body).digest('hex');
  const client = load(src('common/DavClient'), {
    buffer: Buffer, util: {TextEncoder: class { encodeInto(text) { return Buffer.from(text); } }},
    cryptoFramework: {createMd: () => {
      const md = createHash('md5');
      return {updateSync: ({data}) => md.update(data), digestSync: () => ({data: md.digest()})};
    }}
  }, 'DavClient');
  const items = Array.from({length: 8}, (_, i) => ({ href: '/a&b/' + i, etag: hash, ics: '' }));
  let xml = '';
  client.reportRaw = async (_, auth, request) => {
    xml = request;
    return items.map((r, i) => ({href: 'https://example.org' + r.href, etag: i === 2 ? 'changed' : hash,
      ics: i === 1 ? body.replace('VALARM', 'X').trim() : body.trim().replaceAll('\r\n','\n')}));
  };
  await client.fillVerifiedBatch('https://example.org/cal/', '', items);
  assert.match(xml, /a&amp;b/);
  assert.equal(items[0].ics, body);
  assert.equal(items[1].ics, '', 'incomplete reminders require GET');
  assert.equal(items[2].ics, '', 'changed ETag requires GET');
  assert.equal(items[7].ics, body);
  console.log('按本续传、失败项重试、限流保护、批量内容校验通过');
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
    IcsUtil: ics,
    TodoService: {
      createTodo: async (...args) => { calls.push(['create', args[13]]); return 7; },
      updateTodo: async () => { calls.push('update'); return true; },
      setRecurrence: async (_, id, rule) => { calls.push(['recur', id, rule]); return calls.length > 2; }
    }
  }, 'Editor');
  // 1) 新建循环待办：随 createTodo 一次 PUT 写入 RRULE，无需二次 setRecurrence
  const creator = Object.assign(new Editor(), {
    title: 'task', creating: true, hasDue: true, dueMs: 12345, allDay: false, reminders: [],
    recur: 'FREQ=YEARLY;INTERVAL=2', savedRecur: '', hrefOf: () => '/todos/', bookNameOf: () => 'work',
    refreshCardsAndReminders: async () => {},
    getUIContext: () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast() {} }),
      getRouter: () => ({ back: () => calls.push('back') }) })
  });
  await creator.save();
  assert.deepEqual(calls, [['create', 'FREQ=YEARLY;INTERVAL=2'], 'back']);
  // 2) 编辑待办改循环规则：若仅 setRecurrence 失败，再次保存跳过 updateTodo 只重试 setRecurrence
  calls.length = 0;
  const editor = Object.assign(new Editor(), {
    title: 'task', creating: false, editId: 7, hasDue: true, dueMs: 12345, allDay: false, reminders: [],
    recur: 'FREQ=DAILY', savedRecur: '', hrefOf: () => '/todos/', bookNameOf: () => 'work',
    refreshCardsAndReminders: async () => {},
    getUIContext: () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast() {} }),
      getRouter: () => ({ back: () => calls.push('back') }) })
  });
  await editor.save();
  assert.deepEqual(calls, ['update', ['recur', 7, 'FREQ=DAILY']]);
  await editor.save();
  assert.deepEqual(calls, ['update', ['recur', 7, 'FREQ=DAILY'], ['recur', 7, 'FREQ=DAILY'], 'back']);
  console.log('列表完整性、字段清空、跨日历隔离、循环推进和失败重试通过');
}
run().catch(err => { console.error(err); process.exitCode = 1; });
