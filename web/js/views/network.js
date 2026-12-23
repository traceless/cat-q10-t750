(function () {
  'use strict';

  const CQ = window.CQ;
  const $ = CQ.$;
  const CQAPI = CQ.api;
  const toast = CQ.toast;
  const confirmDialog = CQ.confirm;
  const showLogin = CQ.login;

  /* ---------- 局域网 ---------- */

  const LAN_DEFAULT = {
    ipaddr: '192.168.1.1',
    netmask: '255.255.255.0',
    pool_start: '192.168.1.100',
    pool_end: '192.168.1.200',
    leasetime: '12h'
  };

  function lanDhcpToggle() {
    const on = $('lan-dhcp').checked;
    ['lan-pool-start', 'lan-pool-end', 'lan-lease'].forEach(function (id) {
      $(id).disabled = !on;
    });
  }

  function fillLan(d) {
    $('lan-ip').value = d.ipaddr || '';
    $('lan-mask').value = d.netmask || '255.255.255.0';
    $('lan-dhcp').checked = !!d.dhcp;
    $('lan-pool-start').value = d.pool_start || '';
    $('lan-pool-end').value = d.pool_end || '';
    $('lan-lease').value = d.leasetime || '12h';
    lanDhcpToggle();
  }

  async function loadLan() {
    try {
      fillLan(await CQAPI.lan());
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      toast((e && e.message) || '读取局域网配置失败', 'danger');
    }
  }

  async function saveLan() {
    const ip = $('lan-ip').value.trim();
    const mask = $('lan-mask').value;
    const dhcp = $('lan-dhcp').checked;
    const start = $('lan-pool-start').value.trim();
    const end = $('lan-pool-end').value.trim();
    const lease = $('lan-lease').value;
    const ipRe = /^\d{1,3}(\.\d{1,3}){3}$/;

    if (!ipRe.test(ip)) { toast('IP 地址格式不正确', 'warning'); return; }
    if (dhcp && (!ipRe.test(start) || !ipRe.test(end))) {
      toast('DHCP 地址池格式不正确', 'warning');
      return;
    }

    const desc = '将把 LAN 地址改为 ' + ip + '（' + mask + '）' +
      (dhcp ? '，DHCP 池 ' + start + ' - ' + end : '，并关闭 DHCP') +
      '。当前连接会断开，需要重新连接到新网段。确定继续？';
    const ok = await confirmDialog('应用局域网设置', desc, '保存并应用');
    if (!ok) return;

    try {
      const r = await CQAPI.lanSet({
        ipaddr: ip, netmask: mask, dhcp: dhcp,
        pool_start: start, pool_end: end, leasetime: lease
      });
      $('lan-status').classList.remove('d-none');
      if (r.changed) {
        $('lan-status').className = 'alert alert-warning mt-3';
        $('lan-status').textContent = '地址将在 ' + r.delay + ' 秒后变为 ' + r.new_ip +
          '，请将本机重新连接到新网段后访问 http://' + r.new_ip + '/app/ 。';
        toast('LAN 地址已改为 ' + r.new_ip + '，' + r.delay + ' 秒后生效', 'warning');
      } else {
        $('lan-status').className = 'alert alert-success mt-3';
        $('lan-status').textContent = '局域网设置已保存并生效。';
        toast('局域网设置已保存', 'success');
      }
    } catch (e) {
      toast((e && e.message) || '保存失败', 'danger');
    }
  }

  function resetLan() {
    fillLan(Object.assign({ dhcp: true }, LAN_DEFAULT));
  }

  /* ---------- IPv6 公网访问 ---------- */

  async function loadV6fw() {
    try {
      const d = await CQAPI.ipv6fw();
      $('v6fw-forward').checked = !!d.forward;
      $('v6fw-wan').textContent = d.wan_ipv6 || '未获取到公网 IPv6';
      const st = $('v6fw-state');
      st.className = 'badge ' + (d.forward ? 'bg-green-lt' : 'bg-secondary-lt');
      st.textContent = d.forward ? '已开放' : '已关闭';
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      toast((e && e.message) || '读取 IPv6 访问状态失败', 'danger');
    }
  }

  async function toggleV6fw() {
    const on = $('v6fw-forward').checked;
    if (on) {
      const ok = await confirmDialog('开放 IPv6 入站',
        '开启后公网可通过 IPv6 访问局域网内所有设备的所有端口，存在暴露风险。确定开启？', '开启');
      if (!ok) { $('v6fw-forward').checked = false; return; }
    }
    try {
      const r = await CQAPI.ipv6fwSet({ forward: on });
      $('v6fw-status').classList.remove('d-none');
      $('v6fw-status').className = 'alert alert-' + (r.forward ? 'warning' : 'success') + ' mt-3';
      $('v6fw-status').textContent = r.forward
        ? '已开放 IPv6 入站转发，公网可直接访问局域网设备。'
        : '已关闭 IPv6 入站转发，公网访问被拦截。';
      toast(r.forward ? '已开放 IPv6 入站转发' : '已关闭 IPv6 入站转发', 'success');
      loadV6fw();
    } catch (e) {
      $('v6fw-forward').checked = !on;
      toast((e && e.message) || '设置失败', 'danger');
    }
  }

  /* ---------- WAN IPv6 ---------- */

  let v6Poll = null;

  function fmtAgo(ts) {
    if (!ts) return '从未';
    const d = Math.max(0, Math.floor(Date.now() / 1000) - ts);
    if (d < 60) return d + ' 秒前';
    if (d < 3600) return Math.floor(d / 60) + ' 分钟前';
    return Math.floor(d / 3600) + ' 小时前';
  }

  function fillV6(d) {
    const ok = !!d.wan_ok;
    const st = $('v6-state');
    st.className = 'badge ' + (ok ? 'bg-green-lt' : 'bg-danger-lt');
    st.textContent = ok ? '正常' : '缺失';
    $('v6-dev').textContent = d.wan_dev || '-';
    $('v6-addr').textContent = d.wan_addr || '未获取到公网 IPv6';
    $('v6-lan').textContent = d.lan_prefix || '未分配到公网前缀';
    const g = d.guard || {};
    const guardOn = g.enabled !== false;
    $('v6-guard-enable').checked = guardOn;
    $('v6-guard').textContent = guardOn ? (g.running ? '运行中' : '未运行') : '已关闭';
    $('v6-count').textContent = (g.redials_1h || 0) + ' 次';
    $('v6-last').textContent = fmtAgo(g.last_redial);
  }

  function v6Msg(text, cls) {
    const el = $('v6-msg');
    if (!text) { el.classList.add('d-none'); return; }
    el.className = 'alert mt-3 ' + (cls || 'alert-info');
    el.textContent = text;
  }

  async function loadV6() {
    try {
      fillV6(await CQAPI.ipv6Status());
    } catch (e) {
      if (e && e.code === 401) { showLogin(); return; }
      toast((e && e.message) || '读取 IPv6 状态失败', 'danger');
    }
  }

  function stopV6Poll() {
    if (v6Poll) { clearTimeout(v6Poll); v6Poll = null; }
  }

  async function resetV6() {
    const ok = await confirmDialog('重置 WAN IPv6',
      '将重新拨号以获取公网 IPv6 前缀，IPv4 会中断约 2–5 秒。确定继续？', '重新拨号');
    if (!ok) return;
    try {
      await CQAPI.ipv6Reset();
      v6Msg('已发起重拨，等待 IPv6 恢复…', 'alert-info');
      toast('已发起重拨', 'info');
      stopV6Poll();
      let n = 0;
      const tick = async function () {
        n++;
        try {
          const d = await CQAPI.ipv6Status();
          fillV6(d);
          if (d.wan_ok) {
            v6Msg('IPv6 已恢复：' + (d.wan_addr || ''), 'alert-success');
            toast('IPv6 已恢复', 'success');
            return;
          }
        } catch (e) { /* 重拨期间请求可能失败，继续轮询 */ }
        if (n >= 20) {
          v6Msg('重拨后仍未获取到 IPv6，可稍等片刻继续刷新，或再次重置。', 'alert-warning');
          return;
        }
        v6Poll = setTimeout(tick, 2000);
      };
      v6Poll = setTimeout(tick, 2000);
    } catch (e) {
      toast((e && e.message) || '重置失败', 'danger');
    }
  }

  async function toggleV6Guard() {
    const on = $('v6-guard-enable').checked;
    try {
      await CQAPI.ipv6GuardSet(on);
      toast(on ? '已开启 IPv6 自动守护' : '已关闭 IPv6 自动守护', 'success');
      loadV6();
    } catch (e) {
      $('v6-guard-enable').checked = !on;
      toast((e && e.message) || '保存失败', 'danger');
    }
  }

  function bind() {
    $('lan-dhcp').addEventListener('change', lanDhcpToggle);
    $('lan-save').addEventListener('click', saveLan);
    $('lan-default').addEventListener('click', resetLan);
    $('v6fw-forward').addEventListener('change', toggleV6fw);
    $('v6-guard-enable').addEventListener('change', toggleV6Guard);
    $('v6-refresh').addEventListener('click', loadV6);
    $('v6-reset').addEventListener('click', resetV6);
  }

  function show() {
    loadLan(); loadV6fw(); loadV6();
  }

  CQ.register('network', { init: bind, show: show });

})();
