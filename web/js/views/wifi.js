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

  let wifiData = null;
  let wifiPollTimer = null;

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
        rows.push('<tr><td>' + WIFI_LABEL[band] + '</td><td><b>' + (c.ip || '-') + '</b>' +
          '<div class="text-secondary small">' + c.mac + '</div></td><td>' +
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
    let finished = false;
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
          if (finished) return;
          finished = true;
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
      pollWifi(band, ssid, enabled);
    } catch (e) {
      setWifiStatus((e && e.message) || '保存失败', 'danger');
      toast((e && e.message) || '保存失败', 'danger');
    }
  }


  function bind() {
    $('wifi-2g-save').addEventListener('click', function () { saveWifi('2g'); });
    $('wifi-5g-save').addEventListener('click', function () { saveWifi('5g'); });
  }

  CQ.register('wifi', { init: bind, show: loadWifi });

})();
