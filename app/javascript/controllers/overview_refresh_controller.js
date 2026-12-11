import { Controller } from "@hotwired/stimulus"
import { drawnAt, due, verdict } from "overview_refresh"

// Draws the widgets of the open overview again when the person comes back to
// it (organisations/briefings/show). The rules, when and what an answer means,
// live in lib/overview_refresh.js.
//
// It sits on the overview's frame (turbo-frame#overview); the `body` target is
// the part below the page head: the sentence, the starter questions and the
// rows of widgets. The answer replaces that part and nothing else: the head
// with the gear and the help menu stays. While the editor stands in the frame
// there is no body, and nothing is asked.
//
// * It asks the page's own address, as a frame load and as a script
//   (Turbo-Frame, X-Requested-With), and follows no redirect. The server draws
//   the page as for a reload: the same reads, and the same visit noted for
//   "Seit dem letzten Besuch" (Overview::LastVisit). The person came back to
//   the page, so it is their visit.
// * The body carries the moment it was drawn (data-overview-drawn-at),
//   written when it connects without one. Turbo's cache keeps the attribute,
//   so a page shown again from the cache asks when its widgets are old.
// * A hidden tab and a preview from Turbo's cache ask nothing.
// * Back online asks only when the last request found no network (the person
//   came back while it was down). The request moves the session's clock, so a
//   page nobody looks at must not ask when a connection comes back.
// * An ended session (401) draws nothing and asks again at the next return:
//   the person may sign in again in another tab and keep this page.
// * One request at a time. An answer is drawn only into the body it was asked
//   for, on the page that asked, and only when the person has not begun to act
//   on the page meanwhile (a press, a key, a form sent inside the frame): the
//   answer would take the place of what they act on. A dropped answer keeps
//   the old stamp, so the next return asks again.
// * A focused link or button inside the body has the focus again after the
//   redraw where the answer holds the same one (by id, else by address).
// * An error of this page's own code (drawing an answer) is reported, not
//   taken for the network.
//
// `data-overview-refresh-asked` on the frame counts the requests it sent, for
// the browser spec.
const ACTS = ["pointerdown", "keydown"]
const SUBMIT_START = "turbo:submit-start"
const BODY = '[data-overview-refresh-target~="body"]'

// A request that failed on the network (fetch, or reading the body), as
// opposed to an error of this controller's own code.
class Unreachable extends Error {}

async function overTheNetwork(step) {
  try {
    return await step()
  } catch (error) {
    if (error?.name === "AbortError") throw error
    throw new Unreachable(String(error?.message || error), { cause: error })
  }
}

export default class extends Controller {
  static targets = ["body"]

  // Before connect: Stimulus calls bodyTargetConnected for the body that is
  // there before it calls connect.
  initialize() {
    this.listening = false
    this.request = null
    this.missed = false
    this.sent = 0
    this.onVisibility = () => this.next()
    this.onOnline = () => { if (this.missed) this.next() }
    this.onActed = () => this.acted()
  }

  connect() {
    this.listening = true
    document.addEventListener("visibilitychange", this.onVisibility)
    window.addEventListener("online", this.onOnline)
    for (const name of ACTS) this.element.addEventListener(name, this.onActed, true)
    this.element.addEventListener(SUBMIT_START, this.onActed)
    this.next()
  }

  disconnect() {
    this.listening = false
    this.cancel()
    document.removeEventListener("visibilitychange", this.onVisibility)
    window.removeEventListener("online", this.onOnline)
    for (const name of ACTS) this.element.removeEventListener(name, this.onActed, true)
    this.element.removeEventListener(SUBMIT_START, this.onActed)
  }

  // A body the server just drew carries no stamp yet; one Turbo shows again
  // from its cache keeps the stamp of when it was drawn.
  bodyTargetConnected(body) {
    if (!body.hasAttribute("data-overview-drawn-at")) body.setAttribute("data-overview-drawn-at", String(Date.now()))
    this.next()
  }

