// What: the pure rules of the open overview (lib/overview_refresh.js): when it
//   draws its widgets again and what an answer means.
// Type: node:test unit spec on plain values, no page.
// Why: the page asks by itself when the person comes back. Asked too often, it
//   spends the overview's reads on a glance at another tab and resets a tab
//   chosen in a widget; stopped after a session ended, it would stay stale
//   after the person signed in again.
import { test } from "node:test"
import assert from "node:assert/strict"
import { REFRESH_AFTER_MS, drawnAt, due, verdict } from "../../../app/javascript/lib/overview_refresh.js"

const now = 1_800_000_000_000
const old = now - REFRESH_AFTER_MS
const quiet = { now, visible: true, busy: false }
const html = (status, extra = {}) => ({ type: "basic", status, contentType: "text/html; charset=utf-8", ...extra })

test("the stamp is a whole number of milliseconds, anything else is none", () => {
  assert.equal(drawnAt("1800000000000"), 1_800_000_000_000)
  for (const stamp of [null, undefined, "", "abc", "12.5", "-3", " 12", 12]) assert.equal(drawnAt(stamp), null, String(stamp))
})

test("widgets drawn a while ago are drawn again when somebody looks", () => {
  assert.equal(due({ ...quiet, drawn: old }), true)
})

test("widgets drawn moments ago are kept", () => {
  assert.equal(due({ ...quiet, drawn: old + 1 }), false)
  assert.equal(due({ ...quiet, drawn: now }), false)
})

test("without a stamp nothing is asked", () => {
  assert.equal(due({ ...quiet, drawn: null }), false)
})

test("a hidden tab and a request under way ask nothing", () => {
  assert.equal(due({ ...quiet, drawn: old, visible: false }), false)
  assert.equal(due({ ...quiet, drawn: old, busy: true }), false)
})

test("the overview as markup is drawn", () => {
  assert.equal(verdict(html(200)), "draw")
})

test("a redirect and a 404 make the page leave", () => {
  assert.equal(verdict({ type: "opaqueredirect", status: 0, contentType: null }), "leave")
  assert.equal(verdict(html(404)), "leave")
})

// The dialog of the session's end signs the person in again in another tab and
// keeps this page: the next return has to find the new session.
test("an ended session draws nothing, and the next return asks again", () => {
  assert.equal(verdict(html(401)), "again")
})

test("a failure on the way or at the server, and an answer that is no markup, draw nothing", () => {
  for (const status of [0, 403, 408, 422, 429, 500, 502, 503]) assert.equal(verdict(html(status)), "again", String(status))
  assert.equal(verdict(html(200, { contentType: "application/json" })), "again")
  assert.equal(verdict(html(200, { contentType: null })), "again")
})
