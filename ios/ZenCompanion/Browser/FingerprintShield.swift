import Foundation
import WebKit

/// Makes a page's device fingerprint useless for following the reader from
/// site to site, without making Z-Browser look different from Safari.
///
/// - The graphics chip's name stays hidden (`WEBGL_debug_renderer_info`).
///   Every iPhone says "Apple GPU", so hiding it costs nothing.
/// - Only with "Extra fingerprint noise" on (off by default): canvas
///   drawings, WebGL pixels and offline audio come back with a few tiny
///   changes: a pixel's colour off by one, samples off by a millionth.
///   Nobody can see or hear them, but the hashes made from them change. The
///   changes are the same on every visit to one site during one app launch,
///   and different on another site, in private tabs and after a relaunch.
///   WebKit already randomizes these hashes for each site, in normal and
///   private tabs, so this is a second layer, not the protection itself.
/// - Only with "Privacy signals" on (off by default): pages read Do Not
///   Track and Global Privacy Control as on, and a common core count (4).
///   Safari sends neither signal, so they make Z-Browser rarer, not
///   harder to follow; they're there for people who want to send them.
/// - With the browser VPN on, WebRTC can't open network connections: calls
///   go out over UDP, outside the VPN's proxy, and would show the real IP
///   (`BrowserVPN.blocksWebRTC`).
/// - With the browser VPN on, pages' clocks (`Date`, `Intl`, `Temporal.Now`)
///   run in the server's time zone, so the time a page sees matches the
///   address it sees (`BrowserVPN.followsServerTimeZone`). Workers keep the
///   phone's zone.
/// - With the browser VPN on and its video switch on, pages are told native HLS is missing, so
///   players fetch video streams themselves (Media Source) through the
///   VPN's proxy, not through the system's player, which may go around it
///   (`BrowserVPN.playsVideoThroughPage`).
///
/// Changed functions still look built in (`toString`, `name`, `length`). A
/// same-site `about:blank` frame gets the same treatment when the page first
/// reaches into it; other frames get this script themselves.
enum FingerprintShield {
    /// One secret for normal tabs and one for private tabs, new at each
    /// launch. A site's noise comes from the secret and the site's name.
    private static let launchKey = UInt32.random(in: .min ... .max)
    private static let privateKey = UInt32.random(in: .min ... .max)

    /// The reader's choice for the extra canvas, WebGL and audio noise.
    static let extraNoiseKey = "fingerprintShield.extraNoise"
    /// The reader's choice for Do Not Track, GPC and the core count.
    static let privacySignalsKey = "fingerprintShield.privacySignals"
    /// The core count pages read with the signals on: a common one.
    static let reportedCores = 4

    /// What the shield does beyond hiding the graphics chip's name.
    struct Settings: Equatable {
        /// Canvas, WebGL and audio noise on top of WebKit's own.
        var addsNoise = false
        /// Do Not Track, Global Privacy Control and a common core count.
        var sendsSignals = false
        var blocksWebRTC = false
        /// The VPN server's time zone for pages' clocks; nil: the phone's.
        var timeZone: String?
        /// Video streams fetched by the page (through the VPN), not by the
        /// system's player (which may not use it).
        var streamsInPage = false

        @MainActor static var current: Settings { current(host: nil) }

        /// For a page of [host]: one that skips the VPN goes out directly,
        /// so nothing tied to the VPN applies to it (the phone's own time
        /// zone, iOS's player, calls).
        @MainActor static func current(host: String?) -> Settings {
            let vpn = BrowserVPN.shared
            let skipped = vpn.skipsNow(host: host)
            return Settings(
                addsNoise: UserDefaults.standard.bool(forKey: FingerprintShield.extraNoiseKey),
                sendsSignals: UserDefaults.standard.bool(forKey: FingerprintShield.privacySignalsKey),
                blocksWebRTC: !skipped && vpn.blocksWebRTCNow,
                timeZone: skipped ? nil : vpn.pageTimeZone,
                streamsInPage: !skipped && vpn.playsVideoThroughPageNow
            )
        }
    }