  // The editor took the frame, or a visit the page: an answer under way is
  // nobody's.
  bodyTargetDisconnected(body) {
    if (this.request?.body === body) this.cancel()
  }

  // The person acts on the page while an answer is on its way.
  acted() {
    if (this.request) this.request.acted = true
  }

  next() {
    if (!this.listening || !this.hasBodyTarget) return

    const drawn = drawnAt(this.bodyTarget.getAttribute("data-overview-drawn-at"))
    if (due({ drawn, now: Date.now(), visible: this.visible(), busy: Boolean(this.request) })) this.load()
  }

  // Whether somebody can see what an answer would draw: the page is the one
  // on screen (no preview from Turbo's cache) in a tab that is looked at.
  visible() {
    return this.element.isConnected && document.visibilityState !== "hidden" &&
      !document.documentElement.hasAttribute("data-turbo-preview")
  }

  async load() {
    const request = this.request = {
      abort: new AbortController(), body: this.bodyTarget, page: window.location.href, acted: false
    }
    this.element.setAttribute("data-overview-refresh-asked", String(++this.sent))
    // How the request ended, null for one that was aborted.
    let outcome = "again"
    // Whether it found no network: back online then asks again.
    let missed = false
    try {
      const response = await overTheNetwork(() => fetch(request.page, {
        signal: request.abort.signal, credentials: "same-origin", redirect: "manual",
        headers: { Accept: "text/html", "X-Requested-With": "XMLHttpRequest", "Turbo-Frame": this.element.id }
      }))
      outcome = verdict({ type: response.type, status: response.status, contentType: response.headers.get("Content-Type") })
      if (outcome !== "draw") return

      const html = await overTheNetwork(() => response.text())
      if (!this.mine(request)) outcome = "dropped"
      else outcome = this.draw(request, html) ? "drawn" : "again"
    } catch (error) {
      if (error?.name === "AbortError") outcome = null
      else if (error instanceof Unreachable) {
        outcome = "again"
        missed = true
      }
      // A bug of this page, not a failure on the way.
      else {
        outcome = "again"
        reportError(error)
      }
    } finally {
      this.finish(request, outcome, missed)
    }
  }

  finish(request, outcome, missed) {
    if (this.request !== request) return

    this.request = null
    this.missed = missed
    if (outcome === "leave") this.leave()
  }

  // Whether the answer to `request` is still this page's to draw.
  mine(request) {
    return this.listening && this.element.isConnected && this.request === request && !request.acted &&
      request.body.isConnected && window.location.href === request.page
  }

  // Puts the body of the answer in the place of the one on the page. False
  // for an answer that holds none.
  draw(request, html) {
    const template = document.createElement("template")
    template.innerHTML = html
    const fresh = template.content.querySelector(BODY)
    if (!fresh) return false

    const focused = this.focusedIn(request.body)
    request.body.replaceWith(fresh)
    if (focused) this.focusAgain(fresh, focused)
    return true
  }

  // What had the focus inside the body: its id, or the address it leads to.
  focusedIn(body) {
    const active = document.activeElement
    if (!active || active === body || !body.contains(active)) return null

    return { id: active.id || null, href: active.getAttribute("href") }
  }

  focusAgain(body, { id, href }) {
    const again = (id && body.querySelector(`#${CSS.escape(id)}`)) ||
      (href && [...body.querySelectorAll("a[href]")].find((link) => link.getAttribute("href") === href))
    again?.focus({ preventScroll: true })
  }

  cancel() {
    this.request?.abort.abort()
    this.request = null
  }

  // The server shows something else at this address now, or nothing: the
  // page leaves, and the visit takes the redirect or the 404 as a page does.
  leave() {
    this.listening = false
    this.cancel()
    window.Turbo.visit(window.location.href, { action: "replace" })
  }
}
