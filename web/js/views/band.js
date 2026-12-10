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

  let bandData = null;

  /* ---------- 频段锁定 ---------- */

  function bandCheckbox(rat, n, label, checked) {
    return '<label class="form-check">' +
      '<input class="form-check-input" type="checkbox" value="' + n + '"' +
      (checked ? ' checked' : '') + '>' +
      '<span class="form-check-label">' + label + '</span></label>';
  }

  function checkedValues(id) {
    return Array.prototype.slice.call(document.querySelectorAll('#' + id + ' input:checked'))
      .map(function (el) { return Number(el.value); });
  }

  function renderBands() {
    if (!bandData) return;
    const en = bandData.enabled || {};
    const cap = bandData.supported || {};
    const enLte = en.lte || [];
    const enNr = en.nr || [];

    $('cur-lte').innerHTML = enLte.length
      ? enLte.map(function (n) { return '<span class="cq-chip">B' + n + '</span>'; }).join('')
      : '<span class="text-secondary">-</span>';
    $('cur-nr').innerHTML = enNr.length
      ? enNr.map(function (n) { return '<span class="cq-chip nr">n' + n + '</span>'; }).join('')
      : '<span class="text-secondary">-</span>';

    $('band-lte').innerHTML = (cap.lte || []).map(function (n) {
      return bandCheckbox('lte', n, 'B' + n, enLte.indexOf(n) >= 0);
    }).join('');
    $('band-nr').innerHTML = (cap.nr || []).map(function (n) {
      return bandCheckbox('nr', n, 'n' + n, enNr.indexOf(n) >= 0);
    }).join('');
  }

  async function loadBands() {
    try {
      bandData = await CQAPI.bands();
      renderBands();
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      showError((e && e.message) || '读取频段失败');
    }
  }

  async function applyBandLock() {
    if (!bandData) return;
    const lte = checkedValues('band-lte');
    const nr = checkedValues('band-nr');
    if (!lte.length && !nr.length) {
      toast('请至少选择一个频段', 'warning');
      return;
    }
    const desc = 'LTE: ' + (lte.length ? lte.join(',') : '不变') +
      ' / NR: ' + (nr.length ? nr.join(',') : '不变') +
      '。modem 将重新注册，90 秒内可保持，否则自动还原。';
    const ok = await confirmDialog('应用频段锁定', desc, '执行锁定');
    if (!ok) return;
    try {
      const r = await CQAPI.bandLock(lte, nr);
      CQ.setPending(r.pending_id, '频段锁定', 90);
      toast('频段锁定已下发，等待网络重新注册', 'dark');
      setTimeout(function () { loadBands(); loadStatus(); }, 5000);
    } catch (e) {
      showError((e && e.message) || '频段锁定失败');
      toast((e && e.message) || '频段锁定失败', 'danger');
    }
  }

  async function restoreBands() {
    const ok = await confirmDialog('恢复全部频段', '将启用设备支持的全部 LTE / NR 频段，并清除频段锁定。', '恢复');
    if (!ok) return;
    try {
      const r = await CQAPI.bandUnlock();
      CQ.clearPending();
      toast(r.message || '已恢复全部频段', 'success');
      setTimeout(function () { loadBands(); loadStatus(); }, 3000);
    } catch (e) {
      toast((e && e.message) || '恢复失败', 'danger');
    }
  }

  /* ---------- 小区锁定 ---------- */

  function nrBandFor(arfcn) {
    const cell = CQ.state.lastStatus.cell || {};
    const first = CQ.state.lastCells[0];
    if (cell.band && first && Number(first.arfcn) === Number(arfcn)) return Number(cell.band);
    return 0;
  }

  function renderCa(ca) {
    const body = $('ca-body');
    if (!body) return;
    const list = (ca && ca.list) || [];
    const badge = $('ca-badge');
    if (!list.length) {
      if (badge) badge.textContent = '单载波';
      body.innerHTML = '<tr><td colspan="6" class="text-center text-secondary py-4">暂无载波数据</td></tr>';
      return;
    }
    if (badge) badge.textContent = list.length > 1 ? (list.length + 'CC 聚合') : '单载波';
    body.innerHTML = list.map(function (c) {
      const role = c.role === 'PCELL'
        ? '<span class="badge bg-green-lt">主载波</span>'
        : '<span class="badge bg-blue-lt">' + (c.role === 'SCC1' ? '辅载波 1' : c.role) + '</span>';
      const bandTxt = c.band
        ? ((c.rat === 'LTE' ? 'B' : 'n') + c.band)
        : '<span class="text-secondary">待确认</span>';
      return '<tr>' +
        '<td>' + role + '</td>' +
        '<td>' + bandTxt + '</td>' +
        '<td>' + (c.pci || '-') + '</td>' +
        '<td>' + (c.arfcn || '-') + '</td>' +
        '<td>' + (c.bw ? c.bw + ' MHz' : '-') + '</td>' +
        '<td>' + (c.rsrp ? c.rsrp + ' dBm' : '-') + '</td>' +
        '</tr>';
    }).join('');
  }

  function renderCellLocks(cells) {
    const body = $('cell-lock-body');
    if (!body) return;
    if (!cells.length) {
      body.innerHTML = '<tr><td colspan="4" class="text-center text-secondary py-4">暂无邻区数据</td></tr>';
      return;
    }
    body.innerHTML = cells.map(function (c) {
      const rsrp = (c.rsrp === null || c.rsrp === undefined) ? '-' : (c.rsrp + ' dBm');
      const tag = c.serving ? ' <span class="badge bg-green-lt">服务</span>' : '';
      const band = nrBandFor(c.arfcn);
      return '<tr>' +
        '<td>' + c.pci + tag + '</td>' +
        '<td>' + (c.arfcn || '-') + '</td>' +
        '<td>' + rsrp + '</td>' +
        '<td class="text-end">' +
        '<button class="btn btn-outline-primary cq-icon-btn" title="锁定" data-lock-pci="' + c.pci + '"' +
        ' data-lock-arfcn="' + (c.arfcn || '') + '" data-lock-band="' + band + '">' +
        '<i class="ti ti-lock"></i></button>' +
        '</td></tr>';
    }).join('');
  }

  async function lockCell(info) {
    const desc = '将锁定 PCI ' + info.pci + ' / ARFCN ' + info.arfcn +
      (info.band ? (' / n' + info.band) : '') +
      '。modem 会重新注册，90 秒内未保持将自动解除。';
    const ok = await confirmDialog('锁定小区', desc, '执行锁定');
    if (!ok) return;
    try {
      const r = await CQAPI.cellLock(info);
      CQ.setPending(r.pending_id, '小区锁定', 90);
      toast('小区锁定已下发', 'dark');
      setTimeout(loadStatus, 5000);
    } catch (e) {
      showError((e && e.message) || '小区锁定失败');
      toast((e && e.message) || '小区锁定失败', 'danger');
    }
  }

  async function unlockCell() {
    const ok = await confirmDialog(
      '解除小区锁定',
      '将清除 LTE / NR 的小区与频点白名单（cell_band_whitelist "0" "0"）。',
      '解除锁定');
    if (!ok) return;
    try {
      const r = await CQAPI.cellUnlock();
      toast(r.message || '已解除', 'success');
      loadStatus();
    } catch (e) {
      toast((e && e.message) || '解除失败', 'danger');
    }
  }

  function bind() {
    $('bands-refresh').addEventListener('click', loadBands);
    $('band-apply').addEventListener('click', applyBandLock);
    $('band-restore').addEventListener('click', restoreBands);
    $('cell-unlock2').addEventListener('click', unlockCell);
    $('cell-lock-body').addEventListener('click', function (ev) {
      const b = ev.target.closest('[data-lock-pci]');
      if (!b) return;
      lockCell({
        pci: Number(b.getAttribute('data-lock-pci')),
        arfcn: Number(b.getAttribute('data-lock-arfcn')),
        band: Number(b.getAttribute('data-lock-band')),
        rat: 'NR5G'
      });
    });
  }

  function renderCells(cells) {
    renderCa(CQ.state.lastStatus.ca);
    renderCellLocks(cells);
  }

  CQ.register('band', {
    init: bind,
    show: function () { loadBands(); renderCells(CQ.state.lastCells); },
    renderCells: renderCells
  });

})();
