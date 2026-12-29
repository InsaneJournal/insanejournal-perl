/* Passkeys for the keyring.
 *
 * Two ceremonies, each the same shape: fetch options from the server (which
 * mints a one-shot challenge and binds it to this browser), hand them to the
 * browser's WebAuthn API, and post the authenticator's answer back. All binary
 * fields cross the wire as base64url, which is what the server verifies.
 *
 * Nothing here decides anything. Whether an assertion counts as one factor or
 * two is read server-side from the signed authenticator data.
 */
(function () {
  'use strict';

  var ENDPOINT = window.KR_PASSKEY_ENDPOINT || '/keyring/passkey.bml';

  function b64uToBuf(s) {
    s = s.replace(/-/g, '+').replace(/_/g, '/');
    while (s.length % 4) s += '=';
    var bin = atob(s), buf = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) buf[i] = bin.charCodeAt(i);
    return buf.buffer;
  }
  function bufToB64u(buf) {
    var bytes = new Uint8Array(buf), bin = '';
    for (var i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  }

  function supported() {
    return !!(window.PublicKeyCredential && navigator.credentials &&
              navigator.credentials.create && navigator.credentials.get);
  }

  function getJSON(url) {
    return fetch(url, { credentials: 'same-origin', cache: 'no-store' })
      .then(function (r) { if (!r.ok) throw new Error('options ' + r.status); return r.json(); });
  }
  function postForm(fields) {
    var body = new URLSearchParams();
    Object.keys(fields).forEach(function (k) { body.append(k, fields[k]); });
    return fetch(ENDPOINT, {
      method: 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: body.toString()
    }).then(function (r) { return r.json(); });
  }

  /* --- registration --- */
  function register(opts) {
    opts = opts || {};
    if (!supported()) return Promise.reject(new Error('unsupported'));
    return getJSON(ENDPOINT + '?action=options&mode=register').then(function (o) {
      if (!o || !o.challenge) throw new Error('no options');
      var pk = {
        rp: o.rp,
        user: { id: b64uToBuf(o.user.id), name: o.user.name, displayName: o.user.displayName },
        challenge: b64uToBuf(o.challenge),
        pubKeyCredParams: o.pubKeyCredParams,
        authenticatorSelection: o.authenticatorSelection,
        attestation: o.attestation,
        timeout: o.timeout,
        excludeCredentials: (o.excludeCredentials || []).map(function (c) {
          return { type: c.type, id: b64uToBuf(c.id) };
        })
      };
      return navigator.credentials.create({ publicKey: pk });
    }).then(function (cred) {
      if (!cred) throw new Error('cancelled');
      var r = cred.response;
      var payload = {
        id: cred.id,
        rawId: bufToB64u(cred.rawId),
        type: cred.type,
        response: {
          clientDataJSON: bufToB64u(r.clientDataJSON),
          attestationObject: bufToB64u(r.attestationObject),
          transports: (r.getTransports ? r.getTransports() : [])
        }
      };
      return postForm({
        action: 'register',
        auth: opts.authToken || '',
        nickname: opts.nickname || '',
        response: JSON.stringify(payload)
      });
    });
  }

  /* --- authentication (sign-in, or step-up while signed in) --- */
  function authenticate(opts) {
    opts = opts || {};
    if (!supported()) return Promise.reject(new Error('unsupported'));
    var q = ENDPOINT + '?action=options&mode=auth';
    return getJSON(q).then(function (o) {
      if (!o || !o.challenge) throw new Error('no options');
      var pk = {
        challenge: b64uToBuf(o.challenge),
        rpId: o.rpId,
        userVerification: o.userVerification,
        timeout: o.timeout
      };
      if (o.allowCredentials) {
        pk.allowCredentials = o.allowCredentials.map(function (c) {
          return { type: c.type, id: b64uToBuf(c.id) };
        });
      }
      return navigator.credentials.get({ publicKey: pk });
    }).then(function (cred) {
      if (!cred) throw new Error('cancelled');
      var r = cred.response;
      var payload = {
        id: cred.id,
        rawId: bufToB64u(cred.rawId),
        type: cred.type,
        response: {
          clientDataJSON: bufToB64u(r.clientDataJSON),
          authenticatorData: bufToB64u(r.authenticatorData),
          signature: bufToB64u(r.signature),
          userHandle: r.userHandle ? bufToB64u(r.userHandle) : null
        }
      };
      return postForm({
        action: 'auth',
        auth: opts.authToken || '',
        purpose: opts.purpose || 'login',
        remember: opts.remember ? 1 : 0,
        ret: opts.ret || '',
        response: JSON.stringify(payload)
      });
    });
  }

  window.KeyringPasskey = { supported: supported, register: register, authenticate: authenticate };
})();
