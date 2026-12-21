/*
cx-sse-visibility.js — a hidden page releases its feed connection (#872).

Chrome caps HTTP/1.1 at 6 connections per host, and every page holds one
SSE feed (the liveness contract's one-connection-per-page). A handful of
open tabs therefore fills the pool and the NEXT navigation queues
client-side, "pending" forever. This kernel piece makes the feed follow
page visibility: a hidden page's EventSource is closed (releasing its pool
slot), and it reconnects when the page becomes visible again. A page
opened in a background tab never takes a slot at all until first viewed.

Mechanism: the vendored SSE extension hoists `htmx.createEventSource`
exactly so it can be overridden (its init guards with `== undefined`).
This file installs a facade that implements the surface the extension
uses — addEventListener / removeEventListener / close / readyState and
the onopen/onerror assignments — and manages the real EventSource behind
it across visibility changes. Suspension is silent (EventSource.close()
fires no error), so the extension's retry/backoff machinery never sees a
hidden page as a failure.

On resume the server treats the fresh connection as a new subscription
and sends its opening frame; live regions refresh on the next feed
signal, exactly as they do after any reconnect. No wire change, no
server change, no new attribute — this is kernel policy, which P0-30
makes the emitter's to own.

Load order: after htmx.min.js (needs window.htmx); before or after the
sse extension file both work — the extension reads the factory at init
time, which is after all kernel scripts have executed.
*/
(function () {
  'use strict'
  if (typeof window === 'undefined' || !window.htmx) return

  function VisibleEventSource(url) {
    var self = this
    this.url = url
    this.withCredentials = true
    this.onopen = null
    this.onerror = null
    this.onmessage = null
    this.readyState = 0 // CONNECTING
    this._types = {}    // event name -> [listener]
    this._real = null
    this._closed = false
    this._onVis = function () {
      if (document.hidden) self._suspend()
      else self._resume()
    }
    document.addEventListener('visibilitychange', this._onVis)
    if (!document.hidden) this._connect()
    // hidden at construction: stay parked (readyState CONNECTING) until
    // first visible — a background-opened tab holds no pool slot.
  }

  VisibleEventSource.prototype._connect = function () {
    if (this._closed || this._real) return
    var self = this
    var real = new EventSource(this.url, { withCredentials: true })
    this._real = real
    this.readyState = 0
    real.onopen = function (e) {
      self.readyState = 1 // OPEN
      if (self.onopen) self.onopen(e)
    }
    real.onerror = function (e) {
      // mirror the real state so the extension's CLOSED check stays honest
      self.readyState = real.readyState
      if (self.onerror) self.onerror(e)
    }
    real.onmessage = function (e) {
      if (self.onmessage) self.onmessage(e)
    }
    for (var t in this._types) {
      if (!Object.prototype.hasOwnProperty.call(this._types, t)) continue
      for (var i = 0; i < this._types[t].length; i++) {
        real.addEventListener(t, this._types[t][i])
      }
    }
  }

  VisibleEventSource.prototype._suspend = function () {
    if (this._closed || !this._real) return
    this._real.close() // silent: no onerror, no retry loop
    this._real = null
    this.readyState = 0 // CONNECTING — resumes on visibility
  }

  VisibleEventSource.prototype._resume = function () {
    if (this._closed) return
    this._connect()
  }

  VisibleEventSource.prototype.addEventListener = function (type, fn) {
    if (!this._types[type]) this._types[type] = []
    this._types[type].push(fn)
    if (this._real) this._real.addEventListener(type, fn)
  }

  VisibleEventSource.prototype.removeEventListener = function (type, fn) {
    var a = this._types[type]
    if (a) {
      var i = a.indexOf(fn)
      if (i >= 0) a.splice(i, 1)
    }
    if (this._real) this._real.removeEventListener(type, fn)
  }

  VisibleEventSource.prototype.close = function () {
    this._closed = true
    this.readyState = 2 // CLOSED
    document.removeEventListener('visibilitychange', this._onVis)
    if (this._real) {
      this._real.close()
      this._real = null
    }
  }

  window.htmx.createEventSource = function (url) {
    return new VisibleEventSource(url)
  }
})()
