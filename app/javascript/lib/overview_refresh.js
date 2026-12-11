// When the open overview of an organisation draws its widgets again
// (overview_refresh_controller), and what an answer means. Pure, node:test
// (spec/javascript/lib/overview_refresh.test.js).
//
// The overview is a page people leave open and come back to. Nothing on it
// follows a stream, and nothing asks by the clock: the page asks when the
// person comes back to it (the tab is looked at again, Turbo shows it again
// from its cache), and only when what it shows was drawn at least
// REFRESH_AFTER_MS ago. A quick look at another tab redraws nothing, so a tab
// chosen in a widget or a period picked in it stays. The browser back online
// asks only for a return whose request found no network: the request keeps the
// session alive, and a page nobody looks at must not.

export const REFRESH_AFTER_MS = 5 * 60 * 1000

const MARKUP = "text/html"

// The moment the widgets on the page were drawn, from the stamp the body
// carries (data-overview-drawn-at, milliseconds), or null for none.
export function drawnAt(stamp) {
  if (typeof stamp !== "string" || !/^\d+$/.test(stamp)) return null

  return Number(stamp)
}

// Whether the page asks now: somebody sees it, nothing is under way, and
// what it shows is old enough.
export function due({ drawn, now, visible, busy }) {
  return Boolean(visible && !busy && drawn !== null && now - drawn >= REFRESH_AFTER_MS)
}

// What an answer means for the page:
// * draw: the overview, as markup;
// * leave: the server shows something else here (a redirect: a member who was
//   deactivated, a guest) or nothing (404): the page leaves, as a visit does;
// * again: anything else (a failure on the way or at the server, and an
//   ended session). Nothing is drawn; the page asks again when the person
//   comes back next. After a 401 as well: the dialog of the session's end
//   (session_timeout_controller) signs the person in again in another tab and
//   keeps this page, so the next return may find a session again. That costs
//   one request per return, as the dialog's own check does.
export function verdict({ type, status, contentType }) {
  if (type === "opaqueredirect" || status === 404) return "leave"
  if (status < 200 || status >= 300) return "again"

  return String(contentType || "").startsWith(MARKUP) ? "draw" : "again"
}
