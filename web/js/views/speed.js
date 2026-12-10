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
      if (CQ.state.getView() === 'speed') loadSpeed();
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

  CQ.register('speed', { init: bind, show: loadSpeed });

})();
