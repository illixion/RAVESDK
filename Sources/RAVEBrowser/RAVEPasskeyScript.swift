/*
 RAVEBrowser — the page half of Raven's built-in passkeys.

 Replaces `navigator.credentials.create/get` for `publicKey` requests and hands
 them to `RAVEPasskeyFeature` over a reply-capable message handler. It is the
 same technique a password manager's browser extension uses, and the reason is
 the same: WebKit runs WebAuthn for an embedding app only with Apple's restricted
 web-browser passkey entitlement, so without it a page's ceremony never reaches
 any authenticator at all.

 **The page is not trusted with anything that matters.** It passes the options
 it was given, and only those; the origin comes from WebKit's frame info on the
 Swift side, and so does the decision of which rpId is allowed. A page calling
 the handler directly gets exactly what calling `navigator.credentials` would.

 Everything else is fidelity: the returned objects are instances of
 `PublicKeyCredential` and the response classes (own data properties shadow the
 native getters, which would refuse a non-native object), `toJSON()` and the
 response helpers (`getAuthenticatorData`, `getPublicKey`, …) exist, an
 `AbortSignal` aborts, and a request Raven does not take (no passkey of Raven's
 for the site, a request only a security key can answer, conditional
 mediation) falls through to WebKit's own implementation unchanged.

 Page world at document start, every frame, so the replacement is in place
 before a sign-in page's scripts capture `navigator.credentials`. Cross-origin
 frames are refused on the Swift side.
 */

#if canImport(WebKit)
import Foundation
import WebKit

public enum RAVEPasskeyScript {
    nonisolated public static let messageHandler = "ravePasskeys"

    @MainActor
    public static func userScript(handler: String = messageHandler) -> WKUserScript {
        WKUserScript(source: source(handler: handler), injectionTime: .atDocumentStart,
                     forMainFrameOnly: false, in: .page)
    }

    static func source(handler: String) -> String {
        template.replacingOccurrences(of: "__HANDLER__", with: RAVEJavaScript.string(handler))
    }

