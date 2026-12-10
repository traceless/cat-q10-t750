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

  /* ---------- AT 终端 ---------- */

  let atBusy = false;

  function atAppend(text) {
    const pre = $('at-output');
    pre.textContent += text;
    pre.scrollTop = pre.scrollHeight;
  }

  async function sendAT(cmd) {
    cmd = (cmd || '').trim();
    if (!cmd || atBusy) return;
    atBusy = true;
    $('at-send').disabled = true;
    atAppend('\n\n> ' + cmd);
    try {
      const r = await CQAPI.at(cmd);
      const out = (r.output || '').replace(/\r/g, '');
      atAppend('\n' + (out.trim() || '(无输出)'));
    } catch (e) {
      atAppend('\n[!] ' + ((e && e.message) || '执行失败'));
    } finally {
      atBusy = false;
      $('at-send').disabled = false;
      $('at-input').focus();
    }
  }

  function bindAT() {
    $('at-send').addEventListener('click', function () {
      sendAT($('at-input').value);
      $('at-input').value = '';
    });
    $('at-input').addEventListener('keydown', function (ev) {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        sendAT($('at-input').value);
        $('at-input').value = '';
      }
    });
    document.querySelectorAll('[data-at]').forEach(function (b) {
      b.addEventListener('click', function () {
        sendAT(b.getAttribute('data-at'));
      });
    });
  }


  CQ.register('at', {
    init: bindAT,
    show: function () { setTimeout(function () { $('at-input').focus(); }, 60); }
  });

})();
