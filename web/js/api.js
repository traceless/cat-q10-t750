/* Cat Q10 Console — API 封装 */
(function () {
  'use strict';

  const BASE = '/cgi-bin/api.lua';
  let csrfToken = '';

  async function request(m, opts) {
    const o = opts || {};
    const headers = {};
    let body = o.body;
    if (o.method === 'POST') {
      headers['Content-Type'] = 'application/json';
      body = Object.assign({}, o.body || {}, { _csrf: csrfToken });
    } else if (o.body) {
      headers['Content-Type'] = 'application/json';
    }

    let res;
    try {
      res = await fetch(BASE + '?m=' + encodeURIComponent(m) + (o.query || ''), {
        method: o.method || 'GET',
        headers: headers,
        body: body ? JSON.stringify(body) : null,
        credentials: 'same-origin',
        cache: 'no-store'
      });
    } catch (e) {
      throw { code: 0, message: '网络不可达，请检查连接' };
    }

    let data = null;
    try { data = await res.json(); } catch (e) { /* 非 JSON */ }

    if (res.status === 401) throw { code: 401, message: '未登录或会话已过期' };
    if (!res.ok) throw { code: res.status, message: (data && data.error) || ('HTTP ' + res.status) };
    if (data && data.ok === false) throw { code: 400, message: data.error || '请求失败' };
    return data || {};
  }

  window.CQAPI = {
    setToken: function (t) { csrfToken = t || ''; },
    getToken: function () { return csrfToken; },

    whoami: function () {
      return request('whoami').then(function (d) {
        csrfToken = d.token || '';
        return d;
      });
    },

    login: function (username, password) {
      return request('login', { method: 'POST', body: { username: username, password: password } })
        .then(function (d) {
          csrfToken = d.token || '';
          return d;
        });
    },

    logout: function () {
      return request('logout', { method: 'POST' }).catch(function () {});
    },

    status: function (opts) {
      return request('status', opts && opts.fresh ? { query: '&fresh=1' } : undefined);
    },

    rat: function (mode) {
      return request('rat', { method: 'POST', body: { mode: mode } });
    },

    cellUnlock: function () {
      return request('cell_unlock', { method: 'POST' });
    },

    bands: function () {
      return request('bands');
    },

    bandLock: function (lte, nr) {
      return request('band_lock', { method: 'POST', body: { lte: lte, nr: nr } });
    },

    bandUnlock: function () {
      return request('band_unlock', { method: 'POST' });
    },

    cellLock: function (info) {
      return request('cell_lock', { method: 'POST', body: info });
    },

    wifi: function () {
      return request('wifi');
    },

    wifiSet: function (payload) {
      return request('wifi_set', { method: 'POST', body: payload });
    },

    lan: function () {
      return request('lan');
    },

    lanSet: function (payload) {
      return request('lan_set', { method: 'POST', body: payload });
    },

    sms: function () {
      return request('sms');
    },

    smsSync: function () {
      return request('sms_sync');
    },

    smsSend: function (payload) {
      return request('sms_send', { method: 'POST', body: payload });
    },

    smsRead: function (id) {
      return request('sms_read', { method: 'POST', body: { id: id } });
    },

    smsDelete: function (id) {
      return request('sms_delete', { method: 'POST', body: { id: id } });
    },

    smsc: function () {
      return request('smsc');
    },

    smscSet: function (address, expected) {
      return request('smsc_set', { method: 'POST', body: { address: address, expected: expected, confirm: true } });
    },

    ussd: function (code) {
      return request('ussd', { method: 'POST', body: { code: code, confirm: true } });
    },

    traffic: function () {
      return request('traffic');
    },

    trafficSet: function (payload) {
      return request('traffic_set', { method: 'POST', body: payload });
    },

    trafficReset: function () {
      return request('traffic_reset', { method: 'POST', body: { confirm: true } });
    },

    forward: function () {
      return request('forward');
    },

    forwardSet: function (config) {
      return request('forward_set', { method: 'POST', body: { config: config } });
    },

    forwardTest: function () {
      return request('forward_test', { method: 'POST', body: {} });
    },

    system: function () {
      return request('system');
    },

    logs: function () {
      return request('logs');
    },

    audit: function () {
      return request('audit');
    },

    imeiSet: function (imei) {
      return request('imei_set', { method: 'POST', body: { imei: imei } });
    },

    reboot: function () {
      return request('reboot', { method: 'POST', body: {} });
    },

    speedStart: function (payload) {
      return request('speed_start', { method: 'POST', body: payload });
    },

    speedStatus: function () {
      return request('speed_status');
    },

    speedLatency: function (node) {
      return request('speed_latency', { method: 'POST', body: { node: node } });
    },

    confirmLock: function (id) {
      return request('lock_confirm', { method: 'POST', body: { id: id } });
    },

    cancelLock: function () {
      return request('lock_cancel', { method: 'POST' });
    },

    at: function (cmd) {
      return request('at', { method: 'POST', body: { cmd: cmd } });
    },

    ipv6fw: function () {
      return request('ipv6fw');
    },

    ipv6fwSet: function (payload) {
      return request('ipv6fw_set', { method: 'POST', body: payload });
    },

    ipv6Status: function () {
      return request('ipv6_status');
    },

    ipv6Reset: function () {
      return request('ipv6_reset', { method: 'POST' });
    },

    ipv6GuardSet: function (enabled) {
      return request('ipv6_guard_set', { method: 'POST', body: { enabled: !!enabled } });
    },

    passwdSet: function (payload) {
      return request('passwd_set', { method: 'POST', body: payload });
    },

    speedHistory: function () {
      return request('speed_history');
    },

    speedSamples: function () {
      return request('speed_samples');
    }
  };
})();
