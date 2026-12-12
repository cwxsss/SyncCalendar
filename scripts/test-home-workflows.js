const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const read = name => readFileSync(join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
function method(src, signature) {
  const start = src.indexOf(signature);
  assert.ok(start >= 0, signature);
  return src.slice(start, src.indexOf('\n  }', start) + 4);
}
const index = read('pages/Index');
const service = read('common/TodoService');
const data = read('common/CalendarDataService');
const code = ['class DisplayEvent {}', 'class CalendarDataService {',
  method(data, 'static async searchEvents('), '}',
  'class TodoService {', method(service, 'static async moveToBook('), '}',
  'class Page {', method(index, 'private async triggerSearch('),
  method(index, 'private todoMatchesFilter('), '}'].join('\n');
let resolveOld, started;
const moved = [];
const local = [];
const oldStarted = new Promise(resolve => { started = resolve; });
const mock = {
  setTimeout: callback => queueMicrotask(callback),
  EventDb: {
    search: async (_, q) => {
      if (q === 'old') return new Promise(resolve => { resolveOld = resolve; started(); });
      return [{ kind: 'todo', calKey: 'a_0', title: q, startTime: 0, completed: true },
        { kind: 'event', calKey: 'hidden', title: 'hidden' }];
    },
    queryById: async () => ({ kind: 'todo', calKey: 'a_0', href: 'https://example.org/one',
      remotePath: 'task.ics', parentUid: '', uid: '1' }),
    queryTodos: async () => [],
    getDb: async () => ({ executeSql: async (_, values) => local.push(values) })
  },
  DavClient: { authHeader: () => '', moveTodo: async (...args) => moved.push(args) },
  normalizeSingleDayIfFestival: () => null,
  ContactDb: { listAll: async () => [] },
  addLocalDays: (start, n) => { const date = new Date(start); date.setDate(date.getDate()+n); return +date; }
};
const { Page, TodoService } = Function(...Object.keys(mock),
  stripTypeScriptTypes(code) + '\nreturn {Page, TodoService}')( ...Object.values(mock));
async function run() {
  const page = new Page();
  page.getUIContext = () => ({ getHostContext: () => ({}) });
  page.sources = [{ calKey: 'a_0', visible: true }, { calKey: 'hidden', visible: false }];
  page.searchDays = 0;
  page.searchVersion = 0;
  page.startOfDay = ms => new Date(ms).setHours(0,0,0,0);
  const old = page.triggerSearch('old');
  await oldStarted;
  await page.triggerSearch('new');
  resolveOld([]);
  await old;
  assert.deepEqual(page.searchResults.map(r => [r.kind,r.title,r.completed]), [['todo','new',true]]);
  await page.triggerSearch('');
  assert.deepEqual(page.searchResults, []);
  page.nowMs = new Date(2026, 11, 12, 12).getTime();
  page.todoFilter = 'overdue';
  const row = { startTime: page.startOfDay(page.nowMs), isAllDay: true };
  assert.equal(page.todoMatchesFilter(row), false);
  row.isAllDay = false;
  assert.equal(page.todoMatchesFilter(row), true);
  row.completed = true;
  assert.equal(page.todoMatchesFilter(row), false);
  const target = 'https://example.org/two';
  TodoService.findAccount = async () => ({ id: 'a', calendarHrefs: ['https://example.org/one', target], calendarWritable: ['1','1'] });
  await assert.rejects(TodoService.moveToBook({}, 1, 'b_1', target));
  assert.equal(moved.length, 0);
  await TodoService.moveToBook({}, 1, 'a_1', target);
  assert.equal(moved[0][1], target + '/task.ics');
  assert.deepEqual(local, [[target,'a_1',1,'a_0']]);
  console.log('Search, due-time boundaries and same-account MOVE passed');
}
run().catch(err => { console.error(err); process.exitCode = 1; });
