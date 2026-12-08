import Foundation
import WebKit

/// Makes a page's device fingerprint useless for following the reader from
/// site to site, without making Z-Browser look different from Safari.
///
/// - The graphics chip's name stays hidden (`WEBGL_debug_renderer_info`).
///   Every iPhone says "Apple GPU", so hiding it costs nothing.
/// - Canvas drawings, WebGL pixels and offline audio come back with a few
///   tiny changes: a pixel's colour off by one, samples off by a millionth.
///   Nobody can see or hear them, but the hashes made from them change. The
///   changes are the same on every visit to one site during one app launch,
///   and different on another site, in private tabs and after a relaunch.
/// - With the browser VPN on, WebRTC can't open network connections: calls
///   go out over UDP, outside the VPN's proxy, and would show the real IP
///   (`BrowserVPN.blocksWebRTC`).
///
/// Changed functions still look built in (`toString`, `name`, `length`). A
/// same-site `about:blank` frame gets the same treatment when the page first
/// reaches into it; other frames get this script themselves.
enum FingerprintShield {
    /// One secret for normal tabs and one for private tabs, new at each
    /// launch. A site's noise comes from the secret and the site's name.
    private static let launchKey = UInt32.random(in: .min ... .max)
    private static let privateKey = UInt32.random(in: .min ... .max)

