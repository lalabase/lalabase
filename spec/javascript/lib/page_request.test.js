// What: the request an open page sends by itself (lib/page_request.js): how a
//   failure on the way is told apart from an error of the page's own code, and
//   what every such request says to the server.
// Type: node:test unit spec on plain values, no page and no network.
// Why: three controllers each carried their own copy of this (the open
//   conversation, the open list of the conversations, the open overview). A
//   copy that takes a bug of the page for the network asks again without end;
//   one that follows a redirect draws the sign-in page into the list.
import { test } from "node:test"
import assert from "node:assert/strict"
import { Unreachable, asPage, overTheNetwork } from "../../../app/javascript/lib/page_request.js"

test("a step that arrives hands back what it brought", async () => {
  assert.equal(await overTheNetwork(async () => "the answer"), "the answer")
})

test("a failure on the way is the network's, with its reason kept", async () => {
  const reason = new TypeError("Failed to fetch")

  await assert.rejects(overTheNetwork(async () => { throw reason }), error => {
    assert.ok(error instanceof Unreachable)
    assert.equal(error.message, "Failed to fetch")
    assert.equal(error.cause, reason)
    return true
  })
})

test("a failure that is no error object is the network's as well", async () => {
  await assert.rejects(overTheNetwork(async () => { throw "offline" }), error => {
    assert.ok(error instanceof Unreachable)
    assert.equal(error.message, "offline")
    return true
  })
})

test("an abort is the caller's own and passes as it is", async () => {
  const abort = new DOMException("The operation was aborted.", "AbortError")

  await assert.rejects(overTheNetwork(async () => { throw abort }), error => {
    assert.equal(error, abort)
    assert.ok(!(error instanceof Unreachable))
    return true
  })
})

test("the page asks with the session, as a script, and follows no redirect", () => {
  assert.deepEqual(asPage({ accept: "text/html" }), {
    credentials: "same-origin",
    redirect: "manual",
    headers: { Accept: "text/html", "X-Requested-With": "XMLHttpRequest" }
  })
})

test("what the caller names beside that is kept", () => {
  const signal = new AbortController().signal
  const body = new URLSearchParams({ up_to: "7" })
  const options = asPage({
    accept: "text/vnd.turbo-stream.html", signal, method: "PATCH", body,
    headers: { "X-CSRF-Token": "token", "Turbo-Frame": "overview" }
  })

  assert.equal(options.signal, signal)
  assert.equal(options.method, "PATCH")
  assert.equal(options.body, body)
  assert.deepEqual(options.headers, {
    "X-CSRF-Token": "token", "Turbo-Frame": "overview",
    Accept: "text/vnd.turbo-stream.html", "X-Requested-With": "XMLHttpRequest"
  })
})

test("a caller cannot loosen the three", () => {
  const options = asPage({
    accept: "text/html", credentials: "omit", redirect: "follow",
    headers: { Accept: "*/*", "X-Requested-With": "" }
  })

  assert.equal(options.credentials, "same-origin")
  assert.equal(options.redirect, "manual")
  assert.deepEqual(options.headers, { Accept: "text/html", "X-Requested-With": "XMLHttpRequest" })
})
