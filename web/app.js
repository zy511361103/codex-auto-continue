/* Codex 定时续跑 Web 界面逻辑：只与本模块服务通信，状态轮询遵循可见/空闲节奏。 */
'use strict';
const $ = (id) => document.getElementById(id);
let STATE = null;
let SESSIONS = [];
let SETTINGS_APPLIED = false;
let CURRENT_OUT = '';

function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
}
function fmtLocal(d) {
  const p = (x) => String(x).padStart(2, '0');
  return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + 'T' + p(d.getHours()) + ':' + p(d.getMinutes());
}
function setStatus(text, cls) {
  const s = $('status');
  s.textContent = text;
  s.className = cls || '';
}
async function api(path, body) {
  const opt = body === undefined ? {} : {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  };
  const r = await fetch(path, opt);
  return r.json();
}

function renderSessions() {
  const filter = ($('sessionFilter').value || '').trim().toLowerCase();
  const sel = $('session');
  const keep = sel.value || (STATE && STATE.settings.Session) || '';
  sel.textContent = '';
  let shown = 0;
  for (const s of SESSIONS) {
    if (filter && !String(s['名称']).toLowerCase().includes(filter)) continue;
    const o = el('option', '', String(s['名称']) + '（' + String(s['最近活动']) + '）');
    o.value = s['ID'];
    sel.appendChild(o);
    shown++;
  }
  if (keep && [...sel.options].some((o) => o.value === keep)) sel.value = keep;
  else if (sel.options.length) sel.selectedIndex = 0;
  if (!shown) sel.appendChild(el('option', '', '没有匹配的会话'));
}

function renderTasks() {
  const tb = $('taskRows');
  tb.textContent = '';
  const tasks = (STATE && STATE['任务']) || [];
  $('taskEmpty').style.display = tasks.length ? 'none' : '';
  for (const t of tasks) {
    const tr = el('tr');
    tr.appendChild(el('td', 'wrapcell', String(t['任务名'])));
    const st = String(t['状态']);
    const label = st === 'Ready' ? '等待中' : st === 'Running' ? '执行中' : st;
    tr.appendChild(el('td', st === 'Running' ? 'st-run' : 'st-warn', label));
    tr.appendChild(el('td', '', String(t['触发时间'])));
    const td = el('td');
    const b = el('button', 'small danger', '取消');
    b.addEventListener('click', async () => {
      b.disabled = true;
      const r = await api('/api/cancel', { task: t['任务名'] });
      $('preOut').textContent = r.output || r.error || '';
      poll();
    });
    td.appendChild(b);
    tr.appendChild(td);
    tb.appendChild(tr);
  }
}

function runKey(r) { return String(r['日志'] || '').split(/[\\/]/).pop(); }
function stClass(s) {
  if (s === '已完成') return 'st-ok';
  if (s === '运行中') return 'st-run';
  if (s === '未通过自检') return 'st-warn';
  return 'st-bad';
}

function renderRuns() {
  const tb = $('runRows');
  tb.textContent = '';
  const runs = (STATE && STATE['记录']) || [];
  $('runEmpty').style.display = runs.length ? 'none' : '';
  for (const r of runs) {
    const tr = el('tr');
    tr.appendChild(el('td', '', String(r['开始时间'])));
    tr.appendChild(el('td', 'wrapcell', String(r['会话'])));
    tr.appendChild(el('td', stClass(String(r['状态'])), String(r['状态'])));
    tr.appendChild(el('td', 'wrapcell', String(r['原因'])));
    const td = el('td');
    const view = el('button', 'small', '显示输出');
    view.addEventListener('click', () => openOut(runKey(r)));
    const del = el('button', 'small danger', '删除');
    del.style.marginLeft = '6px';
    del.addEventListener('click', async () => {
      await api('/api/runs/delete', { name: runKey(r) });
      poll();
    });
    td.appendChild(view);
    td.appendChild(del);
    tr.appendChild(td);
    tb.appendChild(tr);
  }
}

function renderUnread() {
  const keys = (STATE && STATE.unread) || [];
  const box = $('unread');
  if (!keys.length) { box.classList.remove('show'); return; }
  box.classList.add('show');
  $('unreadTxt').textContent = '有 ' + keys.length + ' 条未读执行结果（通知可能被专注助手吞掉）。';
}

function renderStatus() {
  if (!STATE) return;
  if (STATE.error) { setStatus('状态读取异常：' + STATE.error, 'bad'); return; }
  const tasks = (STATE['任务'] || []).length;
  const running = STATE.now_running;
  const q = STATE['限额'];
  let txt = running ? '有续跑正在执行' : (tasks ? tasks + ' 个任务等待中' : '空闲');
  if (q) txt += '｜5 小时窗口已用 ' + q['已用百分比'] + '%，重置 ' + q['重置时间'];
  setStatus(txt, running ? 'busy' : '');
}

function applySettingsOnce() {
  if (SETTINGS_APPLIED || !STATE) return;
  const s = STATE.settings || {};
  if (s.Mode) $('mode').value = s.Mode;
  if (s.Message) $('message').value = s.Message;
  $('wake').checked = s.Wake !== false;
  if (s.RetainDays) $('retain').value = s.RetainDays;
  SETTINGS_APPLIED = true;
}

async function poll() {
  try {
    STATE = await api('/api/state');
    SESSIONS = STATE['会话'] || [];
    applySettingsOnce();
    renderSessions();
    renderTasks();
    renderRuns();
    renderUnread();
    renderStatus();
  } catch (e) {
    setStatus('无法连接本模块服务：' + e, 'bad');
  }
}

