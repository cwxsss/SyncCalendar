// 直接运行页面的数据转换和保存逻辑，用内存对象替代设备与远端。
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const src = name => readFileSync(join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
function section(source, start, end) {
  const a = source.indexOf(start);
  const b = source.indexOf(end, a);
  assert.ok(a >= 0 && b > a, start);
  return source.slice(a, b);
}

const list = src('pages/ContactListPage');
const detail = src('pages/ContactDetailPage');
const db = src('common/ContactDb');
const code = [
  'class VCardPhone { type = "" } class VCardEmail { type = "" } class PhoneJson {} class EmailJson {}',
  'class ContactSearch { static spelling(s) { return s.toLowerCase() } }',
  'class ContactDb {', section(db, '  static toModel(', '  static parsePhonesOf'), db.slice(db.indexOf('  static parsePhonesOf')),
  section(list, 'class ContactItem', '@Entry'),
  'class Detail {', section(detail, '  private async load()', '  private async remove()'), '}',

].join('\n');
const { ContactDb, ContactItem, Detail } = Function('LogUtil', 'AppStorage', 'VCardUtil',
  'relationalStore', 'ContactService', 'ContactFavorites', stripTypeScriptTypes(code) + '\nreturn {ContactDb, ContactItem, Detail}')(
  { init() {}, write() {} }, { get: () => 1 }, { parse: () => ({ phones: ['old'], emails: ['old'], familyName: 'Li', givenName: 'A' }),
    build: () => '', setStructuredField: (_, key, fields) => key + ':' + fields.join(';') },
  { RdbPredicates: class { equalTo() {} } }, { pushContact: async () => true },
  { has: async () => false });

async function check(typed) {
  const encode = (v, t) => typed ? { v, t } : v;
  const row = { id: 1, displayName: 'A', org: '', title: '', note: '',
    phonesJson: JSON.stringify([encode('123', 'CELL'), encode('456', 'WORK')]),
    emailsJson: JSON.stringify([encode('A@example.org', 'HOME')]) };
  const cleared = ContactDb.toModel({ ...row, phonesJson: '[]', emailsJson: '[]' });
  assert.deepEqual(cleared.phones, []);
  assert.deepEqual(cleared.emails, []);
  const item = new ContactItem(row);
  assert.equal(item.subtitle, '123');
  assert.ok(item.searchText.includes('456') && item.searchText.includes('a@example.org'));
  assert.ok(!item.searchText.includes('cell'));
  assert.equal(new ContactItem({ ...row, phonesJson: '[]' }).subtitle, 'A@example.org');
  let saved;
  ContactDb.findById = async () => row;
  ContactDb.getDb = async () => ({ update(values) { saved = values; } });
  const page = new Detail();
  page.getUIContext = () => ({ getHostContext: () => ({}), getPromptAction: () => ({ showToast() {} }) });
  await page.load();
  assert.equal(page.phonesText, '123\n456');
  assert.equal(page.emailsText, 'A@example.org');
  page.displayName = 'B';
  page.givenName = 'B';
  await page.save();
  assert.equal(saved.display_name, 'B');
  assert.equal(saved.raw, 'N:Li;B;;;');
  assert.deepEqual(JSON.parse(saved.phones_json), [{ v: '123', t: typed ? 'CELL' : '' },
    { v: '456', t: typed ? 'WORK' : '' }]);
  assert.deepEqual(JSON.parse(saved.emails_json), [{ v: 'A@example.org', t: typed ? 'HOME' : '' }]);
}

check(false).then(() => check(true)).then(() => console.log('Contact page round trips passed'));
