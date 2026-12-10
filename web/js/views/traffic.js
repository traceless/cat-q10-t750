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


  function bind() {
    $('traffic-save').addEventListener('click', saveTraffic);
    $('traffic-reset').addEventListener('click', resetTraffic);
  }

  CQ.register('traffic', { init: bind, show: loadTraffic });

})();
