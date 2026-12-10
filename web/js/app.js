/* Cat Q10 Console — 仪表盘 + M1 交互 */
(function () {
  'use strict';

  const $ = function (id) { return document.getElementById(id); };
  let polling = null;
  let dashTrafficTimer = null;
  let lastNetSample = null;
  let inFlight = false;
  let currentView = 'dashboard';
  let lastCells = [];
  let lastStatus = {};
  let bandData = null;
  let wifiData = null;
  let wifiPollTimer = null;

  const pending = { id: null, deadline: 0, timer: null, label: '' };

  const RAT_TEXT = { NR5G: '5G NR', LTE: '4G LTE', UMTS: '3G UMTS', GSM: '2G GSM' };
  const RAT_MODE = { lte: '仅 4G', nr: '仅 5G', both: '4G + 5G' };
  const RAT_SHORT = { NR5G: '5G', LTE: '4G', UMTS: '3G', GSM: '2G' };

  function toast(msg, type) {
    const box = $('toast-box');
    if (!box || !window.bootstrap) return;
    const el = document.createElement('div');
    el.className = 'toast align-items-center border-0 bg-' + (type || 'dark');
    el.setAttribute('role', 'alert');
    el.innerHTML = '<div class="d-flex"><div class="toast-body"></div>' +
      '<button type="button" class="btn-close btn-close-white me-2 m-auto" data-bs-dismiss="toast"></button></div>';
    el.querySelector('.toast-body').textContent = msg;
    box.appendChild(el);
    const t = new bootstrap.Toast(el, { delay: 2500 });
    t.show();
    el.addEventListener('hidden.bs.toast', function () { el.remove(); });
  }

  function showError(msg) {
    const el = $('page-error');
    if (!el) return;
    if (!msg) { el.classList.add('d-none'); return; }
    el.textContent = msg;
    el.classList.remove('d-none');
  }

  /* ---------- 主题 ---------- */

  function applyTheme(t) {
    document.documentElement.setAttribute('data-bs-theme', t);
    const meta = document.querySelector('meta[name="theme-color"]');
    if (meta) meta.setAttribute('content', t === 'dark' ? '#0b0f17' : '#f4f6fa');
    document.querySelectorAll('.cq-theme-toggle-btn i').forEach(function (i) {
      i.className = 'ti ' + (t === 'dark' ? 'ti-sun' : 'ti-moon');
    });
  }

  function initTheme() {
    let t = 'light';
    try { t = localStorage.getItem('cq-theme') || 'light'; } catch (e) {}
    if (t !== 'dark') t = 'light';
    applyTheme(t);
    document.querySelectorAll('.cq-theme-toggle-btn').forEach(function (b) {
      b.addEventListener('click', function () {
        t = t === 'dark' ? 'light' : 'dark';
        try { localStorage.setItem('cq-theme', t); } catch (e) {}
        applyTheme(t);
      });
    });
  }

  /* ---------- 移动端抽屉 ---------- */

  function bindDrawer() {
    const sidebar = $('cq-sidebar');
    const backdrop = $('cq-drawer-backdrop');
    if (!sidebar || !backdrop) return;

    function open() {
      sidebar.classList.add('cq-open');
      backdrop.classList.add('show');
      document.body.classList.add('cq-drawer-lock');
    }

    function close() {
      sidebar.classList.remove('cq-open');
      backdrop.classList.remove('show');
      document.body.classList.remove('cq-drawer-lock');
    }

    const btnOpen = $('cq-nav-open');
    const btnClose = $('cq-nav-close');
    if (btnOpen) btnOpen.addEventListener('click', open);
    if (btnClose) btnClose.addEventListener('click', close);
    backdrop.addEventListener('click', close);
    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape') close();
    });
    document.querySelectorAll('#cq-sidebar .nav-link').forEach(function (a) {
      a.addEventListener('click', close);
    });
    window.addEventListener('resize', function () {
      if (window.innerWidth >= 992) close();
    });
  }

  function showLogin() {
    stopPolling();
    $('app-view').classList.add('d-none');
    $('login-view').classList.remove('d-none');
    setTimeout(function () { $('login-pass').focus(); }, 60);
  }

  function showApp() {
    $('login-view').classList.add('d-none');
    $('app-view').classList.remove('d-none');
    loadStatus();
    loadDashTraffic();
    startPolling();
  }

  function startPolling() {
    stopPolling();
    polling = setInterval(function () {
      if (document.hidden || inFlight) return;
      loadStatus();
    }, 3000);
    dashTrafficTimer = setInterval(loadDashTraffic, 60000);
  }

  function stopPolling() {
    if (polling) { clearInterval(polling); polling = null; }
    if (dashTrafficTimer) { clearInterval(dashTrafficTimer); dashTrafficTimer = null; }
  }

  async function loadDashTraffic() {
    try {
      const r = await CQAPI.traffic();
      const used = Number(r.month_used) || 0;
      const quota = Number(r.quota_bytes) || 0;
      $('dash-month').textContent = fmtGB(used);
      $('dash-day').textContent = fmtGB(r.day_used);
      const bar = $('dash-quota-bar');
      if (quota > 0) {
        const pct = Math.min(100, Math.round(used / quota * 100));
        bar.style.width = pct + '%';
        bar.className = 'progress-bar' + (used >= quota ? ' bg-danger' : (pct >= 90 ? ' bg-warning' : ''));
        $('dash-quota-text').textContent = '已用 ' + pct + '% · 剩余 ' +
          fmtGB(Math.max(0, quota - used)) + ' / 共 ' + fmtGB(quota);
      } else {
        bar.style.width = '0%';
        bar.className = 'progress-bar';
        $('dash-quota-text').textContent = '未设置月度限额';
      }
    } catch (e) {
      $('dash-quota-text').textContent = (e && e.message) || '流量读取失败';
    }
  }

  /* ---------- 格式化 ---------- */

  function fmtUptime(sec) {
    sec = Number(sec) || 0;
    const d = Math.floor(sec / 86400);
    const h = Math.floor((sec % 86400) / 3600);
    const m = Math.floor((sec % 3600) / 60);
    if (d > 0) return d + ' 天 ' + h + ' 小时';
    if (h > 0) return h + ' 小时 ' + m + ' 分';
    return m + ' 分 ' + Math.floor(sec % 60) + ' 秒';
  }

  function fmtBytes(n) {
    n = Number(n);
    if (!isFinite(n) || n < 0) n = 0;
    if (n < 1024) return Math.round(n) + ' B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    let i = -1;
    do { n = n / 1024; i++; } while (n >= 1024 && i < units.length - 1);
    return n.toFixed(n >= 100 ? 0 : 1) + ' ' + units[i];
  }

  function updateRates(net) {
    const tx = Number(net.tx);
    const rx = Number(net.rx);
    if (!isFinite(tx) || !isFinite(rx)) return;
    const now = Date.now();
    if (lastNetSample) {
      const dt = (now - lastNetSample.ts) / 1000;
      if (dt >= 1) {
        const down = Math.max(0, rx - lastNetSample.rx) / dt;
        const up = Math.max(0, tx - lastNetSample.tx) / dt;
        $('rate-down').textContent = fmtBytes(down) + '/s';
        $('rate-up').textContent = fmtBytes(up) + '/s';
      }
    }
    lastNetSample = { ts: now, tx: tx, rx: rx };
  }

  function quality(rsrp) {
    if (rsrp === null || rsrp === undefined) return { label: '未知', bars: 0, cls: '' };
    if (rsrp >= -85) return { label: '强', bars: 5, cls: 'good' };
    if (rsrp >= -95) return { label: '良好', bars: 4, cls: 'good' };
    if (rsrp >= -105) return { label: '一般', bars: 3, cls: 'warn' };
    if (rsrp >= -115) return { label: '较弱', bars: 2, cls: 'bad' };
    return { label: '弱', bars: 1, cls: 'bad' };
  }

  function snrQuality(snr) {
    if (snr === null || snr === undefined) return '未知';
    if (snr >= 20) return '信号质量优秀';
    if (snr >= 13) return '信号质量良好';
    if (snr >= 5) return '信号质量一般';
    return '信号质量较差';
  }

  /* ---------- 渲染 ---------- */

  function syncRatButtons(mode) {
    const map = { lte: 'rat-lte', nr: 'rat-nr', both: 'rat-both' };
    ['rat-lte', 'rat-nr', 'rat-both'].forEach(function (id) {
      const b = $(id);
      if (!b) return;
      const on = id === map[mode];
      b.classList.toggle('btn-primary', on);
      b.classList.toggle('btn-outline-secondary', !on);
    });
  }

  function render(d) {
    lastStatus = d;
    const dev = d.device || {};
    const sim = d.sim || {};
    const sig = d.signal || {};
    const cell = d.cell || {};
    const att = d.attach || {};
    const net = d.net || {};
    const temp = d.temp || {};
    const bat = d.battery || {};

    const rat = sig.rat || cell.rat || '-';
    const ratText = RAT_TEXT[rat] || rat;
    const rsrp = (sig.rsrp === null || sig.rsrp === undefined) ? null : Number(sig.rsrp);
    const snr = (sig.snr === null || sig.snr === undefined) ? null : Number(sig.snr);
    const registered = (att.ps === 'Attached' || att.ps === 'attached');

    $('badge-reg').textContent = registered ? '已注册 ' + ratText : '未注册';
    $('badge-reg').className = 'badge ' + (registered ? 'bg-green-lt' : 'bg-red-lt');
    $('badge-rat').textContent = cell.band ? ('n' + cell.band) : ratText;
    $('dev-online').className = 'badge ' + (registered ? 'bg-green-lt' : 'bg-red-lt');
    $('dev-online').textContent = registered ? '在线' : '离线';
    $('hero-operator').textContent = sim.operator || 'Cat Q10';

    $('hero-meta').textContent = [
      ratText,
      cell.band ? ('n' + cell.band) : '',
      cell.bw || ''
    ].filter(Boolean).join(' · ');

    const ratMode = d.lock && d.lock.rat;
    $('rat-current').textContent = '（' + (RAT_SHORT[rat] || '未知') + '）';
    syncRatButtons(ratMode);

    const q = quality(rsrp);
    const ring = $('rsrp-ring');
    ring.classList.remove('good', 'warn', 'bad');
    if (q.cls) ring.classList.add(q.cls);
    let pct = 0;
    if (rsrp !== null) pct = Math.max(0, Math.min(100, Math.round((rsrp + 140) / 96 * 100)));
    ring.style.setProperty('--p', pct);
    $('rsrp-val').textContent = (rsrp === null ? '-' : rsrp);

    $('sig-level').textContent = q.label;
    $('sig-desc').textContent = rsrp === null ? '无信号数据' : ('RSRP ' + rsrp + ' dBm');
    const bars = $('sig-bars').children;
    for (let i = 0; i < bars.length; i++) bars[i].className = i < q.bars ? 'on' : '';

    $('snr-val').textContent = (snr === null ? '-' : snr);
    $('snr-desc').textContent = snrQuality(snr);
    $('uptime-val').textContent = fmtUptime(d.uptime);
    $('load-val').textContent = '负载 ' + (d.load || '-');
    $('dash-temp').textContent = (temp.soc !== undefined) ? temp.soc : '-';
    $('dash-batt').textContent = (bat.capacity !== undefined) ? bat.capacity : '-';
    $('dash-batt-state').textContent = bat.status || '-';
    $('dash-ipv4').textContent = net.ipv4 || '-';
    updateRates(net);

    $('side-kernel').textContent = dev.kernel || '-';

    lastCells = d.cells || [];
    if (currentView === 'band') renderCellLocks(lastCells);

    if (d.pending) {
      if (!pending.id) {
        pending.id = d.pending.id;
        pending.deadline = Date.now() + Math.max(1, d.pending.remain || 90) * 1000;
        showPending('配置变更');
      }
    } else if (pending.id && !pending.timer) {
      hidePending();
    }

    $('updated-at').textContent = new Date().toLocaleTimeString('zh-CN', { hour12: false });
    showError('');
  }

  /* ---------- 视图切换 ---------- */

  function setView(name) {
    currentView = name;
    const views = { dashboard: 'view-dashboard', band: 'view-band', wifi: 'view-wifi', sms: 'view-sms', traffic: 'view-traffic', speed: 'view-speed', system: 'view-system', at: 'view-at' };
    Object.keys(views).forEach(function (k) {
      $(views[k]).classList.toggle('d-none', k !== name);
    });

    document.querySelectorAll('[data-nav]').forEach(function (a) {
      a.parentElement.classList.toggle('active', a.getAttribute('data-nav') === name);
    });

    const titles = {
      dashboard: ['仪表盘', '设备运行状态总览'],
      band: ['锁频与小区', 'LTE / NR5G 频段锁定与 PCI 小区锁定'],
      wifi: ['WiFi', '2.4G / 5G 无线设置'],
      sms: ['短信', '收发与自动转发'],
      traffic: ['流量', '本月用量与套餐限额'],
      speed: ['测速', '多节点带宽与延迟测试'],
      system: ['系统信息', '硬件、WAN、资源与日志'],
      at: ['AT 终端', '底层调试与诊断']
    };
    const t = titles[name] || titles.dashboard;
    const title = document.querySelector('.page-title');
    const pretitle = document.querySelector('.page-pretitle');
    if (title) title.textContent = t[0];
    if (pretitle) pretitle.textContent = t[1];

    if (name === 'dashboard') loadDashTraffic();
    if (name === 'band') { loadBands(); renderCellLocks(lastCells); }
    if (name === 'wifi') loadWifi();
    if (name === 'sms') {
      loadSms(); loadForward();
      if (!smsTimer) smsTimer = setInterval(loadSms, 20000);
    } else if (smsTimer) {
      clearInterval(smsTimer); smsTimer = null;
    }
    if (name === 'traffic') loadTraffic();
    if (name === 'speed') loadSpeed();
    if (name === 'system') { loadSystem(); loadLogs(); loadAudit(); loadQos(); }
    if (name === 'at') setTimeout(function () { $('at-input').focus(); }, 60);
  }

  function bindNav() {
    document.querySelectorAll('[data-nav]').forEach(function (a) {
      a.addEventListener('click', function (ev) {
        const name = a.getAttribute('data-nav');
        if (name === 'dashboard' || name === 'band' || name === 'cell' || name === 'wifi' ||
            name === 'sms' || name === 'traffic' || name === 'speed' || name === 'system' || name === 'at') {
          ev.preventDefault();
          location.hash = '#/' + (name === 'dashboard' ? '' : name);
          setView(name);
          return;
        }
        ev.preventDefault();
        toast('该模块将在后续里程碑开放', 'dark');
      });
    });
  }

  /* ---------- 确认弹窗 ---------- */

  function confirmDialog(title, desc, okLabel) {
    return new Promise(function (resolve) {
      const el = $('confirm-modal');
      const ok = $('confirm-ok');
      $('confirm-title').textContent = title;
      $('confirm-desc').textContent = desc;
      ok.textContent = okLabel || '确认';
      const modal = bootstrap.Modal.getOrCreateInstance(el);
      let done = false;
      function cleanup() {
        ok.removeEventListener('click', onOk);
        el.removeEventListener('hidden.bs.modal', onHidden);
      }
      function onOk() { done = true; modal.hide(); cleanup(); resolve(true); }
      function onHidden() { if (!done) { cleanup(); resolve(false); } }
      ok.addEventListener('click', onOk);
      el.addEventListener('hidden.bs.modal', onHidden);
      modal.show();
    });
  }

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
      pending.id = r.pending_id;
      pending.deadline = Date.now() + 90 * 1000;
      showPending('频段锁定');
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
      hidePending();
      toast(r.message || '已恢复全部频段', 'success');
      setTimeout(function () { loadBands(); loadStatus(); }, 3000);
    } catch (e) {
      toast((e && e.message) || '恢复失败', 'danger');
    }
  }

  /* ---------- 小区锁定 ---------- */

  function nrBandFor(arfcn) {
    const cell = lastStatus.cell || {};
    const first = lastCells[0];
    if (cell.band && first && Number(first.arfcn) === Number(arfcn)) return Number(cell.band);
    return 0;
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
        '<button class="btn btn-sm btn-outline-primary" data-lock-pci="' + c.pci + '"' +
        ' data-lock-arfcn="' + (c.arfcn || '') + '" data-lock-band="' + band + '">锁定</button>' +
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
      pending.id = r.pending_id;
      pending.deadline = Date.now() + 90 * 1000;
      showPending('小区锁定');
      toast('小区锁定已下发', 'dark');
      setTimeout(loadStatus, 5000);
    } catch (e) {
      showError((e && e.message) || '小区锁定失败');
      toast((e && e.message) || '小区锁定失败', 'danger');
    }
  }

  /* ---------- WiFi ---------- */

  const WIFI_CHANNELS = {
    '2g': [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
    '5g': [0, 36, 40, 44, 48, 52, 56, 60, 64, 100, 104, 108, 112, 116,
      120, 124, 128, 132, 136, 140, 144, 149, 153, 157, 161, 165]
  };
  const WIFI_HT = {
    '2g': ['HT20', 'HT40'],
    '5g': ['VHT20', 'VHT40', 'VHT80']
  };
  const WIFI_LABEL = { '2g': '2.4G', '5g': '5G' };

  function setWifiStatus(msg, type) {
    const el = $('wifi-status');
    if (!msg) { el.classList.add('d-none'); return; }
    el.className = 'alert alert-' + (type || 'info');
    el.textContent = msg;
  }

  function isEditingWifi() {
    const el = document.activeElement;
    return !!(el && $('view-wifi').contains(el) && el.tagName !== 'BUTTON');
  }

  function fillBandForm(band, b, allowOverwrite) {
    const p = 'wifi-' + band + '-';
    const actual = [];
    if (!b.enabled) actual.push('未启用');
    else {
      if (b.actual_ssid) actual.push('当前 SSID: ' + b.actual_ssid);
      if (b.actual_channel) actual.push('信道 ' + b.actual_channel);
      if (b.actual_width) actual.push(b.actual_width + ' MHz');
      actual.push('客户端 ' + (b.client_count || 0));
    }
    $(p + 'actual').textContent = actual.join(' · ');

    if (!allowOverwrite) return;

    const chSel = $(p + 'channel');
    chSel.innerHTML = WIFI_CHANNELS[band].map(function (n) {
      return '<option value="' + n + '">' + (n === 0 ? '自动' : n) + '</option>';
    }).join('');
    chSel.value = String(b.channel || 0);

    const htSel = $(p + 'htmode');
    const hts = WIFI_HT[band].slice();
    if (b.htmode && hts.indexOf(b.htmode) < 0) hts.push(b.htmode);
    htSel.innerHTML = hts.map(function (m) {
      return '<option value="' + m + '">' + m + '</option>';
    }).join('');
    htSel.value = b.htmode || hts[0];

    $(p + 'enabled').checked = !!b.enabled;
    $(p + 'ssid').value = b.ssid || '';
    $(p + 'key').value = b.key || '';
    $(p + 'hidden').checked = !!b.hidden;
  }

  function renderWifi() {
    if (!wifiData) return;
    const bands = wifiData.bands || {};
    const editable = !isEditingWifi();

    ['2g', '5g'].forEach(function (band) {
      if (bands[band]) fillBandForm(band, bands[band], editable);
    });

    const rows = [];
    ['2g', '5g'].forEach(function (band) {
      const b = bands[band];
      if (!b) return;
      (b.clients || []).forEach(function (c) {
        const inact = (c.inactive === undefined) ? '-' : (c.inactive >= 1000 ? (c.inactive / 1000).toFixed(1) + ' s' : c.inactive + ' ms');
        rows.push('<tr><td>' + WIFI_LABEL[band] + '</td><td>' + c.mac + '</td><td>' +
          (c.signal === undefined ? '-' : c.signal + ' dBm') + '</td><td>' + inact + '</td></tr>');
      });
    });

    $('wifi-client-count').textContent = '共 ' + rows.length + ' 个客户端';
    $('wifi-clients').innerHTML = rows.length ? rows.join('')
      : '<tr><td colspan="4" class="text-center text-secondary py-4">暂无客户端</td></tr>';
  }

  async function loadWifi() {
    try {
      wifiData = await CQAPI.wifi();
      renderWifi();
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      setWifiStatus((e && e.message) || '读取 WiFi 配置失败', 'danger');
    }
  }

  function pollWifi(band, ssid, enabled) {
    if (wifiPollTimer) { clearTimeout(wifiPollTimer); wifiPollTimer = null; }
    let attempts = 0;
    function tick() {
      attempts++;
      if (attempts > 20) {
        setWifiStatus('配置已提交，但未在预期时间内确认生效，请稍后刷新页面。', 'warning');
        return;
      }
      CQAPI.wifi().then(function (d) {
        wifiData = d;
        renderWifi();
        const b = (d.bands || {})[band];
        const applied = enabled ? (b && b.actual_ssid === ssid) : (b && !b.enabled);
        if (applied) {
          setWifiStatus('WiFi 配置已生效', 'success');
          toast('WiFi 配置已生效', 'success');
        } else {
          wifiPollTimer = setTimeout(tick, 2500);
        }
      }).catch(function () {
        wifiPollTimer = setTimeout(tick, 2500);
      });
    }
    tick();
  }

  async function saveWifi(band) {
    const b = (wifiData && wifiData.bands && wifiData.bands[band]) || null;
    if (!b) { toast('无线配置未加载', 'warning'); return; }

    const p = 'wifi-' + band + '-';
    const enabled = $(p + 'enabled').checked;
    const ssid = $(p + 'ssid').value.trim();
    const key = $(p + 'key').value;
    const hidden = $(p + 'hidden').checked;
    const channel = Number($(p + 'channel').value);
    const htmode = $(p + 'htmode').value;

    if (!ssid || ssid.length > 32) { toast('SSID 需要 1–32 个字符', 'warning'); return; }
    if (key.length < 8 || key.length > 63) { toast('密码长度需要 8–63 位', 'warning'); return; }

    let desc = '将保存 ' + WIFI_LABEL[band] + ' 配置：SSID「' + ssid + '」';
    desc += enabled ? '，AP 会重启，已连接客户端将短暂断开。' : '，该频段将被关闭。';
    if (band === '5g' && enabled) desc += ' 启用 5G 时完整重载可能需约 3 分钟（CAC）。';

    const ok = await confirmDialog('保存 WiFi 配置', desc, '保存并重启');
    if (!ok) return;

    try {
      await CQAPI.wifiSet({
        band: band, enabled: enabled, ssid: ssid, key: key,
        hidden: hidden, channel: channel, htmode: htmode
      });
      setWifiStatus('配置已提交，WiFi 正在重启…', 'info');
      toast('配置已提交', 'dark');
      pollWifi(band, ssid, enabled);
    } catch (e) {
      setWifiStatus((e && e.message) || '保存失败', 'danger');
      toast((e && e.message) || '保存失败', 'danger');
    }
  }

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
    $('sms-unread').textContent = (smsData.unread || 0) + ' 未读';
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
      return '<div class="list-group-item">' +
        '<div class="sms-item">' +
        '<input class="form-check-input sms-check" type="checkbox" data-sms-select="' + msg.id + '" data-sms-ids="' + ids + '">' +
        '<div class="sms-body">' +
        '<div class="sms-head"><b>' + escHtml(msg.phone) + '</b>' +
        (msg.read ? '' : '<span class="badge bg-blue-lt">未读</span>') +
        '<span class="text-secondary small ms-auto">' + escHtml(msg.datetime) + '</span></div>' +
        '<div class="sms-content">' + escHtml(msg.content) + '</div>' +
        '</div><div class="btn-list flex-nowrap">' +
        (msg.read ? '' : '<button class="btn btn-sm btn-outline-secondary cq-icon-btn" data-sms-read="' + ids + '" title="标为已读"><i class="ti ti-mail-opened"></i></button>') +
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
    else toast('已删除 ' + count + ' 条短信', 'dark');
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
    } catch (e) {
      smsHint((e && e.message) || '发送失败', 'danger');
    } finally {
      btn.disabled = false;
    }
  }

  /* ---------- 流量 ---------- */

  function fmtGB(bytes) {
    const n = Number(bytes) || 0;
    if (n >= 1024 * 1024 * 1024) return (n / 1024 / 1024 / 1024).toFixed(2) + ' GB';
    if (n >= 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
    return Math.round(n / 1024) + ' KB';
  }

  async function loadTraffic() {
    try {
      const r = await CQAPI.traffic();
      const used = Number(r.month_used) || 0;
      const quota = Number(r.quota_bytes) || 0;
      $('traffic-month').textContent = fmtGB(used);
      $('traffic-day').textContent = fmtGB(r.day_used);
      $('traffic-total').textContent = fmtGB(r.used_total);
      $('traffic-iface').textContent = r.iface || '-';
      const pct = quota > 0 ? Math.min(100, used / quota * 100) : 0;
      const bar = $('traffic-bar');
      bar.style.width = pct.toFixed(1) + '%';
      bar.className = 'progress-bar' + (pct >= 100 ? ' bg-danger' : (pct >= 90 ? ' bg-warning' : ''));
      $('traffic-enabled').checked = !!r.enabled;
      $('traffic-quota').value = quota > 0 ? (quota / 1024 / 1024 / 1024).toFixed(2) : 0;
      $('traffic-billing').value = r.billing_day || 1;
      $('traffic-sample').value = r.sample || 60;
      $('traffic-cutoff').checked = !!r.cutoff_enabled;
      const bits = [];
      bits.push(r.enabled ? '限额已启用' : '限额未启用');
      if (quota > 0) bits.push('已用 ' + pct.toFixed(1) + '%');
      if (r.over) bits.push('已超限');
      if (r.cutoff_active) bits.push('已执行断网');
      if (r.updated) bits.push('更新于 ' + new Date(Number(r.updated) * 1000)
        .toLocaleTimeString('zh-CN', { hour12: false }));
      if (r.stale) bits.push('采样可能已停止');
      $('traffic-status').textContent = bits.join(' · ');
      $('traffic-status').className = 'text-secondary small mt-2' + (r.over ? ' text-danger' : '');
    } catch (e) {
      $('traffic-status').textContent = (e && e.message) || '读取流量失败';
    }
  }

  async function saveTraffic() {
    const enabled = $('traffic-enabled').checked;
    const quotaGB = Number($('traffic-quota').value) || 0;
    const cutoff = $('traffic-cutoff').checked;
    if (enabled && cutoff && quotaGB > 0) {
      if (!confirm('启用后，本月用量达到 ' + quotaGB + ' GB 时会阻断内网设备上网。确定继续？')) return;
    }
    const btn = $('traffic-save');
    btn.disabled = true;
    try {
      await CQAPI.trafficSet({
        enabled: enabled,
        quota_mb: Math.round(quotaGB * 1024),
        billing_day: Number($('traffic-billing').value) || 1,
        sample: Number($('traffic-sample').value) || 60,
        cutoff: cutoff,
        confirm: true
      });
      toast('流量设置已保存', 'success');
      loadTraffic();
    } catch (e) {
      toast((e && e.message) || '保存失败', 'danger');
    } finally {
      btn.disabled = false;
    }
  }

  async function resetTraffic() {
    if (!confirm('确定重置流量统计？累计值归零，套餐周期从当前时间重新计算。')) return;
    try {
      await CQAPI.trafficReset();
      toast('流量统计已重置', 'success');
      loadTraffic();
    } catch (e) {
      toast((e && e.message) || '重置失败', 'danger');
    }
  }

  /* ---------- QoS ---------- */

  async function loadQos() {
    try {
      const r = await CQAPI.qos();
      const rows = (r.sessions || []).map(function (s) {
        return '<tr><td>' + escHtml(String(s.cid || '-')) + '</td><td>' +
          escHtml(String(s.bearer || '-')) + '</td><td>' + escHtml(s.apn || '-') +
          '</td><td>' + escHtml(s.ip || '-') + '</td><td>' + escHtml(s.gateway || '-') +
          '</td><td>' + escHtml([s.dns1, s.dns2].filter(Boolean).join(', ') || '-') + '</td></tr>';
      }).join('');
      $('qos-sessions').innerHTML = rows ||
        '<tr><td colspan="6" class="text-center text-secondary py-4">当前无活动 PDP 会话</td></tr>';
    } catch (e) {
      $('qos-sessions').innerHTML = '<tr><td colspan="6" class="text-center text-danger py-4">' +
        escHtml((e && e.message) || '读取失败') + '</td></tr>';
    }
  }

  /* ---------- 系统信息 ---------- */

  function renderSystem(s) {
    $('sys-model').textContent = s.model || '-';
    $('sys-firmware').textContent = (s.release || '-') + (s.revision ? ' / ' + s.revision : '');
    $('sys-kernel').textContent = s.kernel || '-';
    $('sys-arch').textContent = s.arch || '-';
    $('sys-uptime').textContent = fmtUptime(s.uptime);
    $('sys-load').textContent = (s.load || []).map(function (n) { return Number(n || 0).toFixed(2); }).join(' / ');
    $('sys-imsi').textContent = s.imsi || '-';
    $('sys-iccid').textContent = s.iccid || '-';
    $('sys-imei').textContent = s.imei || '-';

    const wan = s.wan || {};
    $('sys-wan-ip').textContent = wan.ip || '-';
    $('sys-dns').textContent = (wan.dns || []).join(', ') || '-';
    const tr = wan.traffic || {};
    $('sys-wan-traffic').textContent = '↓ ' + fmtBytes(tr.rx_bytes) + ' / ↑ ' + fmtBytes(tr.tx_bytes);

    const mem = s.memory || {};
    $('sys-mem').textContent = fmtBytes(mem.available) + ' 可用 / ' + fmtBytes(mem.total);
    const sg = s.storage || {};
    $('sys-data').textContent = sg.data ? (fmtBytes(sg.data.used) + ' / ' + fmtBytes(sg.data.total)) : '-';
    $('sys-tmp').textContent = sg.tmp ? (fmtBytes(sg.tmp.used) + ' / ' + fmtBytes(sg.tmp.total)) : '-';
    const wf = s.wifi || {};
    ['2g', '5g'].forEach(function (band) {
      const t = wf[band] || {};
      $('sys-wifi-' + band).textContent = '↓ ' + fmtBytes(t.rx_bytes) + ' / ↑ ' + fmtBytes(t.tx_bytes);
    });
  }

  async function loadSystem() {
    try {
      renderSystem(await CQAPI.system());
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      showError((e && e.message) || '读取系统信息失败');
    }
  }

  async function loadLogs() {
    try {
      const r = await CQAPI.logs();
      const el = $('sys-log');
      el.textContent = (r.lines || []).join('\n') || '暂无日志';
      el.scrollTop = el.scrollHeight;
    } catch (e) {
      $('sys-log').textContent = (e && e.message) || '读取日志失败';
    }
  }

  const AUDIT_LABEL = {
    'rat.set': '切换网络模式',
    'band.lock': '锁定频段',
    'band.unlock': '恢复全部频段',
    'cell.lock': '锁定小区',
    'cell.unlock': '解除小区锁',
    'lock.confirm': '保持变更',
    'lock.cancel': '还原变更',
    'wifi.set': '修改 WiFi',
    'sms.send': '发送短信',
    'sms.send_fail': '短信发送失败',
    'forward.set': '修改短信转发',
    'forward.test': '测试短信转发',
    'sms.smsc': '修改短信中心',
    'sms.ussd': '发送 USSD',
    'traffic.set': '修改流量设置',
    'traffic.reset': '重置流量统计',
    'imei.set': '修改 IMEI',
    'imei.set_fail': '修改 IMEI 失败',
    'system.reboot': '重启设备'
  };

  let auditEntries = [];
  let auditPage = 1;
  const AUDIT_PAGE_SIZE = 10;

  function renderAudit() {
    const pages = Math.max(1, Math.ceil(auditEntries.length / AUDIT_PAGE_SIZE));
    auditPage = Math.min(Math.max(1, auditPage), pages);
    const start = (auditPage - 1) * AUDIT_PAGE_SIZE;
    const rows = auditEntries.slice(start, start + AUDIT_PAGE_SIZE).map(function (e) {
      const d = new Date(Number(e.ts) * 1000);
      const time = isNaN(d.getTime()) ? '-' : d.toLocaleString('zh-CN', { hour12: false });
      return '<tr><td class="text-nowrap">' + escHtml(time) + '</td><td>' +
        escHtml(e.user) + '</td><td class="text-nowrap">' +
        escHtml(AUDIT_LABEL[e.action] || e.action) + '</td><td class="small text-secondary">' +
        escHtml(e.detail) + '</td></tr>';
    }).join('');
    $('sys-audit').innerHTML = rows ||
      '<tr><td colspan="4" class="text-center text-secondary py-4">暂无审计记录</td></tr>';
    $('sys-audit-info').textContent = '第 ' + auditPage + ' / ' + pages +
      ' 页 · 共 ' + auditEntries.length + ' 条';
    $('sys-audit-prev').disabled = auditPage <= 1;
    $('sys-audit-next').disabled = auditPage >= pages;
  }

  async function loadAudit() {
    try {
      const r = await CQAPI.audit();
      auditEntries = r.entries || [];
      auditPage = 1;
      renderAudit();
    } catch (e) {
      auditEntries = [];
      $('sys-audit').innerHTML = '<tr><td colspan="4" class="text-center text-danger py-4">' +
        escHtml((e && e.message) || '读取审计日志失败') + '</td></tr>';
      $('sys-audit-info').textContent = '-';
      $('sys-audit-prev').disabled = true;
      $('sys-audit-next').disabled = true;
    }
  }

  /* ---------- 测速 ---------- */

  let speedTimer = null;

  function fmtMbps(v) {
    if (v === undefined || v === null) return '-';
    return (Number(v) / 1e6).toFixed(1);
  }

  function renderSpeed(s) {
    const state = $('speed-state');
    if (s.running) {
      state.className = 'badge bg-yellow-lt';
      state.textContent = '测速中…';
    } else if (s.error) {
      state.className = 'badge bg-red-lt';
      state.textContent = '失败';
    } else if (s.download || s.upload) {
      state.className = 'badge bg-green-lt';
      state.textContent = '完成';
    } else {
      state.className = 'badge bg-secondary-lt';
      state.textContent = '空闲';
    }

    $('speed-down').textContent = fmtMbps(s.download);
    $('speed-up').textContent = fmtMbps(s.upload);

    let meta = '';
    if (s.host) meta = (s.mode === 'http' ? 'HTTP · ' : 'iperf3 · ') + s.host +
      (s.mode === 'http' ? '' : ':' + (s.port || 5201)) +
      ' · ' + (s.direction === 'up' ? '上行' : '下行') + ' · ' + (s.duration || '-') + ' 秒';
    if (s.error) meta += (meta ? ' · ' : '') + s.error;
    $('speed-meta').textContent = meta || '尚未测速';
  }

  function scheduleSpeedPoll() {
    if (speedTimer) clearTimeout(speedTimer);
    speedTimer = setTimeout(function () {
      if (currentView === 'speed') loadSpeed();
    }, 2000);
  }

  async function loadSpeed() {
    try {
      const s = await CQAPI.speedStatus();
      renderSpeed(s);
      if (s.running) scheduleSpeedPoll();
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      $('speed-meta').textContent = (e && e.message) || '读取测速状态失败';
    }
  }

  async function startSpeed() {
    const mode = $('speed-mode').value;
    const node = $('speed-node').value;
    let host = '', port = 0;
    if (mode === 'iperf') {
      const sel = $('speed-server').value;
      if (sel === '__custom__') {
        host = $('speed-host').value.trim();
        port = Number($('speed-port').value) || 5201;
      } else {
        const parts = sel.split('|');
        host = parts[0];
        port = Number(parts[1]) || 5201;
      }
      if (!host) { toast('请填写测速服务器', 'warning'); return; }
    }

    const btn = $('speed-start');
    btn.disabled = true;
    try {
      await CQAPI.speedStart({
        mode: mode, host: host, port: port, node: node,
        direction: $('speed-direction').value,
        duration: Number($('speed-duration').value) || 5
      });
      toast('测速已开始', 'dark');
      renderSpeed({ running: true, mode: mode, host: host || 'speed.cloudflare.com', port: port });
      scheduleSpeedPoll();
    } catch (e) {
      toast((e && e.message) || '测速启动失败', 'danger');
    } finally {
      btn.disabled = false;
    }
  }

  async function testLatency() {
    const node = $('speed-node').value;
    const btn = $('speed-latency');
    btn.disabled = true;
    $('speed-latency-result').textContent = '正在 Ping 节点…';
    try {
      const r = await CQAPI.speedLatency(node);
      if (!r.ok) {
        $('speed-latency-result').textContent = (r.name || node) + '：' + (r.error || '测试失败') +
          (r.loss != null ? '，丢包 ' + r.loss + '%' : '');
        return;
      }
      $('speed-latency-result').textContent = (r.name || node) + '：平均 ' + Number(r.avg).toFixed(1) +
        ' ms · 抖动 ' + Number(r.jitter).toFixed(1) + ' ms · 最小/最大 ' +
        Number(r.min).toFixed(1) + '/' + Number(r.max).toFixed(1) + ' ms · 丢包 ' + r.loss + '%';
    } catch (e) {
      $('speed-latency-result').textContent = (e && e.message) || '延迟测试失败';
    } finally {
      btn.disabled = false;
    }
  }

  function pendingTick() {
    const left = Math.max(0, Math.ceil((pending.deadline - Date.now()) / 1000));
    $('pending-count').textContent = left;
    if (left <= 0) {
      clearInterval(pending.timer);
      pending.timer = null;
      pending.id = null;
      $('pending-alert').classList.add('d-none');
      toast('未在时限内确认，已自动还原', 'warning');
      setTimeout(loadStatus, 3000);
    }
  }

  function showPending(label) {
    pending.label = label;
    $('pending-title').textContent = '已应用「' + label + '」';
    $('pending-desc').textContent = 'modem 正在重新注册，请在倒计时结束前确认，否则自动还原。';
    $('pending-alert').classList.remove('d-none');
    pendingTick();
    if (pending.timer) clearInterval(pending.timer);
    pending.timer = setInterval(pendingTick, 1000);
  }

  function hidePending() {
    if (pending.timer) { clearInterval(pending.timer); pending.timer = null; }
    pending.id = null;
    $('pending-alert').classList.add('d-none');
  }

  async function changeRat(mode) {
    const label = RAT_MODE[mode] || mode;
    const ok = await confirmDialog(
      '切换网络模式',
      '将切换到「' + label + '」。modem 会重新注册，期间 10–30 秒可能短暂断网。90 秒内可保持，否则自动还原。',
      '执行切换');
    if (!ok) return;
    try {
      const r = await CQAPI.rat(mode);
      pending.id = r.pending_id;
      pending.deadline = Date.now() + (r.revert_in || 90) * 1000;
      showPending(label);
      toast('已下发「' + label + '」，等待网络重新注册', 'dark');
      setTimeout(loadStatus, 5000);
    } catch (e) {
      showError((e && e.message) || '切换失败');
      toast((e && e.message) || '切换失败', 'danger');
    }
  }

  async function keepConfig() {
    if (!pending.id) return;
    try {
      await CQAPI.confirmLock(pending.id);
      hidePending();
      toast('已保持当前配置', 'success');
      setTimeout(loadStatus, 3000);
    } catch (e) {
      toast((e && e.message) || '保持失败', 'danger');
    }
  }

  async function revertConfig() {
    if (!pending.id) { hidePending(); return; }
    try {
      const r = await CQAPI.cancelLock();
      hidePending();
      toast(r.message || '已还原', 'success');
      setTimeout(loadStatus, 3000);
    } catch (e) {
      toast((e && e.message) || '还原失败', 'danger');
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

  /* ---------- 数据 ---------- */

  async function loadStatus() {
    if (inFlight) return;
    inFlight = true;
    try {
      const d = await CQAPI.status();
      render(d);
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      showError((e && e.message) ? e.message : '读取状态失败');
    } finally {
      inFlight = false;
    }
  }

  /* ---------- 登录 ---------- */

  async function doLogin(ev) {
    ev.preventDefault();
    const btn = $('login-btn');
    const err = $('login-error');
    err.classList.add('d-none');
    btn.disabled = true;
    btn.textContent = '登录中…';
    try {
      await CQAPI.login($('login-user').value.trim(), $('login-pass').value);
      await CQAPI.whoami();
      $('login-pass').value = '';
      showApp();
    } catch (e) {
      err.textContent = (e && e.message) ? e.message : '登录失败';
      err.classList.remove('d-none');
    } finally {
      btn.disabled = false;
      btn.textContent = '登录';
    }
  }

  async function doLogout() {
    await CQAPI.logout();
    CQAPI.setToken('');
    hidePending();
    showLogin();
  }

  /* ---------- 初始化 ---------- */

  /* ---------- 视图片段 ---------- */

  const VIEW_FILES = ['dashboard', 'band', 'wifi', 'sms', 'traffic', 'speed', 'system', 'at'];

  async function loadViews() {
    const host = $('views-host');
    if (!host) return;
    try {
      const parts = await Promise.all(VIEW_FILES.map(function (name) {
        return fetch('views/' + name + '.html', { cache: 'no-store' })
          .then(function (r) {
            if (!r.ok) throw new Error(name + ' 加载失败（HTTP ' + r.status + '）');
            return r.text();
          });
      }));
      host.innerHTML = parts.join('\n');
    } catch (e) {
      host.innerHTML = '<div class="alert alert-danger">页面模块加载失败：' +
        ((e && e.message) || '未知错误') + '，请刷新重试。</div>';
      throw e;
    }
  }

  async function init() {
    await loadViews();
    initTheme();
    bindDrawer();
    bindNav();
    bindAT();
    $('login-form').addEventListener('submit', doLogin);
    $('logout-btn').addEventListener('click', doLogout);
    $('refresh-btn').addEventListener('click', loadStatus);

    $('rat-lte').addEventListener('click', function () { changeRat('lte'); });
    $('rat-nr').addEventListener('click', function () { changeRat('nr'); });
    $('rat-both').addEventListener('click', function () { changeRat('both'); });
    $('cell-unlock2').addEventListener('click', unlockCell);
    $('quick-reboot').addEventListener('click', async function () {
      const ok = await confirmDialog('重启设备', '设备将断开网络并重启，约 30–60 秒后恢复。确定继续？', '重启');
      if (!ok) return;
      try {
        await CQAPI.reboot();
        toast('设备正在重启', 'dark');
      } catch (e) {
        toast((e && e.message) || '重启命令失败', 'danger');
      }
    });
    $('keep-btn').addEventListener('click', keepConfig);
    $('revert-btn').addEventListener('click', revertConfig);

    $('bands-refresh').addEventListener('click', loadBands);
    $('band-apply').addEventListener('click', applyBandLock);
    $('band-restore').addEventListener('click', restoreBands);
    $('wifi-2g-save').addEventListener('click', function () { saveWifi('2g'); });
    $('wifi-5g-save').addEventListener('click', function () { saveWifi('5g'); });

    $('sms-send').addEventListener('click', sendSms);
    $('sms-refresh').addEventListener('click', loadSms);
    $('traffic-save').addEventListener('click', saveTraffic);
    $('traffic-reset').addEventListener('click', resetTraffic);
    $('qos-refresh').addEventListener('click', loadQos);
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
      const rd = ev.target.closest('[data-sms-read]');
      const del = ev.target.closest('[data-sms-del]');
      if (rd) {
        try {
          for (const id of parseSmsIds(rd.getAttribute('data-sms-read'))) await CQAPI.smsRead(id);
          loadSms();
        } catch (e) { toast((e && e.message) || '操作失败', 'danger'); }
      } else if (del) {
        const ids = parseSmsIds(del.getAttribute('data-sms-del'));
        if (!ids.length) return;
        const ok = await confirmDialog('删除短信', '删除后不可恢复，确定删除这条短信？', '删除');
        if (!ok) return;
        try {
          for (const id of ids) await CQAPI.smsDelete(id);
          loadSms(); toast('已删除', 'dark');
        }
        catch (e) { toast((e && e.message) || '删除失败', 'danger'); }
      }
    });

    $('speed-mode').addEventListener('change', function () {
      $('speed-iperf').classList.toggle('d-none', this.value !== 'iperf');
      $('speed-http').classList.toggle('d-none', this.value !== 'http');
    });
    $('speed-server').addEventListener('change', function () {
      $('speed-custom').classList.toggle('d-none', this.value !== '__custom__');
    });
    $('speed-start').addEventListener('click', startSpeed);
    $('speed-latency').addEventListener('click', testLatency);

    $('sys-log-refresh').addEventListener('click', loadLogs);
    $('sys-audit-refresh').addEventListener('click', loadAudit);
    $('sys-audit-prev').addEventListener('click', function () { auditPage--; renderAudit(); });
    $('sys-audit-next').addEventListener('click', function () { auditPage++; renderAudit(); });
    let imeiModal = null;
    $('sys-imei-edit').addEventListener('click', function () {
      $('imei-input').value = ($('sys-imei').textContent || '').replace(/\D/g, '');
      if (!imeiModal) imeiModal = new bootstrap.Modal($('imei-modal'));
      imeiModal.show();
    });
    $('imei-save').addEventListener('click', async function () {
      const imei = ($('imei-input').value || '').replace(/\s/g, '');
      if (!/^\d{15}$/.test(imei)) {
        toast('IMEI 必须是 15 位数字', 'danger');
        return;
      }
      if (imeiModal) imeiModal.hide();
      const ok = await confirmDialog('确认修改 IMEI',
        '将写入 IMEI ' + imei + '，重启设备后生效。确定继续？', '写入');
      if (!ok) {
        if (imeiModal) imeiModal.show();
        return;
      }
      try {
        const r = await CQAPI.imeiSet(imei);
        $('sys-imei').textContent = r.imei || imei;
        toast('IMEI 已写入，重启后生效', 'success');
      } catch (e) {
        toast((e && e.message) || 'IMEI 写入失败', 'danger');
      }
    });

    $('sys-reboot').addEventListener('click', async function () {
      const ok = await confirmDialog('重启设备', '设备将断开网络并重启，约 30–60 秒后恢复。确定继续？', '重启');
      if (!ok) return;
      try {
        await CQAPI.reboot();
        toast('设备正在重启', 'dark');
        $('sys-log').textContent = '设备正在重启，请稍后刷新页面…';
      } catch (e) {
        toast((e && e.message) || '重启命令失败', 'danger');
      }
    });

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

    document.addEventListener('visibilitychange', function () {
      if (!document.hidden) loadStatus();
    });

    const hash = (location.hash || '').replace(/^#\/?/, '');
    if (hash === 'cell') {
      setView('band');
    } else if (hash === 'band' || hash === 'wifi' || hash === 'sms' ||
        hash === 'traffic' || hash === 'speed' || hash === 'system' || hash === 'at') setView(hash);

    try {
      await CQAPI.whoami();
      showApp();
    } catch (e) {
      showLogin();
    }
  }

  document.addEventListener('DOMContentLoaded', init);
})();
