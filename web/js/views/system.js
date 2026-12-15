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


  function escHtml(s) {
    return String(s === undefined || s === null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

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
    $('sys-wan-v6').textContent = wan.ipv6 || '-';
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
    'lan.set': '修改局域网',
    'login.ok': '登录成功',
    'login.fail': '登录失败',
    'system.reboot': '重启设备'
  };

  let auditEntries = [];
  let auditPage = 1;
  let auditFilter = '';
  const AUDIT_PAGE_SIZE = 10;

  function filteredAudit() {
    const kw = auditFilter.trim().toLowerCase();
    if (!kw) return auditEntries;
    return auditEntries.filter(function (e) {
      return ((e.action || '') + ' ' + (AUDIT_LABEL[e.action] || '') + ' ' +
        (e.detail || '') + ' ' + (e.user || '')).toLowerCase().indexOf(kw) >= 0;
    });
  }

  function renderAudit() {
    const list = filteredAudit();
    const pages = Math.max(1, Math.ceil(list.length / AUDIT_PAGE_SIZE));
    auditPage = Math.min(Math.max(1, auditPage), pages);
    const start = (auditPage - 1) * AUDIT_PAGE_SIZE;
    const rows = list.slice(start, start + AUDIT_PAGE_SIZE).map(function (e) {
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
      ' 页 · 共 ' + list.length + ' 条';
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


  function bind() {
    $('lan-dhcp').addEventListener('change', lanDhcpToggle);
    $('lan-save').addEventListener('click', saveLan);
    $('lan-default').addEventListener('click', resetLan);
    $('v6fw-forward').addEventListener('change', toggleV6fw);
    $('sys-log-refresh').addEventListener('click', loadLogs);
    $('sys-audit-refresh').addEventListener('click', loadAudit);
    $('sys-audit-filter').addEventListener('input', function () {
      auditFilter = this.value;
      auditPage = 1;
      renderAudit();
    });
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
        toast('设备正在重启', 'info');
        $('sys-log').textContent = '设备正在重启，请稍后刷新页面…';
      } catch (e) {
        toast((e && e.message) || '重启命令失败', 'danger');
      }
    });
  }

  function show() {
    loadSystem(); loadLogs(); loadAudit(); loadLan(); loadV6fw();
  }

  CQ.register('system', { init: bind, show: show });

})();