    static func addScript(to controller: WKUserContentController, isPrivate: Bool, blocksWebRTC: Bool) {
        controller.addUserScript(WKUserScript(
            source: source(key: isPrivate ? privateKey : launchKey, blocksWebRTC: blocksWebRTC),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
    }

    static func source(key: UInt32, blocksWebRTC: Bool) -> String {
        script
            .replacingOccurrences(of: "__ZB_KEY__", with: String(key))
            .replacingOccurrences(of: "__ZB_RTC__", with: blocksWebRTC ? "true" : "false")
    }

    static let script = #"""
    (function () {
      'use strict';
      var KEY = __ZB_KEY__;
      var BLOCK_RTC = __ZB_RTC__;
      // Taken before any page script runs: a page can't swap them later.
      var apply = Reflect.apply;
      var construct = Reflect.construct;
      var getDescriptor = Object.getOwnPropertyDescriptor;
      var defineProperty = Object.defineProperty;
      var shielded = new WeakSet();
      var disguised = new WeakMap();
      var noisedSamples = new WeakSet();
      // Pixels that may change: fixed places for a canvas size, used only
      // where the pixel is opaque (a see-through pixel loses its colour).
      var PIXELS = 24;
      // Longer buffers are recordings and music, not fingerprints.
      var MAX_SAMPLES = 2000000;

      function hash(text) {
        var h = (2166136261 ^ KEY) >>> 0;
        for (var i = 0; i < text.length; i++) {
          h ^= text.charCodeAt(i);
          h = Math.imul(h, 16777619) >>> 0;
        }
        return h;
      }

      function mix(seed, n) {
        var t = (seed + Math.imul(n | 0, 0x9E3779B1)) >>> 0;
        t = Math.imul(t ^ (t >>> 16), 0x85EBCA6B) >>> 0;
        t = Math.imul(t ^ (t >>> 13), 0xC2B2AE35) >>> 0;
        return (t ^ (t >>> 16)) >>> 0;
      }

      // The site on top keys the noise, so a frame embedded on many sites
      // doesn't see the same drawing everywhere.
      function seedFor(w) {
        var own = '', top = '';
        try { own = w.location.hostname || w.location.origin || ''; } catch (e) {}
        try {
          var ancestors = w.location.ancestorOrigins;
          top = ancestors && ancestors.length ? ancestors[ancestors.length - 1] : own;
        } catch (e) { top = own; }
        return hash(top + ' ' + own);
      }

      function disguise(fake, original) {
        try { defineProperty(fake, 'name', { value: original.name, configurable: true }); } catch (e) {}
        try { defineProperty(fake, 'length', { value: original.length, configurable: true }); } catch (e) {}
        disguised.set(fake, original);
        return fake;
      }

      // A method shorthand, like a built-in: no `prototype`, not a constructor.
      function patch(proto, name, wrap) {
        var desc = proto && getDescriptor(proto, name);
        if (!desc || typeof desc.value !== 'function') return;
        var original = desc.value;
        var impl = wrap(original);
        var fake = ({ method() { return impl(this, arguments); } }).method;
        desc.value = disguise(fake, original);
        defineProperty(proto, name, desc);
      }

      function patchGetter(proto, name, wrap) {
        var desc = proto && getDescriptor(proto, name);
        if (!desc || typeof desc.get !== 'function') return;
        var original = desc.get;
        var impl = wrap(original);
        var fake = getDescriptor({ get value() { return impl(this); } }, 'value').get;
        desc.get = disguise(fake, original);
        defineProperty(proto, name, desc);
      }

      function pixel(seed, k, width, height) {
        var r = mix(seed, k * 7919 + width * 31 + height);
        return { x: r % width, y: ((r / width) >>> 0) % height, channel: (r >>> 29) % 3 };
      }

      function install(w, seed) {
        if (shielded.has(w)) return;
        shielded.add(w);

        patch(w.Function && w.Function.prototype, 'toString', function (original) {
          return function (self, args) {
            return apply(original, disguised.get(self) || self, args);
          };
        });

        // MARK: Canvas

        var context2D = w.CanvasRenderingContext2D && w.CanvasRenderingContext2D.prototype;
        var getImageData = context2D && context2D.getImageData;
        var putImageData = context2D && context2D.putImageData;
        var drawImage = context2D && context2D.drawImage;
        var createElement = w.Document && w.Document.prototype.createElement;
        var getContext = w.HTMLCanvasElement && w.HTMLCanvasElement.prototype.getContext;

        function noiseImage(data, left, top, width, height, canvasWidth, canvasHeight) {
          if (!canvasWidth || !canvasHeight) return;
          for (var k = 0; k < PIXELS; k++) {
            var p = pixel(seed, k, canvasWidth, canvasHeight);
            if (p.x < left || p.y < top || p.x >= left + width || p.y >= top + height) continue;
            var i = ((p.y - top) * width + (p.x - left)) * 4;
            if (data[i + 3] !== 255) continue;
            data[i + p.channel] ^= 1;
          }
        }

        // A copy of the canvas with the changes, to encode instead of it.
        function noisyCopy(canvas) {
          var width = canvas.width, height = canvas.height;
          if (!width || !height || width * height > 16777216 || !getImageData || !createElement || !getContext) return null;
          var copy = apply(createElement, w.document, ['canvas']);
          copy.width = width;
          copy.height = height;
          var context = apply(getContext, copy, ['2d']);
          if (!context) return null;
          apply(drawImage, context, [canvas, 0, 0]);
          for (var k = 0; k < PIXELS; k++) {
            var p = pixel(seed, k, width, height);
            var image = apply(getImageData, context, [p.x, p.y, 1, 1]);
            if (image.data[3] !== 255) continue;
            image.data[p.channel] ^= 1;
            apply(putImageData, context, [image, p.x, p.y]);
          }
          return copy;
        }

        [w.CanvasRenderingContext2D, w.OffscreenCanvasRenderingContext2D].forEach(function (Context) {
          patch(Context && Context.prototype, 'getImageData', function (original) {
            return function (self, args) {
              var image = apply(original, self, args);
              try {
                var left = args[2] < 0 ? (args[0] | 0) + (args[2] | 0) : args[0] | 0;
                var top = args[3] < 0 ? (args[1] | 0) + (args[3] | 0) : args[1] | 0;
                noiseImage(image.data, left, top, image.width, image.height, self.canvas.width, self.canvas.height);
              } catch (e) {}
              return image;
            };
          });
        });

        var canvasProto = w.HTMLCanvasElement && w.HTMLCanvasElement.prototype;
        ['toDataURL', 'toBlob'].forEach(function (name) {
          patch(canvasProto, name, function (original) {
            return function (self, args) {
              var copy = null;
              try { copy = noisyCopy(self); } catch (e) {}
              return apply(original, copy || self, args);
            };
          });
        });

        // MARK: WebGL

        [w.WebGLRenderingContext, w.WebGL2RenderingContext].forEach(function (Context) {
          var proto = Context && Context.prototype;
          if (!proto) return;
          patch(proto, 'getExtension', function (original) {
            return function (self, args) {
              if (String(args[0]).toLowerCase() === 'webgl_debug_renderer_info') return null;
              return apply(original, self, args);
            };
          });
          patch(proto, 'getSupportedExtensions', function (original) {
            return function (self, args) {
              var list = apply(original, self, args);
              if (!list) return list;
              var kept = [];
              for (var i = 0; i < list.length; i++) {
                if (list[i] !== 'WEBGL_debug_renderer_info') kept.push(list[i]);
              }
              return kept;
            };
          });
          patch(proto, 'getParameter', function (original) {
            return function (self, args) {
              // UNMASKED_VENDOR_WEBGL, UNMASKED_RENDERER_WEBGL
              if (args[0] === 0x9245 || args[0] === 0x9246) return null;
              return apply(original, self, args);
            };
          });
          patch(proto, 'readPixels', function (original) {
            return function (self, args) {
              var result = apply(original, self, args);
              try {
                var pixels = args[6];
                // RGBA, UNSIGNED_BYTE: the form fingerprinting scripts read.
                if (args[4] === 0x1908 && args[5] === 0x1401 && pixels instanceof w.Uint8Array) {
                  noiseImage(pixels, args[0] | 0, args[1] | 0, args[2] | 0, args[3] | 0,
                    self.drawingBufferWidth, self.drawingBufferHeight);
                }
              } catch (e) {}
              return result;
            };
          });
        });

        // MARK: Audio

        var bufferProto = w.AudioBuffer && w.AudioBuffer.prototype;
        var getChannelData = bufferProto && bufferProto.getChannelData;

        function noiseSamples(data) {
          if (!data || noisedSamples.has(data) || data.length > MAX_SAMPLES) return;
          noisedSamples.add(data);
          for (var i = 0; i < data.length; i++) {
            // At most a millionth: about -120 dB, far below hearing.
            data[i] += ((mix(seed, i) & 0xFFFF) / 0xFFFF - 0.5) * 2e-6;
          }
        }

        patch(bufferProto, 'getChannelData', function (original) {
          return function (self, args) {
            var data = apply(original, self, args);
            try { noiseSamples(data); } catch (e) {}
            return data;
          };
        });
        patch(bufferProto, 'copyFromChannel', function (original) {
          return function (self, args) {
            try { noiseSamples(apply(getChannelData, self, [args[1] | 0])); } catch (e) {}
            return apply(original, self, args);
          };
        });

        // MARK: WebRTC, with the VPN on

        if (BLOCK_RTC) {
          var quiet = function (config) {
            var copy = {};
            if (config && typeof config === 'object') {
              for (var key in config) copy[key] = config[key];
            }
            // No servers, relay only: no addresses are gathered, so no
            // packets leave and the page learns no address.
            copy.iceServers = [];
            copy.iceTransportPolicy = 'relay';
            return copy;
          };
          var wrapped = new Map();
          ['RTCPeerConnection', 'webkitRTCPeerConnection'].forEach(function (name) {
            var Native = w[name];
            if (typeof Native !== 'function') return;
            var Wrapper = wrapped.get(Native);
            if (!Wrapper) {
              Wrapper = function RTCPeerConnection(config) {
                if (!new.target) throw new TypeError("Constructor requires 'new'");
                var args = Array.prototype.slice.call(arguments);
                args[0] = quiet(config);
                return construct(Native, args, new.target);
              };
              Wrapper.prototype = Native.prototype;
              if (typeof Native.generateCertificate === 'function') {
                var generate = Native.generateCertificate;
                var fakeGenerate = ({ generateCertificate() { return apply(generate, Native, arguments); } }).generateCertificate;
                defineProperty(Wrapper, 'generateCertificate', {
                  value: disguise(fakeGenerate, generate), writable: true, configurable: true
                });
              }
              disguise(Wrapper, Native);
              try {
                defineProperty(Native.prototype, 'constructor', { value: Wrapper, writable: true, configurable: true });
              } catch (e) {}
              wrapped.set(Native, Wrapper);
            }
            defineProperty(w, name, { value: Wrapper, writable: true, configurable: true, enumerable: false });
          });
          patch(w.RTCPeerConnection && w.RTCPeerConnection.prototype, 'setConfiguration', function (original) {
            return function (self, args) {
              return apply(original, self, [quiet(args[0])]);
            };
          });
        }

        // MARK: Frames

        // A same-site blank frame has no script of its own yet: shield it
        // the first time the page reaches into it.
        var frameProto = w.HTMLIFrameElement && w.HTMLIFrameElement.prototype;
        ['contentWindow', 'contentDocument'].forEach(function (name) {
          patchGetter(frameProto, name, function (original) {
            return function (self) {
              var value = apply(original, self, []);
              try {
                var child = name === 'contentWindow' ? value : value && value.defaultView;
                if (child && !shielded.has(child)) {
                  void child.location.href; // throws for another site's frame
                  install(child, seed);
                }
              } catch (e) {}
              return value;
            };
          });
        });
      }

      install(window, seedFor(window));
    })();
    """#
}