async function openOut(key) {
  CURRENT_OUT = key;
  const [log, reply] = await Promise.all([
    api('/api/log?name=' + encodeURIComponent(key)),
    api('/api/reply?name=' + encodeURIComponent(key)),
  ]);
  $('outLog').textContent = log.text || '（无日志）';
  $('outReply').textContent = reply.text || '（该次执行没有保存回复）';
  $('outCard').hidden = false;
  selectTab('log');
  await api('/api/settings', { LastSeenRun: key });
  poll();
}
function selectTab(which) {
  $('tabLog').setAttribute('aria-selected', which === 'log' ? 'true' : 'false');
  $('tabReply').setAttribute('aria-selected', which === 'reply' ? 'true' : 'false');
  $('outLog').hidden = which !== 'log';
  $('outReply').hidden = which !== 'reply';
}

function formPayload() {
  return {
    session: $('session').value,
    mode: $('mode').value,
    message: $('message').value,
    wake: $('wake').checked,
  };
}
function maybeOffer(text) {
  const hit = /占用|被锁|lock/i.test(String(text || ''));
  $('offerQuit').classList.toggle('show', hit);
}

function bind() {
  $('sessionFilter').addEventListener('input', renderSessions);
  $('register').addEventListener('click', async () => {
    const p = formPayload();
    p.at = ($('at').value || '').replace('T', ' ');
    $('preOut').textContent = '登记中…';
    const r = await api('/api/register', p);
    $('preOut').textContent = r.output || r.error || '';
    maybeOffer((r.output || '') + (r.error || ''));
    poll();
  });
  $('precheck').addEventListener('click', async () => {
    $('preOut').textContent = '自检中（不耗额度）…';
    const r = await api('/api/precheck', { session: $('session').value });
    const d = r.data;
    if (!d) { $('preOut').textContent = r.output || r.error || '自检无输出'; return; }
    const lines = (d['检查项'] || []).map((it) => '[' + it['结果'] + '] ' + it['名称'] + '：' + it['说明']);
    lines.push('结论：' + (d['通过'] ? '通过。' : '未通过，不会发送。') + (d['建议'] || ''));
    $('preOut').textContent = lines.join('\n');
    const locked = (d['检查项'] || []).some((it) => it['结果'] === '不通过' && /占用/.test(String(it['名称']) + String(it['说明'])));
    $('offerQuit').classList.toggle('show', locked);
  });
  $('now').addEventListener('click', async () => {
    $('preOut').textContent = '已在后台立即执行，进度见运行记录。';
    await api('/api/now', formPayload());
    poll();
  });
  $('quotaBtn').addEventListener('click', async () => {
    const r = await api('/api/quota', {});
    if (r.fill) {
      $('at').value = r.fill.replace(' ', 'T');
      $('preOut').textContent = '已填入限额重置时间 +5 分钟缓冲：' + r.fill;
    } else {
      $('preOut').textContent = '本机最近没有 Codex 活动留下的限额快照，无法自动取时。';
    }
  });
  document.querySelectorAll('[data-add]').forEach((b) => {
    b.addEventListener('click', () => {
      const d = new Date(Date.now() + parseInt(b.dataset.add, 10) * 60000);
      $('at').value = fmtLocal(d);
    });
  });
  $('retain').addEventListener('change', () => {
    api('/api/settings', { RetainDays: parseInt($('retain').value, 10) || 30 });
  });
  $('clearRuns').addEventListener('click', async () => {
    if (!confirm('清空全部运行记录？对应日志与最后回复文件会一并删除，不可恢复。')) return;
    await api('/api/runs/clear', {});
    $('outCard').hidden = true;
    poll();
  });
  $('tabLog').addEventListener('click', () => selectTab('log'));
  $('tabReply').addEventListener('click', () => selectTab('reply'));
  $('outClose').addEventListener('click', () => { $('outCard').hidden = true; });
  $('unreadView').addEventListener('click', () => {
    const keys = (STATE && STATE.unread) || [];
    if (keys.length) openOut(keys[0]);
  });
  $('unreadIgnore').addEventListener('click', async () => {
    const keys = (STATE && STATE.unread) || [];
    if (keys.length) await api('/api/settings', { LastSeenRun: keys.sort().pop() });
    poll();
  });
  $('unreadResched').addEventListener('click', async () => {
    const keys = (STATE && STATE.unread) || [];
    const run = ((STATE && STATE['记录']) || []).find((r) => runKey(r) === keys[0]);
    const p = formPayload();
    if (run) p.session = run['会话'];
    $('preOut').textContent = '重排中…';
    const r = await api('/api/reschedule', p);
    $('preOut').textContent = r.output || r.error || '';
    if (r.code === 0 && keys.length) await api('/api/settings', { LastSeenRun: keys.sort().pop() });
    poll();
  });
  $('quitYes').addEventListener('click', async () => {
    $('preOut').textContent = '正在退出桌面端…';
    const r = await api('/api/quit', {});
    $('preOut').textContent = r.output || r.error || '';
    $('offerQuit').classList.remove('show');
  });
  $('quitNo').addEventListener('click', () => $('offerQuit').classList.remove('show'));
}

bind();
$('at').value = fmtLocal(new Date(Date.now() + 30 * 60000));
poll();
setInterval(() => { poll(); }, document.hidden ? 6000 : 2000);
document.addEventListener('visibilitychange', () => { if (!document.hidden) poll(); });