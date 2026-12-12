import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"

// The line that opens a field (the comment of a ticket, the description of a project) is a
// button that its own click hides. What opens takes the cursor and is brought into the picture.
const source = readFileSync(new URL("../../../app/javascript/controllers/collapse_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class CollapseController")

function fixture({ withField = true } = {}) {
  const calls = []
  const element = (name) => {
    const classes = new Set()
    return {
      classList: {
        add: (value) => classes.add(value),
        remove: (value) => classes.delete(value),
        contains: (value) => classes.has(value)
      },
      get shown() { return !classes.has("hidden") },
      focus() { calls.push(`focus ${name}`) },
      scrollIntoView(options) { calls.push(`scroll ${name} ${options.block}`) }
    }
  }
  const Controller = runInNewContext(`${source}\nCollapseController`, { Controller: class {} })
  const controller = new Controller()
  controller.contentTarget = element("content")
  controller.buttonTarget = element("button")
  controller.hasFocusTarget = withField
  if (withField) controller.focusTarget = element("field")
  return { controller, calls }
}

test("it starts closed and takes neither the cursor nor the picture", () => {
  const { controller, calls } = fixture()
  controller.connect()

  assert.equal(controller.contentTarget.shown, false)
  assert.equal(controller.buttonTarget.shown, true)
  assert.deepEqual(calls, [])
})

test("opening puts the cursor into the field and then brings the whole content into the picture", () => {
  const { controller, calls } = fixture()
  controller.connect()
  controller.toggle()

  assert.equal(controller.contentTarget.shown, true)
  assert.equal(controller.buttonTarget.shown, false)
  assert.deepEqual(calls, ["focus field", "scroll content nearest"])
})

test("content without a field to write in opens as well", () => {
  const { controller, calls } = fixture({ withField: false })
  controller.connect()
  controller.toggle()

  assert.equal(controller.contentTarget.shown, true)
  assert.deepEqual(calls, ["scroll content nearest"])
})

test("closing shows the button again and moves nothing", () => {
  const { controller, calls } = fixture()
  controller.connect()
  controller.toggle()
  calls.length = 0
  controller.toggle()

  assert.equal(controller.contentTarget.shown, false)
  assert.equal(controller.buttonTarget.shown, true)
  assert.deepEqual(calls, [])
})
