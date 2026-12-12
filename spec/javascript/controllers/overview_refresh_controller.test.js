// What: the request lifecycle of overview_refresh_controller: when the open
//   overview asks for its widgets again, which answers it draws, where, and
//   what it does with the others.
// Type: node:test, the real controller in a vm with a fake page and a fetch
//   whose answers the test hands out. The pure rules have their own spec
//   (spec/javascript/lib/overview_refresh.test.js); the browser spec
//   (spec/system/overview_refresh_spec.rb) covers the real page and the
//   server's answer.
// Why: the page asks by itself. Drawn over what the person is acting on, into
//   the editor, or after the session ended, a redraw takes away more than the
//   stale numbers it brings.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"
import { setImmediate } from "node:timers/promises"
import * as rules from "../../../app/javascript/lib/overview_refresh.js"
import * as pageRequest from "../../../app/javascript/lib/page_request.js"

const source = readFileSync(new URL("../../../app/javascript/controllers/overview_refresh_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class OverviewRefreshController")

const PAGE = "https://lalabase.test/org/o"
const BODY = '[data-overview-refresh-target~="body"]'
const NOW = 1_800_000_000_000
const OLD = String(NOW - rules.REFRESH_AFTER_MS)

function events(attributes = {}) {
  const listeners = new Map()
  return {
    ...attributes,
    addEventListener(name, listener) { listeners.set(name, listener) },
    removeEventListener(name, listener) { if (listeners.get(name) === listener) listeners.delete(name) },
    emit(name, event = {}) { listeners.get(name)?.(event) },
    listening(name) { return listeners.has(name) }
  }
}

const REDIRECT = { status: 0, responseType: "opaqueredirect", type: null }

function respond(body, { status = 200, type = "text/html; charset=utf-8", responseType = "basic" } = {}) {
  return {
    ok: status >= 200 && status < 300, status, type: responseType,
    headers: { get: (name) => (name === "Content-Type" ? type : null) },
    text: async () => body
  }
}

function fixture({ stamp = OLD } = {}) {
  const requests = [], visits = [], reported = [], focused = []
  const clock = { now: NOW }
  const page = { body: null, frame: null, active: null }

  // A body below the page head: its links, and the attributes the controller reads.
  function bodyOf(name, { links = [], drawn = null } = {}) {
    const attributes = new Map(drawn === null ? [] : [["data-overview-drawn-at", drawn]])
    const body = {
      name,
      links: links.map((href) => ({ id: "", getAttribute: (key) => (key === "href" ? href : null), focus: (options) => focused.push({ name, href, options }) })),
      get isConnected() { return page.body === this },
      hasAttribute: (key) => attributes.has(key),
      getAttribute: (key) => attributes.get(key) ?? null,
      setAttribute: (key, value) => attributes.set(key, value),
      contains(element) { return this.links.includes(element) },
      querySelector: () => null,
      querySelectorAll(selector) { return selector === "a[href]" ? this.links : [] },
      replaceWith(other) {
        assert.equal(page.body, this, "replaced a body that is not on the page")
        page.body = other
      }
    }
    return body
  }
  page.body = bodyOf("first", { drawn: stamp })

  // The markup of an answer: the test hands the body it holds under a key.
  const answers = new Map()
  const document = events({
    visibilityState: "visible",
    preview: false,
    documentElement: { hasAttribute: (name) => name === "data-turbo-preview" && document.preview },
    createElement: (name) => {
      assert.equal(name, "template")
      return {
        content: { querySelector: () => null },
        set innerHTML(key) {
          this.content = { querySelector: (selector) => (selector === BODY ? answers.get(key) || null : null) }
        }
      }
    }
  })
  Object.defineProperty(document, "activeElement", { get: () => page.active })
  const window = events({
    location: { href: PAGE },
    Turbo: { visit: (url, options) => visits.push({ url, options }) }
  })
  const Controller = runInNewContext(`${source}\nOverviewRefreshController`, {
    Controller: class {}, ...rules, ...pageRequest, AbortController, Number, Boolean, String, Error, document, window, console,
    Date: { now: () => clock.now },
    CSS: { escape: (value) => value },
    reportError: (error) => reported.push(error),
    fetch(url, options) {
      return new Promise((resolve, reject) => requests.push({ url, options, resolve, reject }))
    }
  })
  const controller = new Controller()
  const frame = page.frame = events({ id: "overview", isConnected: true, attributes: new Map() })
  frame.setAttribute = (key, value) => frame.attributes.set(key, value)
  controller.element = frame
  Object.defineProperty(controller, "hasBodyTarget", { get: () => Boolean(page.body) })
  Object.defineProperty(controller, "bodyTarget", { get: () => page.body })
  // Stimulus calls the target callback for the body that is there before connect.
  controller.initialize()
  controller.bodyTargetConnected(page.body)
  controller.connect()

  return {
    controller, requests, visits, reported, focused, answers, document, window, page, clock, bodyOf, frame,
    hide() {
      document.visibilityState = "hidden"
      document.emit("visibilitychange")
    },
    show() {
      document.visibilityState = "visible"
      document.emit("visibilitychange")
    },
    // The answer's body takes the place of the one on the page, and connects.
    async answer(index, response) {
      const before = page.body
      requests[index].resolve(response)
      await setImmediate()
      await setImmediate()
      if (page.body !== before) {
        controller.bodyTargetDisconnected(before)
        if (page.body) controller.bodyTargetConnected(page.body)
      }
    },
    async fail(index, error = new TypeError("Failed to fetch")) {
      requests[index].reject(error)
      await setImmediate()
      await setImmediate()
    },
    asked() { return frame.attributes.get("data-overview-refresh-asked") }
  }
}

test("a body drawn moments ago is kept when the tab is looked at again", () => {
  const f = fixture({ stamp: String(NOW - 1000) })

  f.hide()
  f.show()

  assert.equal(f.requests.length, 0)
})

test("a body the server just drew is stamped when it connects, and asks nothing", () => {
  const f = fixture({ stamp: null })

  assert.equal(f.page.body.getAttribute("data-overview-drawn-at"), String(NOW))
  assert.equal(f.requests.length, 0)

  f.clock.now = NOW + rules.REFRESH_AFTER_MS
  f.show()
  assert.equal(f.requests.length, 1, "until it is old enough")
})

// Turbo keeps the attribute in its cache: a page shown again from it asks at once.
test("a body shown again with an old stamp asks for the overview at once", () => {
  const f = fixture()

  assert.equal(f.requests.length, 1)
})

test("asks the page's own address as a frame load and a script that follows no redirect", () => {
  const f = fixture()

  const { url, options } = f.requests[0]
  assert.equal(url, PAGE)
  assert.equal(options.redirect, "manual")
  assert.equal(options.credentials, "same-origin")
  assert.deepEqual({ ...options.headers }, { Accept: "text/html", "X-Requested-With": "XMLHttpRequest", "Turbo-Frame": "overview" })
  assert.equal(f.asked(), "1")
})

test("draws the body of the answer in the place of the one on the page, and asks no more", async () => {
  const f = fixture()
  const fresh = f.bodyOf("fresh")
  f.answers.set("answer", fresh)

  await f.answer(0, respond("answer"))

  assert.equal(f.page.body, fresh)
  assert.equal(fresh.getAttribute("data-overview-drawn-at"), String(NOW), "stamped as drawn now")
  f.hide()
  f.show()
  assert.equal(f.requests.length, 1)
})

test("one request at a time", () => {
  const f = fixture()

  f.show()
  f.show()

  assert.equal(f.requests.length, 1)
})

test("a hidden tab and a preview from Turbo's cache ask nothing", () => {
  const hidden = fixture({ stamp: null })
  hidden.clock.now = NOW + rules.REFRESH_AFTER_MS
  hidden.hide()
  hidden.window.emit("online")
  assert.equal(hidden.requests.length, 0)

  const preview = fixture({ stamp: null })
  preview.clock.now = NOW + rules.REFRESH_AFTER_MS
  preview.document.preview = true
  preview.show()
  assert.equal(preview.requests.length, 0)
})

// The request moves the session's clock: a connection that comes back to a
// page nobody looks at asks nothing. Back online asks for a return that found
// no network.
test("back online asks only after a return whose request found no network", async () => {
  const f = fixture({ stamp: null })
  f.clock.now = NOW + rules.REFRESH_AFTER_MS

  f.window.emit("online")
  assert.equal(f.requests.length, 0)

  f.show()
  assert.equal(f.requests.length, 1)
  await f.fail(0)
  f.window.emit("online")
  assert.equal(f.requests.length, 2)

  await f.answer(1, respond("", { status: 503 }))
  f.window.emit("online")
  assert.equal(f.requests.length, 2, "an answer of the server is no missing network")
})

for (const act of ["pointerdown", "keydown", "turbo:submit-start"]) {
  test(`an answer that arrives after a ${act} on the page is dropped, and the next look asks again`, async () => {
    const f = fixture()
    const first = f.page.body
    f.answers.set("answer", f.bodyOf("fresh"))

    f.frame.emit(act)
    await f.answer(0, respond("answer"))

    assert.equal(f.page.body, first, "what the person acts on stays")
    f.hide()
    f.show()
    assert.equal(f.requests.length, 2)
  })
}

// The gear loads the editor into the frame: the body goes, and with it the answer.
test("an answer for a body the editor took is not drawn, and the request is aborted", async () => {
  const f = fixture()
  const first = f.page.body
  f.answers.set("answer", f.bodyOf("fresh"))

  f.page.body = null
  f.controller.bodyTargetDisconnected(first)
  assert.equal(f.requests[0].options.signal.aborted, true)
  await f.answer(0, respond("answer"))

  assert.equal(f.page.body, null)
  assert.equal(f.reported.length, 0)

  f.show()
  assert.equal(f.requests.length, 1, "the editor asks nothing")
})

test("an answer for a page that was left is not drawn", async () => {
  const f = fixture()
  const first = f.page.body
  f.answers.set("answer", f.bodyOf("fresh"))

  f.window.location.href = `${PAGE}/projects`
  await f.answer(0, respond("answer"))

  assert.equal(f.page.body, first)
})

// The dialog of the session's end signs the person in again in another tab and
// keeps this page: stopped for good, the overview stayed stale.
test("an ended session draws nothing, and the next return asks again", async () => {
  const f = fixture()
  const first = f.page.body

  await f.answer(0, respond("", { status: 401 }))

  assert.equal(f.page.body, first)
  assert.equal(f.visits.length, 0)
  f.window.emit("online")
  assert.equal(f.requests.length, 1, "a 401 is no missing network")
  f.hide()
  f.show()
  assert.equal(f.requests.length, 2)
})

for (const [name, answer] of [["a redirect", REDIRECT], ["a 404", { status: 404 }]]) {
  test(`${name} makes the page leave as a visit does`, async () => {
    const f = fixture()

    await f.answer(0, respond("", answer))

    // The options come from the controller's realm: compared by their fields.
    assert.deepEqual(f.visits.map(({ url, options }) => ({ url, options: { ...options } })), [{ url: PAGE, options: { action: "replace" } }])
    f.show()
    assert.equal(f.requests.length, 1, "and it asks no more")
  })
}

test("a failure on the way or at the server draws nothing, and the next look asks again", async () => {
  const f = fixture()
  const first = f.page.body

  await f.fail(0)
  assert.equal(f.page.body, first)
  assert.equal(f.reported.length, 0, "the network is no bug")

  f.show()
  assert.equal(f.requests.length, 2)
  await f.answer(1, respond("", { status: 503 }))
  assert.equal(f.page.body, first)

  f.show()
  assert.equal(f.requests.length, 3)
})

test("an answer without the overview's body draws nothing", async () => {
  const f = fixture()
  const first = f.page.body

  await f.answer(0, respond("other"))

  assert.equal(f.page.body, first)
  assert.equal(f.reported.length, 0)
})

test("an error of the page's own code is reported, not taken for the network", async () => {
  const f = fixture()
  f.answers.set("answer", f.bodyOf("fresh"))
  const first = f.page.body
  first.replaceWith = () => { throw new TypeError("draw failed") }

  await f.answer(0, respond("answer"))

  assert.equal(f.reported.length, 1)
  assert.equal(f.reported[0].message, "draw failed")
})

test("a link that had the focus has it again after the redraw", async () => {
  const f = fixture({ stamp: null })
  f.page.body = f.bodyOf("first", { links: ["/org/o/tickets/1", "/org/o/tickets/2"], drawn: OLD })
  f.page.active = f.page.body.links[1]
  const fresh = f.bodyOf("fresh", { links: ["/org/o/tickets/3", "/org/o/tickets/2"] })
  f.answers.set("answer", fresh)

  f.show()
  await f.answer(0, respond("answer"))

  assert.deepEqual(f.focused.map(({ options, ...rest }) => ({ ...rest, options: { ...options } })),
    [{ name: "fresh", href: "/org/o/tickets/2", options: { preventScroll: true } }])
})

test("it stops listening when it disconnects, and aborts what is under way", () => {
  const f = fixture()

  f.controller.disconnect()

  assert.equal(f.requests[0].options.signal.aborted, true)
  assert.equal(f.document.listening("visibilitychange"), false)
  assert.equal(f.window.listening("online"), false)
  assert.equal(f.frame.listening("pointerdown"), false)
})
