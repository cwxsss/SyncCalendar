// 直接运行应用内的 ArkTS 实现，验证服务器读写往返。
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { stripTypeScriptTypes } = require('node:module');
const src = readFileSync(join(__dirname, '../entry/src/main/ets/common/IcsUtil.ets'), 'utf8')
  .replace(/^import .*$/gm, '').replace(/^export /gm, '');
const IcsUtil = Function('RemoteEvent', stripTypeScriptTypes(src) + '\nreturn IcsUtil')(
  class { constructor() { this.reminders = []; this.reminder = 0; } }
);
function rewriteTodoFields(ics, uid, title, desc, dueMs, reminders = []) {
  return IcsUtil.rewriteTodoFields(ics, uid, title, desc, dueMs, -1, '', '', reminders);
}

let pass = 0, fail = 0;
function ok(name, cond, extra) {
  if (cond) { console.log('  ✅', name); pass++; }
  else { console.log('  ❌', name, extra || ''); fail++; }
}
function structureIntact(ics) {
  const i = ics.indexOf('END:VCALENDAR');
  if (i < 0) return false;
  return ics.substring(i + 'END:VCALENDAR'.length).replace(/[\r\n]/g, '') === '';
}
function balanced(ics, tag) {
  const b = (ics.match(new RegExp('BEGIN:' + tag, 'g')) || []).length;
  const e = (ics.match(new RegExp('END:' + tag, 'g')) || []).length;
  return b === e;
}

// 原始：含 PRIORITY / CATEGORIES / X-扩展 —— 这些必须原样保留（防丢数据）
const ics1 = 'BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTODO\r\nUID:t1\r\nDTSTAMP:20260101T000000Z\r\nSUMMARY:旧标题\r\nDESCRIPTION:旧备注\r\nDUE:20260105T090000Z\r\nPRIORITY:1\r\nCATEGORIES:家务,生活\r\nX-MY-EXT:hello\r\nSTATUS:NEEDS-ACTION\r\nPERCENT-COMPLETE:0\r\nBEGIN:VALARM\r\nTRIGGER:-PT5M\r\nACTION:DISPLAY\r\nDESCRIPTION:提醒\r\nEND:VALARM\r\nEND:VTODO\r\nEND:VCALENDAR\r\n';

const due = new Date(2026, 2, 15, 14, 30, 0).getTime();
const r1 = rewriteTodoFields(ics1, 't1', '新标题', '新备注', due);

ok('标题已更新', r1.includes('SUMMARY:新标题'));
ok('旧标题已消失', !r1.includes('SUMMARY:旧标题'));
ok('备注已更新', r1.includes('DESCRIPTION:新备注'));
ok('截止时间已更新', /DUE:\d{8}T\d{6}/.test(r1) && !r1.includes('DUE:20260105'));
ok('⭐ 保留 PRIORITY', r1.includes('PRIORITY:1'));
ok('⭐ 保留 CATEGORIES', r1.includes('CATEGORIES:家务,生活') || r1.includes('CATEGORIES:家务\\,生活'));
ok('⭐ 保留 X-MY-EXT', r1.includes('X-MY-EXT:hello'));
ok('⭐ 保留 STATUS', r1.includes('STATUS:NEEDS-ACTION'));
ok('⭐ 结构完整', structureIntact(r1));
ok('BEGIN/END VTODO 配对', balanced(r1, 'VTODO'));
ok('清除提醒后旧 VALARM 被删除', !r1.includes('BEGIN:VALARM'));

// 提醒完整重建：支持多个提前量、准时提醒，并去除重复提前量。
const rAlarm = rewriteTodoFields(ics1, 't1', '旧标题', '旧备注', due, [5, -1, 5]);
ok('多提醒完整写回', (rAlarm.match(/BEGIN:VALARM/g) || []).length === 2);
ok('提前 5 分钟提醒写回', rAlarm.includes('TRIGGER:-PT5M'));
ok('准时提醒写回', rAlarm.includes('TRIGGER:PT0S'));
ok('重复提前量去重', (rAlarm.match(/TRIGGER:-PT5M/g) || []).length === 1);
const roundTrip = IcsUtil.parseTodos(rAlarm)[0];
ok('同步后保留准时和提前提醒', roundTrip.reminder === 5 && roundTrip.reminders.join(',') === '5,-1');
ok('子组件备注不污染待办', roundTrip.description === '旧备注' && (r1.match(/DESCRIPTION:/g) || []).length === 1);
ok('取消提醒后回读为空', IcsUtil.parseTodos(r1)[0].reminders.length === 0);
ok('无效时间不触发准时提醒', IcsUtil.parseTodos(ics1.replace('-PT5M', 'invalid'))[0].reminders.length === 0);

// 清除截止时间
const r2 = rewriteTodoFields(ics1, 't1', '旧标题', '旧备注', 0);
ok('截止时间可清除', !/DUE:\d{8}/.test(r2));
ok('清除后仍保留其他字段', r2.includes('PRIORITY:1'));

// 特殊字符转义（分号/逗号/换行）
const r3 = rewriteTodoFields(ics1, 't1', '标题;含逗号,和换行\n第二行', '', due);
ok('⭐ 特殊字符已转义', r3.includes('SUMMARY:标题\\;含逗号\\,和换行\\n第二行'), r3.match(/SUMMARY:[^\r]*/)?.[0]);

// uid 不匹配 → 原文不动
ok('uid 不匹配 → 原文不变', rewriteTodoFields(ics1, 'nope', 'x', 'y', due) === ics1);

// 缺 SUMMARY/DESCRIPTION 的极简待办 → 补齐
const ics4 = 'BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:t2\r\nEND:VTODO\r\nEND:VCALENDAR\r\n';
const r4 = rewriteTodoFields(ics4, 't2', '补的标题', '补的备注', due);
ok('缺字段能补齐', r4.includes('SUMMARY:补的标题') && r4.includes('DESCRIPTION:补的备注') && /DUE:/.test(r4));
ok('⭐ 补齐在 VTODO 内', structureIntact(r4) && (() => {
  const b = r4.substring(r4.indexOf('BEGIN:VTODO'), r4.indexOf('END:VTODO'));
  return b.includes('SUMMARY:补的标题');
})());

// 多 VTODO 只改目标
const ics5 = 'BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:a1\r\nSUMMARY:第一个\r\nEND:VTODO\r\nBEGIN:VTODO\r\nUID:a2\r\nSUMMARY:第二个\r\nEND:VTODO\r\nEND:VCALENDAR\r\n';
const r5 = rewriteTodoFields(ics5, 'a2', '改后', '', due);
ok('多 VTODO：a1 未动', r5.split('UID:a1')[1].split('END:VTODO')[0].includes('SUMMARY:第一个'));
ok('多 VTODO：a2 已改', r5.split('UID:a2')[1].split('END:VTODO')[0].includes('SUMMARY:改后'));
ok('⭐ 多 VTODO 结构完整', structureIntact(r5));

console.log(`\n结果：通过 ${pass}，失败 ${fail}`);
console.log('\n--- 测试1 输出 ---');
console.log(r1.replace(/\r\n/g, '\n'));
process.exit(fail === 0 ? 0 : 1);
