// 使用实际写队列，模拟异步落盘与用户并发修改。
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const assert = require('node:assert/strict');
const src = readFileSync(join(__dirname, '../entry/src/main/ets/common/AccountStore.ets'), 'utf8');
const code = src.slice(src.indexOf('export class DavAccount'), src.indexOf('export class CalSource')) +
  src.slice(src.indexOf('export class AccountStore'));
const { AccountStore, DavAccount } = Function('TYPE_CALDAV',
  stripTypeScriptTypes(code.replaceAll('export class', 'class')) + ';return {AccountStore,DavAccount}')('caldav');
const edited = Object.assign(new DavAccount(), { id: 'a', calendarHrefs: ['new'], name: 'edited' });
const stale = Object.assign(new DavAccount(), { id: 'a', calendarHrefs: ['old'], lastSyncTime: '12:15' });
let data = [stale];
AccountStore.loadAll = async () => structuredClone(data);
AccountStore.persistAll = async (ctx, list) => {
  await new Promise(resolve => setImmediate(resolve));
  data = structuredClone(list);
};

async function run() {
  await Promise.all([AccountStore.saveAll({}, [edited]), AccountStore.recordSyncTimes({}, [stale])]);
  assert.deepEqual(data[0].calendarHrefs, ['new']);
  assert.equal(data[0].lastSyncTime, '');
  await assert.rejects(AccountStore.updateLatest({}, () => { throw Error('模拟写入失败'); }));
  await AccountStore.recordSyncTimes({}, [{ ...edited, lastSyncTime: '12:20', name: 'old' }]);
  assert.equal(data[0].name, 'edited');
  assert.equal(data[0].lastSyncTime, '12:20');
  await Promise.all([AccountStore.saveAll({}, [], true), AccountStore.recordSyncTimes({}, [edited])]);
  assert.deepEqual(data, []);
  console.log('账号修改、删除和队列异常恢复通过');
}
run().catch(err => { console.error(err); process.exitCode = 1; });
