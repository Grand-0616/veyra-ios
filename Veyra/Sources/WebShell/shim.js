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
      return false;
    }
    return true;
  };
  // request 通道失败必须同步 reject，否则 Promise 永久悬挂（post 本身不承载回调语义）。
  var postRequest = function (requestId, action, argsText) {
    try {
      window.webkit.messageHandlers.veyra.postMessage({ kind: 'request', id: requestId, action: action, args: argsText });
    } catch (error) {
      if (window.NativeCallbacks) window.NativeCallbacks.reject(requestId, String((error && error.message) || error));
      if (window.console) console.warn('[veyra-shim] request post failed', error);
    }
  };

  var cache = function () { return window.__VeyraSyncCache || {}; };

  window.AndroidHost = {
    // 通用 RPC：app.js 侧用 Promise 包装，回调走 window.NativeCallbacks.resolve/reject
    request: function (requestId, action, argsText) {
      postRequest(requestId, action, argsText);
    },
    toast: function (message) { post({ kind: 'toast', message: String(message == null ? '' : message) }); },
    startQrScan: function () { post({ kind: 'qrScan' }); },
    // 刷剧拖拽：BingeService.drag 原生侧已做 volatile 合帧，但每帧仍可能收到几十条
    // postMessage。shim 侧用 requestAnimationFrame 合帧：每帧最多一条，只携带最新坐标。
    // TODO: 若后续 BingeService 实现 Android 式 applyDrag 合帧，可保留此层，成本可忽略。
    bingeDrag: (function () {
      var pending = null;
      var frameRequested = false;
      var flush = function () {
        frameRequested = false;
        if (pending) {
          post(pending);
          pending = null;
        }
      };
      return function (phase, dy, velocity) {
        pending = { kind: 'bingeDrag', phase: phase, dy: dy || 0, velocity: velocity || 0 };
        if (!frameRequested) {
          frameRequested = true;
          requestAnimationFrame(flush);
        }
      };
    })(),
    // —— 同步方法：返回缓存快照，原生侧保证缓存先于调用更新 ——
    deviceProfile: function () { return cache().deviceProfile || '{"type":"phone","tv":false,"tablet":false,"model":"iPhone"}'; },
    relayInfo: function () { return cache().relayInfo || '{"url":"","address":"","port":0,"bgUrl":""}'; },
    tvLoginInfo: function () { return cache().tvLoginInfo || '{"ready":false,"reason":"relay-offline"}'; },
    // startLoginHost：app.js:326 依赖同步返回（JSON.parse 直接解析返回值），
    // 不能改成异步 request。当前原生 textRelay 为空实现（relay-offline），
    // 桥侧保持"同步完成 relay 启动 + pushSyncCache"的降级语义；relay 落地后此处无需改动。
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
