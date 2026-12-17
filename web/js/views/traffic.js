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
      $('traffic-status').className = 'ms-auto text-end small text-secondary' + (r.over ? ' text-danger' : '');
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

  function escHtml(s) {
    return String(s === undefined || s === null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function fmtMbps(v) {
    if (v === undefined || v === null) return '-';
    return (Number(v) / 1e6).toFixed(1);
  }

  /* ---------- 曲线图 ---------- */

  function niceMax(v) {
    if (!(v > 0)) return 1;
    const exp = Math.pow(10, Math.floor(Math.log10(v)));
    const n = v / exp;
    const m = n <= 1 ? 1 : (n <= 2 ? 2 : (n <= 5 ? 5 : 10));
    return m * exp;
  }

  function renderChart(el, series, opts) {
    if (!el) return;
    el.__series = series;
    el.__opts = opts = opts || {};
    // 按容器实际宽度出图，避免固定宽在宽屏下被等比缩放/留白
    const w = Math.max(200, Math.round(el.clientWidth || el.getBoundingClientRect().width || 320));
    const h = 110;
    const hasRight = series.some(function (s) { return s.axis === 'right'; });
    const padL = 40, padR = hasRight ? 38 : 8, padT = 22, padB = 18;
    const plotW = Math.max(10, w - padL - padR);
    const plotH = Math.max(10, h - padT - padB);

    // 每条线各自的纵轴上限（下行/上行量级差很大，分轴才能都看清）
    let n = 1;
    series.forEach(function (s) {
      let m = 0;
      s.values.forEach(function (v) { if (v > m) m = v; });
      if (s.values.length > n) n = s.values.length;
      if (!s.max) s.max = niceMax(m || 1);
    });
    const rightS = series.filter(function (s) { return s.axis === 'right'; });
    const leftS = series.filter(function (s) { return s.axis !== 'right'; });
    const leftMax = (leftS[0] && leftS[0].max) || (rightS[0] && rightS[0].max) || 1;
    const rightMax = rightS[0] ? rightS[0].max : 0;

    // 有真实时间轴就按秒映射，否则按点序号
    const totalSec = Number(opts.totalSec) || 0;
    const span = Math.max(1, opts.maxPoints || n);
    const stepX = plotW / (span - 1 > 0 ? span - 1 : 1);
    const fx = function (i) { return padL + i * stepX; };
    const fy = function (s, v) { return padT + plotH - (Math.min(v, s.max) / s.max) * plotH; };

    const parts = [];
    // Y 轴刻度与横向网格（左轴默认色，右轴绿色）
    [0, 0.5, 1].forEach(function (f) {
      const y = padT + plotH * (1 - f);
      parts.push('<line x1="' + padL + '" y1="' + y.toFixed(1) + '" x2="' + (w - padR) +
        '" y2="' + y.toFixed(1) + '" stroke="var(--cq-border)" stroke-width="1"' +
        (f === 0 ? '' : ' stroke-dasharray="3 3"') + '/>');
      parts.push('<text x="' + (padL - 5) + '" y="' + (y + 3).toFixed(1) +
        '" font-size="9" text-anchor="end" fill="var(--cq-text-3)">' + (leftMax * f).toFixed(1) + '</text>');
      if (hasRight) {
        parts.push('<text x="' + (w - padR + 5) + '" y="' + (y + 3).toFixed(1) +
          '" font-size="9" text-anchor="start" fill="var(--cq-success)">' + (rightMax * f).toFixed(1) + '</text>');
      }
    });
    // 单位固定在左上角，与刻度标签分开（padT 留出空间）
    parts.push('<text x="2" y="10" font-size="9" fill="var(--cq-text-3)">Mbps</text>');
    // 相位分界（上下行串行测时标出交界）
    if (opts.marker && totalSec) {
      const mx = padL + plotW * Math.min(1, Math.max(0, opts.marker.sec / totalSec));
      parts.push('<line x1="' + mx.toFixed(1) + '" y1="' + padT + '" x2="' + mx.toFixed(1) +
        '" y2="' + (padT + plotH) + '" stroke="var(--cq-border-strong)" stroke-width="1" stroke-dasharray="4 3"/>');
      if (opts.marker.label) {
        parts.push('<text x="' + (mx + 4).toFixed(1) + '" y="' + (padT + 9) +
          '" font-size="9" fill="var(--cq-text-3)">' + opts.marker.label + '</text>');
      }
    }
    // X 轴刻度
    const axisSec = Math.max(1, totalSec || (span - 1));
    const xUnit = opts.xUnit === undefined ? 's' : opts.xUnit;
    [0, 0.5, 1].forEach(function (f) {
      const sec = Math.round(axisSec * f);
      const x = padL + plotW * f;
      parts.push('<text x="' + x.toFixed(1) + '" y="' + (h - 4) +
        '" font-size="9" text-anchor="' + (f === 0 ? 'start' : (f === 1 ? 'end' : 'middle')) +
        '" fill="var(--cq-text-3)">' + sec + xUnit + '</text>');
    });

    series.forEach(function (s) {
      const px = function (i) {
        if (totalSec && s.times && s.times[i] !== undefined) {
          return padL + plotW * Math.min(1, Math.max(0, s.times[i] / totalSec));
        }
        return fx(i);
      };
      const pts = s.values.map(function (v, i) {
        return px(i).toFixed(1) + ',' + fy(s, v).toFixed(1);
      });
      if (pts.length > 1) {
        parts.push('<polyline fill="none" stroke="' + s.color +
          '" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" points="' +
          pts.join(' ') + '"/>');
      }
      if (pts.length) {
        const last = pts[pts.length - 1].split(',');
        parts.push('<circle cx="' + last[0] + '" cy="' + last[1] + '" r="2.5" fill="' + s.color + '"/>');
      }
    });
    el.innerHTML = '<svg viewBox="0 0 ' + w + ' ' + h + '" width="100%" height="' + h + '">' +
      parts.join('') + '</svg>';
  }

  let rtSeries = [];
  let rtSpan = 0;

  function resetRealtime(spanSec) {
    rtSeries = [];
    rtSpan = Math.max(2, Math.round(spanSec || rtSpan || 10) + 1);
    const el = $('speed-chart');
    if (el) el.innerHTML = '<div class="text-secondary small text-center py-3">开始测速后显示实时速率曲线</div>';
  }

  // 用后端 200ms 采样点（WAN 累计字节）算瞬时速率；X 轴按总时长固定
  async function loadSpeedSamples(s, live) {
    let r;
    try { r = await CQAPI.speedSamples(); } catch (e) { return; }
    if (!r || !r.samples || r.samples.length < 2) return;
    const started = Number(r.started) || Number(s.started) || 0;
    const dur = Number(s.duration) || 10;
    const phases = Number(s.phases) || 1;
    const totalSec = dur * phases;
    const downVals = [], downTimes = [], upVals = [], upTimes = [];
    let lastDown = null, lastUp = null;
    for (let i = 1; i < r.samples.length; i++) {
      const a = r.samples[i - 1], b = r.samples[i];
      const dt = b.t - a.t;
      if (!(dt > 0)) continue;
      const rel = a.t - started;
      const useUp = (s.direction === 'both') ? (rel >= dur) : (s.direction === 'up');
      const bytes = useUp ? (b.tx - a.tx) : (b.rx - a.rx);
      const mbps = bytes > 0 ? bytes * 8 / dt / 1e6 : 0;
      if (useUp) { upVals.push(mbps); upTimes.push(rel); lastUp = mbps; }
      else { downVals.push(mbps); downTimes.push(rel); lastDown = mbps; }
    }
    if (!downVals.length && !upVals.length) return;
    const series = [];
    if (downVals.length) {
      series.push({ color: 'var(--cq-accent)', values: downVals, times: downTimes });
    }
    if (upVals.length) {
      series.push({ color: 'var(--cq-success)', values: upVals, times: upTimes, axis: 'right' });
    }
    rtSeries = series;
    renderChart($('speed-chart'), series, {
      totalSec: totalSec,
      marker: (s.direction === 'both' && upVals.length) ? { sec: dur, label: '下行 | 上行' } : null
    });
    if (live) {
      if (lastDown !== null) $('speed-down').textContent = lastDown.toFixed(1);
      if (lastUp !== null) $('speed-up').textContent = lastUp.toFixed(1);
    }
  }

  async function loadSpeedHistory() {
    const tbody = $('speed-hist');
    try {
      const r = await CQAPI.speedHistory();
      const list = (r.entries || []).slice(0, 5);
      if (!list.length) {
        tbody.innerHTML = '<tr><td colspan="5" class="text-center text-secondary py-4">暂无测速记录</td></tr>';
        return;
      }
      tbody.innerHTML = list.map(function (e) {
        const d = new Date(Number(e.ts) * 1000);
        const time = isNaN(d.getTime()) ? '-' : d.toLocaleString('zh-CN', { hour12: false });
        const mode = e.mode === 'iperf' ? 'iperf3' : 'HTTP';
        const down = e.download ? fmtMbps(e.download) : '-';
        const up = e.upload ? fmtMbps(e.upload) : '-';
        const lat = e.latency ? Number(e.latency).toFixed(1) + ' ms' : '-';
        return '<tr><td class="text-nowrap">' + escHtml(time) + '</td><td>' + mode +
          '</td><td>' + down + '</td><td>' + up + '</td><td>' + lat + '</td></tr>';
      }).join('');
    } catch (e) {
      tbody.innerHTML = '<tr><td colspan="5" class="text-center text-danger py-4">' +
        escHtml((e && e.message) || '读取测速历史失败') + '</td></tr>';
    }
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
    $('speed-down-peak').textContent = '峰值 ' + (s.download_peak ? fmtMbps(s.download_peak) : '-');
    $('speed-up-peak').textContent = '峰值 ' + (s.upload_peak ? fmtMbps(s.upload_peak) : '-');

    let meta = '';
    const dirLabel = s.direction === 'up' ? '上行'
      : (s.direction === 'both' ? '上下行（先下后上）' : '下行');
    if (s.host) meta = (s.mode === 'http' ? 'HTTP · ' : 'iperf3 · ') + s.host +
      (s.mode === 'http' ? '' : ':' + (s.port || 5201)) +
      ' · ' + dirLabel + ' · ' + (s.duration || '-') + ' 秒';
    if (s.mode === 'http' && s.streams) meta += ' · ' + s.streams + ' 流';
    if (s.error) meta += (meta ? ' · ' : '') + s.error;
    $('speed-meta').textContent = meta || '尚未测速';
  }

  function scheduleSpeedPoll() {
    if (speedTimer) clearTimeout(speedTimer);
    speedTimer = setTimeout(function () {
      if (CQ.state.getView() === 'traffic') loadSpeed();
    }, 1000);
  }

  let speedWasRunning = false;

  async function loadSpeed() {
    try {
      const s = await CQAPI.speedStatus();
      renderSpeed(s);
      if (s.running) await loadSpeedSamples(s, true);
      // 空闲时展示最近一次测速的曲线
      else if (!rtSeries.length) await loadSpeedSamples(s, false);
      if (speedWasRunning && !s.running) loadSpeedHistory();
      speedWasRunning = !!s.running;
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
    const dir = $('speed-direction').value;
    const dur = Number($('speed-duration').value) || 10;
    try {
      await CQAPI.speedStart({
        mode: mode, host: host, port: port, node: node,
        direction: dir,
        duration: dur,
        streams: Number($('speed-streams').value) || 4
      });
      toast('测速已开始', 'info');
      resetRealtime(dur * (dir === 'both' ? 2 : 1));
      speedWasRunning = true;
      renderSpeed({ running: true, mode: mode, host: host || 'speed.cloudflare.com', port: port,
        direction: dir, duration: dur });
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
      loadSpeedHistory();
    } catch (e) {
      $('speed-latency-result').textContent = (e && e.message) || '延迟测试失败';
    } finally {
      btn.disabled = false;
    }
  }

  function redrawCharts() {
    const el = $('speed-chart');
    if (el && el.__series) renderChart(el, el.__series, el.__opts);
  }

  function bind() {
    window.addEventListener('resize', redrawCharts);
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
    loadSpeed();
    loadSpeedHistory();
    setTimeout(redrawCharts, 0);
    setTimeout(redrawCharts, 150);
    const sc = $('speed-chart');
    if (sc && !sc.innerHTML.trim()) resetRealtime();
    if ((location.hash || '').indexOf('speed') >= 0) {
      const el = $('speed-anchor');
      if (el && el.scrollIntoView) el.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
  }

  CQ.register('traffic', { init: bind, show: show });

})();
