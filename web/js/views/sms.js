(function () {
  'use strict';

  const CQ = window.CQ;
  const $ = CQ.$;
  const CQAPI = CQ.api;
  const toast = CQ.toast;
  const confirmDialog = CQ.confirm;
  const showError = CQ.error;
  const showLogin = CQ.login;
  const fmtBytes = CQ.fmtBytes;
  const fmtUptime = CQ.fmtUptime;
  const fmtGB = CQ.fmtGB;
  const loadStatus = CQ.loadStatus;

  /* ---------- 短信 ---------- */

  let smsData = null;
  let smsPage = 1;
  const SMS_PAGE_SIZE = 10;

  function escHtml(s) {
    return String(s === undefined || s === null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function smsHint(msg, type) {
    const el = $('sms-hint');
    el.className = 'small mt-2 text-' + (type || 'secondary');
    el.textContent = msg;
  }

  function renderSms() {
    if (!smsData) return;
    const list = smsData.messages || [];
    $('sms-unread').textContent = String(smsData.unread || 0);
    const total = list.length;
    const pages = Math.max(1, Math.ceil(total / SMS_PAGE_SIZE));
    if (smsPage > pages) smsPage = pages;
    $('sms-page-info').textContent = '第 ' + smsPage + ' / ' + pages + ' 页 · 共 ' + total + ' 条';
    $('sms-prev').disabled = smsPage <= 1;
    $('sms-next').disabled = smsPage >= pages;
    if (!list.length) {
      $('sms-list').innerHTML = '<div class="p-4 text-center text-secondary">收件箱为空</div>';
      updateSmsBatch();
      return;
    }
    const start = (smsPage - 1) * SMS_PAGE_SIZE;
    const pageList = list.slice(start, start + SMS_PAGE_SIZE);
    $('sms-list').innerHTML = pageList.map(function (msg) {
      const ids = (msg.ids && msg.ids.length ? msg.ids : [msg.id]).join(',');
      const long = Array.from(msg.content || '').length > 80;
      return '<div class="list-group-item sms-row' + (msg.read ? '' : ' sms-unread') +
        '" data-sms-item="' + ids + '"' + (msg.read ? '' : ' data-sms-unread="1"') + '>' +
        '<div class="sms-item">' +
        '<input class="form-check-input sms-check" type="checkbox" data-sms-select="' + msg.id + '" data-sms-ids="' + ids + '">' +
        '<div class="sms-body">' +
        '<div class="sms-head"><b class="sms-phone">' + escHtml(msg.phone) + '</b>' +
        (msg.read ? '' : '<span class="badge bg-blue-lt">未读</span>') +
        '<span class="text-secondary small ms-auto sms-time">' + escHtml(msg.datetime) + '</span></div>' +
        '<div class="sms-content' + (long ? ' is-clamped' : '') + '">' + escHtml(msg.content) + '</div>' +
        (long ? '<button class="btn btn-link btn-sm p-0 sms-more">展开</button>' : '') +
        '</div><div class="btn-list flex-nowrap">' +
        '<button class="btn btn-sm btn-outline-secondary cq-icon-btn" data-sms-reply="' + escHtml(msg.phone) + '" title="回复"><i class="ti ti-corner-up-left"></i></button>' +
        '<button class="btn btn-sm btn-outline-danger cq-icon-btn" data-sms-del="' + ids + '" title="删除"><i class="ti ti-trash"></i></button>' +
        '</div></div></div>';
    }).join('');
    updateSmsBatch();
  }

  function parseSmsIds(str) {
    return (str || '').split(',').filter(function (s) { return s !== ''; });
  }

  function smsSelectedIds() {
    const ids = [];
    document.querySelectorAll('[data-sms-select]:checked').forEach(function (cb) {
      parseSmsIds(cb.getAttribute('data-sms-ids')).forEach(function (id) { ids.push(id); });
    });
    return ids;
  }

  function updateSmsBatch() {
    const boxes = document.querySelectorAll('[data-sms-select]');
    const checked = document.querySelectorAll('[data-sms-select]:checked').length;
    const btn = $('sms-del-selected');
    if (btn) btn.disabled = checked === 0;
    const all = $('sms-select-all');
    if (all) all.checked = boxes.length > 0 && checked === boxes.length;
  }

  async function deleteSelectedSms() {
    const ids = smsSelectedIds();
    if (!ids.length) return;
    const count = document.querySelectorAll('[data-sms-select]:checked').length || 1;
    const ok = await confirmDialog('批量删除', '将删除 ' + count + ' 条短信，删除后不可恢复。', '删除');
    if (!ok) return;
    let failed = 0;
    for (let i = 0; i < ids.length; i++) {
      try { await CQAPI.smsDelete(ids[i]); } catch (e) { failed++; }
    }
    await loadSms();
    if (failed) toast('有 ' + failed + ' 条删除失败', 'danger');
    else toast('已删除 ' + count + ' 条短信', 'success');
  }

  let smsTimer = null;

  async function loadSms() {
    try {
      smsData = await CQAPI.sms();
      renderSms();
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      $('sms-list').innerHTML = '<div class="p-4 text-center text-danger">' +
        escHtml((e && e.message) || '读取短信失败') + '</div>';
    }
  }

  /* ---------- 短信转发 ---------- */

  const FWD_TYPE_NAME = { dingtalk: '钉钉', feishu: '飞书', email: '邮件' };
  let forwardCfg = { enabled: false, channels: [] };

  function fwdStatus(text, cls) {
    const el = $('fwd-status');
    el.className = 'small mt-3 ' + (cls || 'text-secondary');
    el.textContent = text;
  }

  function fwdChannel(id) {
    return (forwardCfg.channels || []).filter(function (c) { return c.id === id; })[0] || null;
  }

  function renderForward() {
    $('fwd-enabled').checked = !!forwardCfg.enabled;
    const list = $('fwd-list');
    const chans = forwardCfg.channels || [];
    if (!chans.length) {
      list.innerHTML = '<div class="col-12 text-center text-secondary small py-3">还没有转发渠道，点击「新增」添加</div>';
      return;
    }
    list.innerHTML = chans.map(function (ch) {
      const type = FWD_TYPE_NAME[ch.type] || ch.type || '渠道';
      const summary = ch.type === 'email'
        ? (ch.host || '-') + ' → ' + (ch.to || '-')
        : (ch.url || '未配置 Webhook');
      return '<div class="col-md-6">' +
        '<div class="card h-100"><div class="card-body">' +
        '<div class="d-flex align-items-center gap-2">' +
        '<span class="badge bg-blue-lt">' + escHtml(type) + '</span>' +
        '<b class="text-truncate">' + escHtml(ch.name || type) + '</b>' +
        '<div class="ms-auto btn-list flex-nowrap">' +
        '<button class="btn btn-sm btn-outline-secondary cq-icon-btn" data-fwd-edit="' + escHtml(ch.id) + '" title="编辑"><i class="ti ti-pencil"></i></button>' +
        '<button class="btn btn-sm btn-outline-danger cq-icon-btn" data-fwd-del="' + escHtml(ch.id) + '" title="删除"><i class="ti ti-trash"></i></button>' +
        '</div></div>' +
        '<div class="text-secondary small mt-2 text-truncate" title="' + escHtml(summary) + '">' + escHtml(summary) + '</div>' +
        '<label class="form-check form-switch mt-2 mb-0">' +
        '<input class="form-check-input" type="checkbox" data-fwd-toggle="' + escHtml(ch.id) + '"' + (ch.enabled ? ' checked' : '') + '>' +
        '<span class="form-check-label small">启用</span></label>' +
        '</div></div></div>';
    }).join('');
  }

  async function persistForward(okMsg) {
    await CQAPI.forwardSet({ enabled: forwardCfg.enabled, channels: forwardCfg.channels });
    if (okMsg) toast(okMsg, 'success');
  }

  async function loadForward() {
    try {
      const r = await CQAPI.forward();
      const cfg = r.config || {};
      forwardCfg = {
        enabled: !!cfg.enabled,
        channels: Array.isArray(cfg.channels) ? cfg.channels : []
      };
      renderForward();
      fwdStatus('');
    } catch (e) {
      fwdStatus((e && e.message) || '读取转发配置失败', 'text-danger');
    }
  }

  async function saveForward() {
    try { await persistForward('转发配置已保存'); }
    catch (e) { fwdStatus((e && e.message) || '保存失败', 'text-danger'); }
  }

  function fwdToggleFields() {
    const email = $('fwd-type').value === 'email';
    $('fwd-fields-email').classList.toggle('d-none', !email);
    $('fwd-fields-webhook').classList.toggle('d-none', email);
  }

  function openFwdModal(ch) {
    ch = ch || {};
    $('fwd-modal-title').textContent = ch.id ? '编辑转发渠道' : '新增转发渠道';
    $('fwd-edit-id').value = ch.id || '';
    $('fwd-type').value = ch.type || 'dingtalk';
    $('fwd-name').value = ch.name || '';
    $('fwd-url').value = ch.url || '';
    $('fwd-secret').value = ch.secret || '';
    $('fwd-mail-host').value = ch.host || '';
    $('fwd-mail-port').value = ch.port || 465;
    $('fwd-mail-tls').value = ch.tls || 'ssl';
    $('fwd-mail-user').value = ch.user || '';
    $('fwd-mail-pass').value = ch.pass || '';
    $('fwd-mail-from').value = ch.from || '';
    $('fwd-mail-to').value = ch.to || '';
    $('fwd-modal-error').textContent = '';
    fwdToggleFields();
    bootstrap.Modal.getOrCreateInstance($('fwd-modal')).show();
  }

  async function saveFwdChannel() {
    const type = $('fwd-type').value;
    const name = $('fwd-name').value.trim();
    const id = $('fwd-edit-id').value;
    const err = $('fwd-modal-error');
    const ch = {
      id: id || ('c' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6)),
      type: type, name: name || FWD_TYPE_NAME[type], enabled: true
    };
    if (type === 'email') {
      ch.host = $('fwd-mail-host').value.trim();
      ch.port = Number($('fwd-mail-port').value) || 465;
      ch.tls = $('fwd-mail-tls').value;
      ch.user = $('fwd-mail-user').value.trim();
      ch.pass = $('fwd-mail-pass').value;
      ch.from = $('fwd-mail-from').value.trim();
      ch.to = $('fwd-mail-to').value.trim();
      if (!ch.host || !ch.from || !ch.to) {
        err.textContent = '请填写 SMTP 主机、发件人和收件人';
        return;
      }
    } else {
      ch.url = $('fwd-url').value.trim();
      ch.secret = $('fwd-secret').value.trim();
      if (!/^https?:\/\/\S+$/.test(ch.url)) {
        err.textContent = '请填写以 http(s):// 开头的 Webhook 地址';
        return;
      }
    }
    const idx = (forwardCfg.channels || []).findIndex(function (c) { return c.id === id; });
    if (idx >= 0) {
      ch.enabled = forwardCfg.channels[idx].enabled !== false;
      forwardCfg.channels[idx] = ch;
    } else {
      forwardCfg.channels.push(ch);
    }
    try {
      await persistForward(id ? '渠道已更新' : '渠道已添加');
      bootstrap.Modal.getOrCreateInstance($('fwd-modal')).hide();
      renderForward();
    } catch (e) {
      err.textContent = (e && e.message) || '保存失败';
    }
  }

  async function deleteFwdChannel(id) {
    const ch = fwdChannel(id);
    const ok = await confirmDialog('删除转发渠道',
      '确定删除「' + ((ch && ch.name) || '该渠道') + '」？保存后不再向它转发。', '删除');
    if (!ok) return;
    forwardCfg.channels = forwardCfg.channels.filter(function (c) { return c.id !== id; });
    try { await persistForward('渠道已删除'); renderForward(); }
    catch (e) { fwdStatus((e && e.message) || '删除失败', 'text-danger'); }
  }

  async function testForward() {
    const ok = await confirmDialog('发送测试消息',
      '将向所有已启用的转发渠道发送一条测试消息，确定继续？', '发送');
    if (!ok) return;
    const btn = $('fwd-test');
    btn.disabled = true;
    fwdStatus('正在发送测试消息…');
    try {
      const r = await CQAPI.forwardTest();
      if (!r.ok) { fwdStatus(r.error || '测试失败', 'text-danger'); return; }
      const keys = Object.keys(r.results || {});
      const allOk = keys.every(function (k) { return r.results[k] && r.results[k].ok; });
      const parts = keys.map(function (k) {
        const x = r.results[k] || {};
        const label = x.name || FWD_TYPE_NAME[x.type] || k;
        return label + (x.ok ? ' 成功' : ' 失败：' + (x.message || ''));
      });
      fwdStatus(parts.join('；') || '没有启用的渠道', allOk ? 'text-success' : 'text-danger');
    } catch (e) {
      fwdStatus((e && e.message) || '测试失败', 'text-danger');
    } finally {
      btn.disabled = false;
    }
  }

  function openCompose(phone) {
    $('sms-number').value = phone || '';
    $('sms-text').value = '';
    $('sms-send-title').textContent = phone ? '回复短信' : '发送短信';
    smsHint('发送依赖 SIM 与网络的短信业务。', 'secondary');
    bootstrap.Modal.getOrCreateInstance($('sms-send-modal')).show();
    setTimeout(function () { $('sms-text').focus(); }, 200);
  }

  async function sendSms() {
    const number = $('sms-number').value.trim();
    const text = $('sms-text').value.trim();
    if (!/^\+?\d[\d\s-]{2,19}$/.test(number)) { smsHint('手机号格式不正确', 'danger'); return; }
    if (!text) { smsHint('短信内容不能为空', 'danger'); return; }
    if (Array.from(text).length > 70) { smsHint('短信内容不能超过 70 个字符', 'danger'); return; }

    const btn = $('sms-send');
    btn.disabled = true;
    smsHint('正在提交…', 'secondary');
    try {
      await CQAPI.smsSend({ number: number, text: text });
      $('sms-text').value = '';
      smsHint('短信已提交发送', 'success');
      toast('短信已提交', 'success');
      const modal = bootstrap.Modal.getInstance($('sms-send-modal'));
      if (modal) modal.hide();
    } catch (e) {
      smsHint((e && e.message) || '发送失败', 'danger');
    } finally {
      btn.disabled = false;
    }
  }


  function bind() {
    $('sms-send').addEventListener('click', sendSms);
    $('sms-compose').addEventListener('click', function () { openCompose(''); });
    $('sms-refresh').addEventListener('click', async function () {
      try {
        const r = await CQAPI.smsSync();
        if (r && r.ok === false) toast(r.message || '同步失败', 'warning');
      } catch (e) { toast((e && e.message) || '同步失败', 'danger'); }
      await loadSms();
    });
    $('fwd-save').addEventListener('click', saveForward);
    $('fwd-test').addEventListener('click', testForward);
    $('fwd-add').addEventListener('click', function () { openFwdModal(null); });
    $('fwd-type').addEventListener('change', fwdToggleFields);
    $('fwd-modal-save').addEventListener('click', saveFwdChannel);
    $('fwd-enabled').addEventListener('change', async function () {
      forwardCfg.enabled = this.checked;
      try { await persistForward('自动转发已' + (this.checked ? '启用' : '停用')); }
      catch (e) { fwdStatus((e && e.message) || '保存失败', 'text-danger'); }
    });
    $('fwd-list').addEventListener('click', function (ev) {
      const ed = ev.target.closest('[data-fwd-edit]');
      const del = ev.target.closest('[data-fwd-del]');
      if (ed) openFwdModal(fwdChannel(ed.getAttribute('data-fwd-edit')));
      else if (del) deleteFwdChannel(del.getAttribute('data-fwd-del'));
    });
    $('fwd-list').addEventListener('change', async function (ev) {
      const cb = ev.target.closest('[data-fwd-toggle]');
      if (!cb) return;
      const ch = fwdChannel(cb.getAttribute('data-fwd-toggle'));
      if (!ch) return;
      ch.enabled = cb.checked;
      try { await persistForward('渠道已' + (cb.checked ? '启用' : '停用')); }
      catch (e) { fwdStatus((e && e.message) || '保存失败', 'text-danger'); }
    });
    $('sms-select-all').addEventListener('change', function () {
      const on = this.checked;
      document.querySelectorAll('[data-sms-select]').forEach(function (cb) { cb.checked = on; });
      updateSmsBatch();
    });
    $('sms-list').addEventListener('change', function (ev) {
      if (ev.target && ev.target.getAttribute('data-sms-select')) updateSmsBatch();
    });
    $('sms-del-selected').addEventListener('click', deleteSelectedSms);
    $('sms-prev').addEventListener('click', function () {
      if (smsPage > 1) { smsPage--; renderSms(); }
    });
    $('sms-next').addEventListener('click', function () {
      smsPage++; renderSms();
    });
    $('sms-list').addEventListener('click', async function (ev) {
      const rp = ev.target.closest('[data-sms-reply]');
      const more = ev.target.closest('.sms-more');
      const del = ev.target.closest('[data-sms-del]');
      const item = ev.target.closest('[data-sms-item]');
      if (rp) {
        openCompose(rp.getAttribute('data-sms-reply'));
        return;
      }
      if (more) {
        const box = more.previousElementSibling;
        if (box) {
          const clamped = box.classList.toggle('is-clamped');
          more.textContent = clamped ? '展开' : '收起';
        }
        return;
      }
      if (del) {
        const ids = parseSmsIds(del.getAttribute('data-sms-del'));
        if (!ids.length) return;
        const ok = await confirmDialog('删除短信', '删除后不可恢复，确定删除这条短信？', '删除');
        if (!ok) return;
        try {
          for (const id of ids) await CQAPI.smsDelete(id);
          loadSms(); toast('已删除', 'success');
        }
        catch (e) { toast((e && e.message) || '删除失败', 'danger'); }
        return;
      }
      // 点击短信内容即标为已读（勾选框与按钮除外），先给出即时反馈再请求接口
      if (item && !ev.target.closest('input')) {
        item.classList.remove('sms-hit');
        void item.offsetWidth;
        item.classList.add('sms-hit');
        setTimeout(function () { item.classList.remove('sms-hit'); }, 500);
        if (item.getAttribute('data-sms-unread') === '1') {
          item.removeAttribute('data-sms-unread');
          item.classList.remove('sms-unread');
          const badge = item.querySelector('.sms-head .badge');
          if (badge) badge.remove();
          const unreadEl = $('sms-unread');
          unreadEl.textContent = String(Math.max(0, (parseInt(unreadEl.textContent, 10) || 0) - 1));
          const ids = parseSmsIds(item.getAttribute('data-sms-item'));
          try {
            for (const id of ids) await CQAPI.smsRead(id);
            await loadSms();
          } catch (e) {
            toast((e && e.message) || '操作失败', 'danger');
            loadSms();
          }
        }
      }
    });
  }

  function show() {
    loadSms(); loadForward();
    if (!smsTimer) smsTimer = setInterval(loadSms, 20000);
  }
  function hide() {
    if (smsTimer) { clearInterval(smsTimer); smsTimer = null; }
  }

  CQ.register('sms', { init: bind, show: show, hide: hide });

})();
