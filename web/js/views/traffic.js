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

  /* ---------- 分段切换 ---------- */

  let trafficTab = 'usage';

  function setTab(name) {
    trafficTab = name;
    document.querySelectorAll('[data-traffic-tab]').forEach(function (a) {
      a.classList.toggle('active', a.getAttribute('data-traffic-tab') === name);
    });
    document.querySelectorAll('[data-traffic-pane]').forEach(function (p) {
      p.classList.toggle('d-none', p.getAttribute('data-traffic-pane') !== name);
    });
    if (name === 'speed') loadSpeed();
  }

  /* ---------- 流量 ---------- */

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
    const ok = await confirmDialog('重置流量统计', '累计值将归零，套餐周期从当前时间重新计算。确定继续？', '重置');
    if (!ok) return;
    try {
      await CQAPI.trafficReset();
      toast('流量统计已重置', 'success');
      loadTraffic();
    } catch (e) {
      toast((e && e.message) || '重置失败', 'danger');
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
    if (s.mode === 'http' && s.streams) meta += ' · ' + s.streams + ' 流';
    if (s.error) meta += (meta ? ' · ' : '') + s.error;
    $('speed-meta').textContent = meta || '尚未测速';
  }

  function scheduleSpeedPoll() {
    if (speedTimer) clearTimeout(speedTimer);
    speedTimer = setTimeout(function () {
      if (CQ.state.getView() === 'traffic') loadSpeed();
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
        duration: Number($('speed-duration').value) || 5,
        streams: Number($('speed-streams').value) || 4
      });
      toast('测速已开始', 'info');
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

  function bind() {
    document.querySelectorAll('[data-traffic-tab]').forEach(function (a) {
      a.addEventListener('click', function (ev) {
        ev.preventDefault();
        setTab(a.getAttribute('data-traffic-tab'));
      });
    });

    $('traffic-save').addEventListener('click', saveTraffic);
    $('traffic-reset').addEventListener('click', resetTraffic);

    $('speed-mode').addEventListener('change', function () {
      $('speed-iperf').classList.toggle('d-none', this.value !== 'iperf');
      $('speed-http').classList.toggle('d-none', this.value !== 'http');
      $('speed-streams-box').classList.toggle('d-none', this.value !== 'http');
    });
    $('speed-server').addEventListener('change', function () {
      $('speed-custom').classList.toggle('d-none', this.value !== '__custom__');
    });
    $('speed-start').addEventListener('click', startSpeed);
    $('speed-latency').addEventListener('click', testLatency);
  }

  function show() {
    loadTraffic();
    if ((location.hash || '').indexOf('speed') >= 0) setTab('speed');
    else if (trafficTab === 'speed') loadSpeed();
  }

  CQ.register('traffic', { init: bind, show: show });

})();