    static func addScript(to controller: WKUserContentController, isPrivate: Bool, settings: Settings) {
        controller.addUserScript(WKUserScript(
            source: source(key: isPrivate ? privateKey : launchKey, settings: settings),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
    }

    static func source(key: UInt32, settings: Settings) -> String {
        let zone = settings.timeZone
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        return script
            .replacingOccurrences(of: "__ZB_KEY__", with: String(key))
            .replacingOccurrences(of: "__ZB_NOISE__", with: settings.addsNoise ? "true" : "false")
            .replacingOccurrences(of: "__ZB_SIGNALS__", with: settings.sendsSignals ? "true" : "false")
            .replacingOccurrences(of: "__ZB_CORES__", with: String(reportedCores))
            .replacingOccurrences(of: "__ZB_RTC__", with: settings.blocksWebRTC ? "true" : "false")
            .replacingOccurrences(of: "__ZB_TZ__", with: zone)
            .replacingOccurrences(of: "__ZB_STREAMS__", with: settings.streamsInPage ? "true" : "false")
    }

    static let script = #"""
    (function () {
      'use strict';
      var KEY = __ZB_KEY__;
      var ADD_NOISE = __ZB_NOISE__;
      var SIGNALS = __ZB_SIGNALS__;
      var CORES = __ZB_CORES__;
      var BLOCK_RTC = __ZB_RTC__;
      var TIME_ZONE = __ZB_TZ__;
      var STREAMS_IN_PAGE = __ZB_STREAMS__;
      // Taken before any page script runs: a page can't swap them later.
      var apply = Reflect.apply;
      var construct = Reflect.construct;
      var getDescriptor = Object.getOwnPropertyDescriptor;
      var defineProperty = Object.defineProperty;
      var objectCreate = Object.create;
      var weakMapGet = WeakMap.prototype.get, weakMapSet = WeakMap.prototype.set;
      var weakSetHas = WeakSet.prototype.has, weakSetAdd = WeakSet.prototype.add;
      var mapGet = Map.prototype.get, mapSet = Map.prototype.set;
      var arraySlice = Array.prototype.slice, arrayConcat = Array.prototype.concat;
      var toLowerCase = String.prototype.toLowerCase, indexOf = String.prototype.indexOf;
      var M = {
        imul: Math.imul, floor: Math.floor, round: Math.round,
        min: Math.min, abs: Math.abs, trunc: Math.trunc
      };
      // The built-ins above are only ever called through `apply`, never as
      // methods: a page that swaps WeakMap.prototype.get or Array's
      // forEach later can't see inside the shield or skip a step of it.
      function each(list, fn) { for (var i = 0; i < list.length; i++) fn(list[i], i); }
      function wmGet(map, key) { return apply(weakMapGet, map, [key]); }
      function wmSet(map, key, value) { apply(weakMapSet, map, [key, value]); }
      function wsHas(set, value) { return apply(weakSetHas, set, [value]); }
      function wsAdd(set, value) { apply(weakSetAdd, set, [value]); }
      function mGet(map, key) { return apply(mapGet, map, [key]); }
      function mSet(map, key, value) { apply(mapSet, map, [key, value]); }
      var shielded = new WeakSet();
      var disguised = new WeakMap();
      // Getters added where the browser has none: the text a built-in
      // getter of that name would show.
      var nativeText = new WeakMap();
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
          h = M.imul(h, 16777619) >>> 0;
        }
        return h;
      }

      function mix(seed, n) {
        var t = (seed + M.imul(n | 0, 0x9E3779B1)) >>> 0;
        t = M.imul(t ^ (t >>> 16), 0x85EBCA6B) >>> 0;
        t = M.imul(t ^ (t >>> 13), 0xC2B2AE35) >>> 0;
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
        wmSet(disguised, fake, original);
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

      function patchSetter(proto, name, wrap) {
        var desc = proto && getDescriptor(proto, name);
        if (!desc || typeof desc.set !== 'function') return;
        var original = desc.set;
        var impl = wrap(original);
        var fake = getDescriptor({ set value(v) { impl(this, v); } }, 'value').set;
        desc.set = disguise(fake, original);
        defineProperty(proto, name, desc);
      }

      function pixel(seed, k, width, height) {
        var r = mix(seed, k * 7919 + width * 31 + height);
        return { x: r % width, y: ((r / width) >>> 0) % height, channel: (r >>> 29) % 3 };
      }

      function install(w, seed) {
        if (wsHas(shielded, w)) return;
        wsAdd(shielded, w);

        var nativeToString = w.Function && w.Function.prototype.toString;
        patch(w.Function && w.Function.prototype, 'toString', function (original) {
          return function (self, args) {
            var text = wmGet(nativeText, self);
            if (text !== undefined) return text;
            return apply(original, wmGet(disguised, self) || self, args);
          };
        });

        // MARK: Privacy signals, only when chosen

        if (SIGNALS) {
          var navProto = w.Navigator && w.Navigator.prototype;
          patchGetter(navProto, 'hardwareConcurrency', function () {
            return function () { return CORES; };
          });
          // A built-in getter's text, to shape the ones added below like it.
          var shape = 'function hardwareConcurrency() {\n    [native code]\n}';
          try {
            var sample = wmGet(disguised, getDescriptor(navProto, 'hardwareConcurrency').get);
            if (sample && nativeToString) shape = apply(nativeToString, sample, []);
          } catch (e) {}
          each([['doNotTrack', '1'], ['globalPrivacyControl', true]], function (pair) {
            if (!navProto) return;
            var name = pair[0], value = pair[1];
            if (getDescriptor(navProto, name)) {
              patchGetter(navProto, name, function () { return function () { return value; }; });
              return;
            }
            var getter = getDescriptor({ get value() { return value; } }, 'value').get;
            try { defineProperty(getter, 'name', { value: 'get ' + name, configurable: true }); } catch (e) {}
            wmSet(nativeText, getter, shape.replace(/function [^(]*\(/, 'function ' + name + '('));
            defineProperty(navProto, name, { get: getter, enumerable: true, configurable: true });
          });
        }

        // MARK: Canvas, only with the extra noise on

        if (ADD_NOISE) {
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

        each([w.CanvasRenderingContext2D, w.OffscreenCanvasRenderingContext2D], function (Context) {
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
        each(['toDataURL', 'toBlob'], function (name) {
          patch(canvasProto, name, function (original) {
            return function (self, args) {
              var copy = null;
              try { copy = noisyCopy(self); } catch (e) {}
              return apply(original, copy || self, args);
            };
          });
        });
        }

        // MARK: WebGL

        each([w.WebGLRenderingContext, w.WebGL2RenderingContext], function (Context) {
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
                if (list[i] !== 'WEBGL_debug_renderer_info') kept[kept.length] = list[i];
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
          if (ADD_NOISE) patch(proto, 'readPixels', function (original) {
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

        // MARK: Audio, only with the extra noise on

        if (ADD_NOISE) {
        var bufferProto = w.AudioBuffer && w.AudioBuffer.prototype;
        var getChannelData = bufferProto && bufferProto.getChannelData;

        function noiseSamples(data) {
          if (!data || wsHas(noisedSamples, data) || data.length > MAX_SAMPLES) return;
          wsAdd(noisedSamples, data);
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
        }

        // MARK: WebRTC, with the VPN on

        if (BLOCK_RTC) {
          var quiet = function (config) {
            // No prototype: a setter a page put on Object.prototype can't
            // catch what's set here, nor a getter add servers.
            var copy = objectCreate(null);
            if (config && typeof config === 'object') {
              for (var key in config) copy[key] = config[key];
            }
            // No servers (left out, not an array a page's iterator could
            // fill), relay only: no addresses are gathered, so no packets
            // leave and the page learns no address.
            delete copy.iceServers;
            copy.iceTransportPolicy = 'relay';
            return copy;
          };
          var wrapped = new Map();
          each(['RTCPeerConnection', 'webkitRTCPeerConnection'], function (name) {
            var Native = w[name];
            if (typeof Native !== 'function') return;
            var Wrapper = mGet(wrapped, Native);
            if (!Wrapper) {
              Wrapper = function RTCPeerConnection(config) {
                if (!new.target) throw new TypeError("Constructor requires 'new'");
                // Only the configuration: WebKit takes nothing else.
                return construct(Native, [quiet(config)], new.target);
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
              mSet(wrapped, Native, Wrapper);
            }
            defineProperty(w, name, { value: Wrapper, writable: true, configurable: true, enumerable: false });
          });
          patch(w.RTCPeerConnection && w.RTCPeerConnection.prototype, 'setConfiguration', function (original) {
            return function (self, args) {
              return apply(original, self, [quiet(args[0])]);
            };
          });
        }

        // MARK: Streams, with the VPN on

        if (STREAMS_IN_PAGE) {
          // Native HLS is played by the system's media player, which may not
          // use the VPN's proxy. Saying it's missing makes players fetch the
          // stream themselves (Media Source), through the page and the VPN.
          patch(w.HTMLMediaElement && w.HTMLMediaElement.prototype, 'canPlayType', function (original) {
            return function (self, args) {
              var type = apply(toLowerCase, String(args[0]), []);
              if (apply(indexOf, type, ['mpegurl']) >= 0) return '';
              return apply(original, self, args);
            };
          });
          var Managed = w.ManagedMediaSource;
          if (typeof Managed === 'function') {
            // iPhones only have ManagedMediaSource; older players look for
            // MediaSource.
            if (typeof w.MediaSource !== 'function') {
              defineProperty(w, 'MediaSource', { value: Managed, writable: true, configurable: true, enumerable: false });
            }
            // A managed source only opens on an element that can't AirPlay.
            var managedURLs = new Map();
            patch(w.URL, 'createObjectURL', function (original) {
              return function (self, args) {
                var made = apply(original, self, args);
                if (args[0] instanceof Managed) mSet(managedURLs, made, true);
                return made;
              };
            });
            patchSetter(w.HTMLMediaElement && w.HTMLMediaElement.prototype, 'src', function (original) {
              return function (self, value) {
                if (mGet(managedURLs, String(value))) {
                  try { self.disableRemotePlayback = true; } catch (e) {}
                }
                apply(original, self, [value]);
              };
            });
            patchSetter(w.HTMLMediaElement && w.HTMLMediaElement.prototype, 'srcObject', function (original) {
              return function (self, value) {
                if (value instanceof Managed) {
                  try { self.disableRemotePlayback = true; } catch (e) {}
                }
                apply(original, self, [value]);
              };
            });
          }
        }

        // MARK: Clock, in the VPN server's time zone

        if (TIME_ZONE) shiftClock();

        function shiftClock() {
          var NativeDate = w.Date;
          var NativeFormat = w.Intl && w.Intl.DateTimeFormat;
          if (typeof NativeDate !== 'function' || typeof NativeFormat !== 'function') return;
          var dateProto = NativeDate.prototype;
          var getTime = dateProto.getTime;
          var setTime = dateProto.setTime;
          var phoneOffset = dateProto.getTimezoneOffset;
          var nativeUTC = NativeDate.UTC;
          var nativeParse = NativeDate.parse;
          var setUTCFullYear = dateProto.setUTCFullYear;
          var formatToParts = NativeFormat.prototype.formatToParts;
          var utcGetters = {
            year: dateProto.getUTCFullYear, month: dateProto.getUTCMonth, date: dateProto.getUTCDate,
            day: dateProto.getUTCDay, hours: dateProto.getUTCHours, minutes: dateProto.getUTCMinutes,
            seconds: dateProto.getUTCSeconds, ms: dateProto.getUTCMilliseconds
          };
          var parts, names;
          try {
            parts = new NativeFormat('en-US', {
              timeZone: TIME_ZONE, hourCycle: 'h23', era: 'short', year: 'numeric', month: 'numeric',
              day: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric'
            });
            // In the browser's language, as WebKit names the phone's zone.
            names = new NativeFormat(undefined, { timeZone: TIME_ZONE, timeZoneName: 'long' });
          } catch (e) { return; } // a zone this WebKit doesn't know: leave the clock alone
          var offsets = new Map();
          var zoneNames = new Map();

          // Minutes east of UTC at an instant. Zones change on quarter hours,
          // so one answer serves a whole quarter hour.
          function offsetAt(t) {
            if (t !== t) return 0;
            var key = M.floor(t / 900000);
            var known = mGet(offsets, key);
            if (known !== undefined) return known;
            var list = apply(formatToParts, parts, [t]);
            var f = {};
            for (var i = 0; i < list.length; i++) f[list[i].type] = list[i].value;
            var year = +f.year;
            if (/^B/.test(f.era)) year = 1 - year;
            var wall = apply(nativeUTC, NativeDate, [2000, f.month - 1, +f.day, +f.hour % 24, +f.minute, +f.second]);
            // Date.UTC reads years 0-99 as 1900s: set the year afterwards.
            var stamp = new NativeDate(wall);
            apply(setUTCFullYear, stamp, [year, f.month - 1, +f.day]);
            wall = apply(getTime, stamp, []);
            var second = t - (((t % 1000) + 1000) % 1000);
            var offset = M.round((wall - second) / 60000);
            if (offsets.size > 4000) offsets.clear();
            mSet(offsets, key, offset);
            return offset;
          }

          // A wall-clock time in the zone (as if it were UTC) to an instant.
          // A time the clocks skip is read with the offset from before the
          // change, and a time they repeat as its first instant, as in the
          // standard.
          function toInstant(wall) {
            if (wall !== wall) return NaN;
            var before = offsetAt(wall - 86400000), after = offsetAt(wall + 86400000);
            var early = wall - before * 60000;
            if (before === after) return early;
            var late = wall - after * 60000;
            var earlyFits = offsetAt(early) === before, lateFits = offsetAt(late) === after;
            if (earlyFits && lateFits) return M.min(early, late);
            if (lateFits && !earlyFits) return late;
            return early;
          }

          function wallClock(date) {
            var t = apply(getTime, date, []);
            return t !== t ? null : new NativeDate(t + offsetAt(t) * 60000);
          }

          function field(name) {
            return function (self) {
              var wall = wallClock(self);
              return wall ? apply(utcGetters[name], wall, []) : NaN;
            };
          }

          each([['getFullYear', 'year'], ['getMonth', 'month'], ['getDate', 'date'], ['getDay', 'day'],
           ['getHours', 'hours'], ['getMinutes', 'minutes'], ['getSeconds', 'seconds']], function (pair) {
            var read = field(pair[1]);
            patch(dateProto, pair[0], function () { return function (self) { return read(self); }; });
          });
          patch(dateProto, 'getYear', function () {
            return function (self) { var wall = wallClock(self); return wall ? apply(utcGetters.year, wall, []) - 1900 : NaN; };
          });
          patch(dateProto, 'getTimezoneOffset', function () {
            return function (self) {
              var t = apply(getTime, self, []);
              return t !== t ? NaN : -offsetAt(t);
            };
          });

          each([['setFullYear', 'setUTCFullYear'], ['setMonth', 'setUTCMonth'], ['setDate', 'setUTCDate'],
           ['setHours', 'setUTCHours'], ['setMinutes', 'setUTCMinutes'], ['setSeconds', 'setUTCSeconds'],
           ['setMilliseconds', 'setUTCMilliseconds']], function (pair) {
            var setUTC = dateProto[pair[1]];
            patch(dateProto, pair[0], function () {
              return function (self, args) {
                var t = apply(getTime, self, []);
                if (t !== t && pair[0] !== 'setFullYear') return NaN;
                var wall = new NativeDate(t !== t ? 0 : t + offsetAt(t) * 60000);
                apply(setUTC, wall, args);
                return apply(setTime, self, [toInstant(apply(getTime, wall, []))]);
              };
            });
          });

          // Text that names no zone is read in the server's zone; dates
          // alone (2026-12-08) are UTC, as everywhere.
          var ZONED = /(\dz\b|\d\s*z$|[+-]\d\d:?\d\d\b|\bgmt\b|\butc?\b|\b[ecmp][sd]t\b)/i;
          var DATE_ONLY = /^([+-]\d{6}|\d{4})(-\d\d){0,2}$/;
          function parseText(text) {
            var t = apply(nativeParse, NativeDate, [text]);
            if (t !== t) return t;
            var s = String(text).trim();
            if (DATE_ONLY.test(s) || ZONED.test(s)) return t;
            var asWall = t - apply(phoneOffset, new NativeDate(t), []) * 60000;
            return toInstant(asWall);
          }

          var DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
          var MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
          function two(n) { return (n < 10 ? '0' : '') + n; }
          function zoneName(t) {
            var key = M.floor(t / 900000);
            var known = mGet(zoneNames, key);
            if (known) return known;
            var list = apply(formatToParts, names, [t]), name = '';
            for (var i = 0; i < list.length; i++) if (list[i].type === 'timeZoneName') name = list[i].value;
            if (zoneNames.size > 4000) zoneNames.clear();
            mSet(zoneNames, key, name);
            return name;
          }
          function datePart(wall) {
            var year = apply(utcGetters.year, wall, []);
            var shown = year < 0 ? '-' + ('00000' + -year).slice(-6) : ('000' + year).slice(-4);
            return DAYS[apply(utcGetters.day, wall, [])] + ' ' + MONTHS[apply(utcGetters.month, wall, [])] + ' ' +
              two(apply(utcGetters.date, wall, [])) + ' ' + shown;
          }
          function timePart(t, wall) {
            var offset = offsetAt(t), sign = offset < 0 ? '-' : '+', size = M.abs(offset);
            return two(apply(utcGetters.hours, wall, [])) + ':' + two(apply(utcGetters.minutes, wall, [])) + ':' +
              two(apply(utcGetters.seconds, wall, [])) + ' GMT' + sign + two(M.floor(size / 60)) + two(size % 60) +
              ' (' + zoneName(t) + ')';
          }
          function text(self, which) {
            var t = apply(getTime, self, []);
            if (t !== t) return 'Invalid Date';
            var wall = new NativeDate(t + offsetAt(t) * 60000);
            if (which === 'date') return datePart(wall);
            if (which === 'time') return timePart(t, wall);
            return datePart(wall) + ' ' + timePart(t, wall);
          }
          patch(dateProto, 'toString', function () { return function (self) { return text(self, 'all'); }; });
          patch(dateProto, 'toDateString', function () { return function (self) { return text(self, 'date'); }; });
          patch(dateProto, 'toTimeString', function () { return function (self) { return text(self, 'time'); }; });

          function withZone(options) {
            if (options === undefined || options === null) return { timeZone: TIME_ZONE };
            if (options.timeZone !== undefined) return options;
            var copy = objectCreate(options);
            defineProperty(copy, 'timeZone', { value: TIME_ZONE, writable: true, enumerable: true, configurable: true });
            return copy;
          }
          each(['toLocaleString', 'toLocaleDateString', 'toLocaleTimeString'], function (name) {
            patch(dateProto, name, function (original) {
              return function (self, args) { return apply(original, self, [args[0], withZone(args[1])]); };
            });
          });

          var Format = function DateTimeFormat(locales, options) {
            return construct(NativeFormat, [locales, withZone(options)], new.target || NativeFormat);
          };
          Format.prototype = NativeFormat.prototype;
          if (typeof NativeFormat.supportedLocalesOf === 'function') {
            var supported = NativeFormat.supportedLocalesOf;
            defineProperty(Format, 'supportedLocalesOf', {
              value: disguise(({ supportedLocalesOf() { return apply(supported, NativeFormat, arguments); } }).supportedLocalesOf, supported),
              writable: true, configurable: true
            });
          }
          disguise(Format, NativeFormat);
          try { defineProperty(NativeFormat.prototype, 'constructor', { value: Format, writable: true, configurable: true }); } catch (e) {}
          defineProperty(w.Intl, 'DateTimeFormat', { value: Format, writable: true, configurable: true, enumerable: false });

          var Clock = function Date(year, month) {
            if (!new.target) return text(new NativeDate(), 'all');
            var count = arguments.length;
            if (count === 0) return construct(NativeDate, [], new.target);
            if (count === 1) {
              var value = year;
              if (value instanceof NativeDate) value = apply(getTime, value, []);
              else if (value !== null && typeof value === 'object') {
                var primitive = value[Symbol.toPrimitive] ? value[Symbol.toPrimitive]('default') : value.valueOf();
                value = primitive !== null && typeof primitive === 'object' ? String(value) : primitive;
              }
              return construct(NativeDate, [typeof value === 'string' ? parseText(value) : value], new.target);
            }
            var fields = [2000, 0, 1, 0, 0, 0, 0];
            for (var i = 0; i < count && i < 7; i++) fields[i] = +arguments[i];
            if (fields[0] === M.trunc(fields[0]) && fields[0] >= 0 && fields[0] <= 99) fields[0] += 1900;
            var wall = new NativeDate(apply(nativeUTC, NativeDate, apply(arrayConcat, [2000], [apply(arraySlice, fields, [1])])));
            apply(setUTCFullYear, wall, [fields[0], fields[1], fields[2]]);
            return construct(NativeDate, [toInstant(apply(getTime, wall, []))], new.target);
          };
          Clock.prototype = dateProto;
          each(['UTC', 'now'], function (name) {
            defineProperty(Clock, name, getDescriptor(NativeDate, name));
          });
          defineProperty(Clock, 'parse', {
            value: disguise(({ parse() { return parseText(arguments[0]); } }).parse, nativeParse),
            writable: true, configurable: true
          });
          disguise(Clock, NativeDate);
          try { defineProperty(dateProto, 'constructor', { value: Clock, writable: true, configurable: true }); } catch (e) {}
          defineProperty(w, 'Date', { value: Clock, writable: true, configurable: true, enumerable: false });

          // Temporal, where WebKit has it: "now" in the server's zone.
          var now = w.Temporal && w.Temporal.Now;
          if (now) {
            patch(now, 'timeZoneId', function () { return function () { return TIME_ZONE; }; });
            each(['zonedDateTimeISO', 'plainDateTimeISO', 'plainDateISO', 'plainTimeISO'], function (name) {
              patch(now, name, function (original) {
                return function (self, args) { return apply(original, self, [args[0] === undefined ? TIME_ZONE : args[0]]); };
              });
            });
          }
        }

        // MARK: Frames

        // A same-site blank frame has no script of its own yet: shield it
        // the first time the page reaches into it.
        var frameProto = w.HTMLIFrameElement && w.HTMLIFrameElement.prototype;
        each(['contentWindow', 'contentDocument'], function (name) {
          patchGetter(frameProto, name, function (original) {
            return function (self) {
              var value = apply(original, self, []);
              try {
                var child = name === 'contentWindow' ? value : value && value.defaultView;
                if (child && !wsHas(shielded, child)) {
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