    private static let template = #"""
(function () {
  'use strict';
  if (!window.isSecureContext || !navigator.credentials || typeof PublicKeyCredential === 'undefined') return;
  const handlers = window.webkit && window.webkit.messageHandlers;
  const handler = handlers && handlers[__HANDLER__];
  if (!handler) return;
  const post = handler.postMessage.bind(handler);
  const Container = CredentialsContainer.prototype;
  const nativeCreate = Container.create;
  const nativeGet = Container.get;
  const UNHANDLED = {};

  function bytesOf(source) {
    if (source instanceof ArrayBuffer) return new Uint8Array(source);
    if (ArrayBuffer.isView(source)) return new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    throw new TypeError('expected a BufferSource');
  }
  function b64u(source) {
    const bytes = bytesOf(source);
    let binary = '';
    for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
    return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }
  function buffer(text) {
    const base = text.replace(/-/g, '+').replace(/_/g, '/');
    const binary = atob(base + '==='.slice((base.length + 3) % 4));
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes.buffer;
  }
  function abortError(signal) {
    return signal && signal.reason !== undefined ? signal.reason
      : new DOMException('The operation was aborted.', 'AbortError');
  }

  let counter = 0;
  async function call(op, payload, signal) {
    if (signal && signal.aborted) throw abortError(signal);
    const id = String(++counter) + '-' + Math.random().toString(36).slice(2);
    let onAbort = null;
    const aborted = new Promise(function (_, reject) {
      if (!signal) return;
      onAbort = function () {
        post({ op: 'cancel', id: id }).catch(function () {});
        reject(abortError(signal));
      };
      signal.addEventListener('abort', onAbort, { once: true });
    });
    try {
      const reply = await Promise.race([post(Object.assign({ op: op, id: id }, payload)), aborted]);
      if (reply && reply.unhandled) return UNHANDLED;
      if (!reply || reply.error) {
        throw new DOMException((reply && reply.message) || 'The operation failed.', (reply && reply.error) || 'NotAllowedError');
      }
      return reply;
    } finally {
      if (signal && onAbort) signal.removeEventListener('abort', onAbort);
    }
  }

  function define(proto, fields) {
    const descriptors = {};
    for (const key in fields) descriptors[key] = { value: fields[key], enumerable: typeof fields[key] !== 'function', configurable: true };
    return Object.create(proto, descriptors);
  }
  function protoOf(name) {
    return typeof window[name] === 'function' ? window[name].prototype : Object.prototype;
  }

  function credential(r) {
    const rawId = buffer(r.rawId);
    const clientDataJSON = buffer(r.clientDataJSON);
    const authenticatorData = buffer(r.authenticatorData);
    let response, responseJSON;
    if (r.attestationObject) {
      const attestationObject = buffer(r.attestationObject);
      const publicKey = buffer(r.publicKey);
      response = define(protoOf('AuthenticatorAttestationResponse'), {
        clientDataJSON: clientDataJSON,
        attestationObject: attestationObject,
        getTransports: function () { return r.transports.slice(); },
        getAuthenticatorData: function () { return authenticatorData.slice(0); },
        getPublicKey: function () { return publicKey.slice(0); },
        getPublicKeyAlgorithm: function () { return r.publicKeyAlgorithm; }
      });
      responseJSON = {
        clientDataJSON: r.clientDataJSON, attestationObject: r.attestationObject,
        authenticatorData: r.authenticatorData, publicKey: r.publicKey,
        publicKeyAlgorithm: r.publicKeyAlgorithm, transports: r.transports.slice()
      };
    } else {
      response = define(protoOf('AuthenticatorAssertionResponse'), {
        clientDataJSON: clientDataJSON,
        authenticatorData: authenticatorData,
        signature: buffer(r.signature),
        userHandle: r.userHandle ? buffer(r.userHandle) : null
      });
      responseJSON = {
        clientDataJSON: r.clientDataJSON, authenticatorData: r.authenticatorData,
        signature: r.signature, userHandle: r.userHandle || undefined
      };
    }
    const extensions = r.extensions || {};
    return define(PublicKeyCredential.prototype, {
      id: r.id,
      rawId: rawId,
      type: 'public-key',
      authenticatorAttachment: 'platform',
      response: response,
      getClientExtensionResults: function () { return JSON.parse(JSON.stringify(extensions)); },
      toJSON: function () {
        return { id: r.id, rawId: r.id, type: 'public-key', authenticatorAttachment: 'platform',
                 response: responseJSON, clientExtensionResults: JSON.parse(JSON.stringify(extensions)) };
      }
    });
  }

  function createOptions(pk) {
    const selection = pk.authenticatorSelection || {};
    return {
      rp: { id: pk.rp && pk.rp.id, name: pk.rp && pk.rp.name },
      user: { id: b64u(pk.user.id), name: String(pk.user.name || ''), displayName: String(pk.user.displayName || '') },
      challenge: b64u(pk.challenge),
      algorithms: (pk.pubKeyCredParams || []).filter(function (p) { return p && p.type === 'public-key'; })
        .map(function (p) { return Number(p.alg); }),
      exclude: (pk.excludeCredentials || []).map(function (c) { return b64u(c.id); }),
      credProps: !!(pk.extensions && pk.extensions.credProps)
    };
  }

  function getOptions(pk) {
    return {
      rpId: pk.rpId,
      challenge: b64u(pk.challenge),
      allow: (pk.allowCredentials || []).map(function (c) { return b64u(c.id); })
    };
  }

  const replacements = {
    create: function create(options) {
      const pk = options && options.publicKey;
      const selection = pk && pk.authenticatorSelection;
      if (!pk || (selection && selection.authenticatorAttachment === 'cross-platform')) {
        return nativeCreate.apply(this, arguments);
      }
      let payload;
      try { payload = createOptions(pk); } catch (e) { return Promise.reject(e); }
      const self = this, args = arguments;
      return call('create', payload, options.signal).then(function (reply) {
        return reply === UNHANDLED ? nativeCreate.apply(self, args) : credential(reply);
      });
    },
    get: function get(options) {
      const pk = options && options.publicKey;
      if (!pk || options.mediation === 'conditional') return nativeGet.apply(this, arguments);
      let payload;
      try { payload = getOptions(pk); } catch (e) { return Promise.reject(e); }
      const self = this, args = arguments;
      return call('get', payload, options.signal).then(function (reply) {
        return reply === UNHANDLED ? nativeGet.apply(self, args) : credential(reply);
      });
    }
  };
  for (const name in replacements) {
    Object.defineProperty(Container, name, { value: replacements[name], writable: true, configurable: true });
  }

  // A platform authenticator is now there; autofill-style (conditional)
  // requests are not served yet, so those stay reported unavailable.
  Object.defineProperty(PublicKeyCredential, 'isUserVerifyingPlatformAuthenticatorAvailable', {
    value: function isUserVerifyingPlatformAuthenticatorAvailable() { return Promise.resolve(true); },
    writable: true, configurable: true
  });
  const nativeCapabilities = PublicKeyCredential.getClientCapabilities;
  if (typeof nativeCapabilities === 'function') {
    Object.defineProperty(PublicKeyCredential, 'getClientCapabilities', {
      value: function getClientCapabilities() {
        return nativeCapabilities.call(PublicKeyCredential).then(function (caps) {
          return Object.assign({}, caps, { userVerifyingPlatformAuthenticator: true, passkeyPlatformAuthenticator: true });
        });
      },
      writable: true, configurable: true
    });
  }
})();
"""#
}
#endif
