// A request an open page sends by itself: the posts an open conversation asks
// for, the rows of an open list, the widgets of the open overview, the read a
// conversation books of what it showed. Pure but for the step it is handed,
// node:test (spec/javascript/lib/page_request.test.js).
//
// Two rules such a request keeps, stated here once:
//
// * It asks as a script and follows no redirect (asPage). A session that
//   ended answers 401, which is an answer the page can read. Followed, the
//   sign-in walk of an organisation host ends as a cross-origin failure that
//   reads like the network, and the page would ask again without end; a
//   redirect that is not followed is the server showing something else at
//   this address, which the page takes as its sign to leave.
// * A failure on the way is told apart from an error of the page's own code
//   (overTheNetwork, Unreachable). The first is asked again after a pause;
//   the second would fail the same way every time, so it is reported and not
//   asked again.

// A request that failed on the network (fetch, or reading the body), as
// opposed to an error of the caller's own code.
export class Unreachable extends Error {}

// Runs one step that goes over the network. What it throws is the network's
// (Unreachable, the reason kept as its cause), except an abort: that is the
// caller's own decision and passes as it is.
export async function overTheNetwork(step) {
  try {
    return await step()
  } catch (error) {
    if (error?.name === "AbortError") throw error
    throw new Unreachable(String(error?.message || error), { cause: error })
  }
}

// The options of such a request, for fetch: with the session, as a script,
// and without following a redirect. `accept` is what the page can draw;
// anything else the caller names (a method, a body, a signal, further
// headers) is kept, and none of it loosens the three.
export function asPage({ accept, headers = {}, ...rest }) {
  return {
    ...rest,
    credentials: "same-origin",
    redirect: "manual",
    headers: { ...headers, Accept: accept, "X-Requested-With": "XMLHttpRequest" }
  }
}
