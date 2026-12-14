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

  const pending = { id: null, deadline: 0, timer: null, label: '' };

  const RAT_TEXT = { NR5G: '5G NR', LTE: '4G LTE', UMTS: '3G UMTS', GSM: '2G GSM' };
  const RAT_MODE = { lte: '仅 4G', nr: '仅 5G', both: '4G + 5G' };
  const RAT_SHORT = { NR5G: '5G', LTE: '4G', UMTS: '3G', GSM: '2G' };
  const viewModules = {};

  function toast(msg, type) {
    const box = $('toast-box');
    if (!box || !window.bootstrap) return;
    const el = document.createElement('div');
    const bg = type || 'dark';
    const light = bg === 'warning' || bg === 'light';
    const color = bg === 'info' ? 'cq-toast-brand' : 'bg-' + bg;
    el.className = 'toast align-items-center border-0 ' + color + (light ? ' text-dark' : ' text-white');
    el.setAttribute('role', 'alert');
    el.innerHTML = '<div class="d-flex"><div class="toast-body"></div>' +
      '<button type="button" class="btn-close ' + (light ? '' : 'btn-close-white') +
      ' me-2 m-auto" data-bs-dismiss="toast"></button></div>';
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
    }, 5000);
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

  // 实时速率：最小单位用 KB，避免出现 700 B/s 这类读数
  function fmtRate(n) {
    const kb = Math.max(0, Number(n) || 0) / 1024;
    if (kb < 1024) return (kb < 10 ? kb.toFixed(1) : Math.round(kb)) + ' KB/s';
    const mb = kb / 1024;
    return (mb < 10 ? mb.toFixed(2) : mb.toFixed(1)) + ' MB/s';
  }

  function fmtGB(bytes) {
    const n = Number(bytes) || 0;
    if (n >= 1024 * 1024 * 1024) return (n / 1024 / 1024 / 1024).toFixed(2) + ' GB';
    if (n >= 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
    return Math.round(n / 1024) + ' KB';
  }

  // 客户端流量按 br-lan 全部端口汇总：USB(rndis0)、WiFi(muap0/uap0)、有线(eth0)。
  // ccmni/wwan_stats 由 modem 周期性汇总，窗口内经常没变化，只作兜底。
  let lastLanTs = 0;

  function pickDelta(cur, prev, rcur, rprev, now) {
    const d = Math.max(0, cur - prev);
    const rd = Math.max(0, rcur - rprev);
    if (rd > 0) {
      lastLanTs = now;
      return rd;
    }
    // ccmni 会在转发结束后补报累计字节，这段时间内不采信它的跳变
    if (now - lastLanTs < 6000) return 0;
    return d;
  }

  function updateRates(net) {
    const tx = Number(net.tx);
    const rx = Number(net.rx);
    if (!isFinite(tx) || !isFinite(rx)) return;
    const ld = isFinite(Number(net.lan_down)) ? Number(net.lan_down) : 0;
    const lu = isFinite(Number(net.lan_up)) ? Number(net.lan_up) : 0;
    const ts = isFinite(Number(net.ts)) && Number(net.ts) > 0 ? Number(net.ts) : Date.now();
    if (lastNetSample) {
      const dt = (ts - lastNetSample.ts) / 1000;
      if (dt >= 1) {
        const down = pickDelta(rx, lastNetSample.rx, ld, lastNetSample.ld, ts) / dt;
        const up = pickDelta(tx, lastNetSample.tx, lu, lastNetSample.lu, ts) / dt;
        $('rate-down').textContent = fmtRate(down);
        $('rate-up').textContent = fmtRate(up);
      }
    } else {
      // 首次只有基准值：1.2 秒后强制重建一次（跳过服务端 3 秒缓存），尽快显示速率
      setTimeout(function () {
        if (!document.hidden) loadStatus(true);
      }, 1200);
    }
    lastNetSample = { ts: ts, tx: tx, rx: rx, ld: ld, lu: lu };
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

  function caSummary(ca) {
    const list = (ca && ca.list) || [];
    if (!list.length) return '单载波';
    const names = list.map(function (c) {
      return c.band ? ((c.rat === 'LTE' ? 'B' : 'n') + c.band) : null;
    });
    const known = names.every(Boolean);
    const bw = list.reduce(function (s, c) { return s + (Number(c.bw) || 0); }, 0);
    if (list.length === 1) return '单载波' + (known && bw ? ' · ' + names[0] + ' ' + bw + ' MHz' : '');
    const scc = list.slice(1).map(function (c) {
      return c.role + (c.rsrp ? ' ' + c.rsrp + ' dBm' : '');
    }).join(' · ');
    return '载波聚合 · ' + list.length + 'CC' + (scc ? ' · ' + scc : '');
  }

  // 签约速率（AMBR）单位是 kbps，展示成 Mbps 以免被当成流量
  function fmtAmbr(kbps) {
    const n = Number(kbps) || 0;
    if (n <= 0) return null;
    return n >= 1000000 ? (n / 1000000).toFixed(2) + ' Gbps' : Math.round(n / 1000) + ' Mbps';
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
      cell.band ? ('n' + cell.band) : ''
    ].filter(Boolean).join(' · ');

    const qos = d.qos || {};
    const ambrDl = fmtAmbr(qos.dl_kbps);
    const ambrUl = fmtAmbr(qos.ul_kbps);
    const ambrDlEl = $('ambr-down');
    const ambrUlEl = $('ambr-up');
    // stale：切制式/锁频后 modem 不再返回签约速率，显示最后一次成功值并标记感叹号
    const AMBR_STALE_TIP = '最近一次成功读取的值';
    const paintAmbr = (el, text) => {
      if (!el) return;
      el.textContent = text || '';
      el.title = qos.stale ? AMBR_STALE_TIP : '';
      if (text && qos.stale) {
        const warn = document.createElement('i');
        warn.className = 'ti ti-alert-circle';
        warn.title = AMBR_STALE_TIP;
        el.appendChild(warn);
      }
    };
    paintAmbr(ambrDlEl, ambrDl);
    paintAmbr(ambrUlEl, ambrUl);

    const ratMode = d.lock && d.lock.rat;
    $('rat-current').textContent = '（' + (RAT_SHORT[rat] || '未知') + '）';
    const caEl = $('ca-status');
    if (caEl) caEl.textContent = caSummary(d.ca);
    const caList = (d.ca && d.ca.list) || [];
    const heroCa = $('hero-ca');
    if (heroCa) {
      if (caList.length > 1) {
        heroCa.textContent = caList.length + 'CC 聚合';
        heroCa.classList.remove('d-none');
      } else {
        heroCa.textContent = '';
        heroCa.classList.add('d-none');
      }
    }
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
    const loadEl = $('load-val');
    if (loadEl) loadEl.textContent = '负载 ' + (d.load || '-');
    $('dash-temp').textContent = (temp.soc !== undefined) ? temp.soc : '-';
    $('dash-batt').textContent = (bat.capacity !== undefined) ? bat.capacity : '-';
    $('dash-batt-state').textContent = bat.status || '-';

    // 资源占用：CPU 使用率 + 内存占用
    const mem = d.mem || {};
    const memUsed = Math.max(0, (mem.total || 0) - (mem.available || 0));
    const memPct = mem.total ? Math.round(memUsed / mem.total * 100) : 0;
    $('cpu-val').textContent = isFinite(Number(d.cpu)) ? d.cpu + '%' : '-';
    $('cpu-bar').style.width = (isFinite(Number(d.cpu)) ? d.cpu : 0) + '%';
    $('mem-val').textContent = Math.round(memUsed / 1024) + ' / ' + Math.round((mem.total || 0) / 1024) +
      ' MB (' + memPct + '%)';
    $('mem-bar').style.width = memPct + '%';
    $('mem-bar').className = 'progress-bar ' + (memPct > 85 ? 'bg-red' : memPct > 65 ? 'bg-yellow' : 'bg-green');
    $('dash-ipv4').textContent = net.ipv4 || '-';
    updateRates(net);

    $('side-kernel').textContent = dev.kernel || '-';

    lastCells = d.cells || [];
    if (currentView === 'band' && viewModules.band && viewModules.band.renderCells) {
      viewModules.band.renderCells(lastCells);
    }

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
    if (currentView !== name && viewModules[currentView] && viewModules[currentView].hide) {
      viewModules[currentView].hide();
    }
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
    const mod = viewModules[name];
    if (mod && mod.show) mod.show();
  }

  function viewNameFromHash() {
    const h = (location.hash || '').replace(/^#\/?/, '');
    if (h === '' || h === 'dashboard') return 'dashboard';
    if (h === 'cell') return 'band';
    if (h === 'band' || h === 'wifi' || h === 'sms' ||
        h === 'traffic' || h === 'speed' || h === 'system' || h === 'at') return h;
    return null;
  }

  function bindNav() {
    document.querySelectorAll('[data-nav]').forEach(function (a) {
      a.addEventListener('click', function (ev) {
        const name = a.getAttribute('data-nav');
        if (name === 'dashboard' || name === 'band' || name === 'cell' || name === 'wifi' ||
            name === 'sms' || name === 'traffic' || name === 'speed' || name === 'system' || name === 'at') {
          ev.preventDefault();
          location.hash = '#/' + (name === 'dashboard' ? '' : name);
          return;
        }
        ev.preventDefault();
        toast('该模块将在后续里程碑开放', 'info');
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
      toast('已下发「' + label + '」，等待网络重新注册', 'info');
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


  /* ---------- 数据 ---------- */

  async function loadStatus(force) {
    if (inFlight) return;
    inFlight = true;
    try {
      const d = await CQAPI.status({ fresh: force === true });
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
      if (currentView !== 'dashboard' && viewModules[currentView] && viewModules[currentView].show) {
        viewModules[currentView].show();
      }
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

  window.CQ = {
    $: $,
    api: CQAPI,
    toast: toast,
    confirm: confirmDialog,
    error: showError,
    login: showLogin,
    loadStatus: loadStatus,
    fmtBytes: fmtBytes,
    fmtUptime: fmtUptime,
    fmtGB: fmtGB,
    setPending: function (id, label, secs) {
      pending.id = id;
      pending.deadline = Date.now() + (secs || 90) * 1000;
      showPending(label);
    },
    clearPending: hidePending,
    register: function (name, mod) { viewModules[name] = mod; },
    state: {
      getView: function () { return currentView; },
      get lastStatus() { return lastStatus; },
      get lastCells() { return lastCells; }
    }
  };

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

    Object.keys(viewModules).forEach(function (k) {
      if (viewModules[k].init) viewModules[k].init();
    });

    $('login-form').addEventListener('submit', doLogin);
    $('logout-btn').addEventListener('click', doLogout);
    $('refresh-btn').addEventListener('click', loadStatus);
    $('rat-both').addEventListener('click', function () { changeRat('both'); });
    $('rat-nr').addEventListener('click', function () { changeRat('nr'); });
    $('rat-lte').addEventListener('click', function () { changeRat('lte'); });
    $('quick-reboot').addEventListener('click', async function () {
      const ok = await confirmDialog('重启设备', '设备将断开网络并重启，约 30–60 秒后恢复。确定继续？', '重启');
      if (!ok) return;
      try {
        await CQAPI.reboot();
        toast('设备正在重启', 'info');
      } catch (e) {
        toast((e && e.message) || '重启命令失败', 'danger');
      }
    });
    $('keep-btn').addEventListener('click', keepConfig);
    $('revert-btn').addEventListener('click', revertConfig);

    document.addEventListener('visibilitychange', function () {
      if (!document.hidden) loadStatus();
    });

    window.addEventListener('hashchange', function () {
      const name = viewNameFromHash();
      if (name) setView(name);
    });

    setView(viewNameFromHash() || 'dashboard');

    try {
      await CQAPI.whoami();
      showApp();
    } catch (e) {
      showLogin();
    }
  }

  document.addEventListener('DOMContentLoaded', init);
})();
