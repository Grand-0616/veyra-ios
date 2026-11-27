// shim.js — 在 app.js 之前注入。
// Android 端：WebView.addJavascriptInterface(Bridge, "AndroidHost") 提供同步方法；
// iOS 端：WKWebView 无同步桥，用注入对象 + webkit.messageHandlers 复刻同一接口。
// 同步返回值（deviceProfile / relayInfo / tvLoginInfo / startLoginHost）读
// window.__VeyraSyncCache，原生侧在页面加载前与状态变化时主动推送该缓存。
(function () {
  'use strict';
  if (window.__veyraShimInstalled) return;
  window.__veyraShimInstalled = true;

  var post = function (payload) {
    try {
      window.webkit.messageHandlers.veyra.postMessage(payload);
    } catch (error) {
      if (window.console) console.warn('[veyra-shim] post failed', error);
    }
  };

  var cache = function () { return window.__VeyraSyncCache || {}; };

  window.AndroidHost = {
    // 通用 RPC：app.js 侧用 Promise 包装，回调走 window.NativeCallbacks.resolve/reject
    request: function (requestId, action, argsText) {
      post({ kind: 'request', id: requestId, action: action, args: argsText });
    },
    toast: function (message) { post({ kind: 'toast', message: String(message == null ? '' : message) }); },
    startQrScan: function () { post({ kind: 'qrScan' }); },
    bingeDrag: function (phase, dy, velocity) {
      post({ kind: 'bingeDrag', phase: phase, dy: dy || 0, velocity: velocity || 0 });
    },
    // —— 同步方法：返回缓存快照，原生侧保证缓存先于调用更新 ——
    deviceProfile: function () { return cache().deviceProfile || '{"type":"phone","tv":false,"tablet":false,"model":"iPhone"}'; },
    relayInfo: function () { return cache().relayInfo || '{"url":"","address":"","port":0,"bgUrl":""}'; },
    tvLoginInfo: function () { return cache().tvLoginInfo || '{"ready":false,"reason":"relay-offline"}'; },
    startLoginHost: function () { post({ kind: 'startLoginHost' }); return cache().tvLoginInfo || '{"ready":false,"reason":"relay-offline"}'; },
    // —— 状态同步：iOS 侧 no-op 或转发，由原生观察等效行为 ——
    setDetailMode: function (enabled) { post({ kind: 'setDetailMode', enabled: !!enabled }); },
    setBackEnabled: function (enabled) { post({ kind: 'setBackEnabled', enabled: !!enabled }); },
    setTvTheme: function (key) { post({ kind: 'setTvTheme', key: String(key) }); },
    setTvCapture: function (enabled) { post({ kind: 'setTvCapture', enabled: !!enabled }); },
    inputEdit: function (editing) { post({ kind: 'inputEdit', editing: !!editing }); }
  };

  // 页面可见性 / 恢复事件由原生触发 window.hgResume 等回调，无需 shim 处理。
})();
