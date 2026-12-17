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

  function bind() {
    $('lan-dhcp').addEventListener('change', lanDhcpToggle);
    $('lan-save').addEventListener('click', saveLan);
    $('lan-default').addEventListener('click', resetLan);
    $('v6fw-forward').addEventListener('change', toggleV6fw);
  }

  function show() {
    loadLan(); loadV6fw();
  }

  CQ.register('network', { init: bind, show: show });

})();
