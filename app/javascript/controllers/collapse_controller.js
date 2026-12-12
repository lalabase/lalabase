import { Controller } from "@hotwired/stimulus"

// Swaps a button for the content it opens, and back.
//
// The pressed button is hidden by its own click and loses the focus with it. Content that is
// there to be written in names its field as the "focus" target: it takes the cursor on opening.
// What opens is larger than the button was, so it is brought into the picture as a whole; how far
// it stays off the edge is its scroll margin (on a phone above the bottom bar, mobile_app.css).
export default class extends Controller {
  static targets = ["content", "button", "focus"]

  connect() {
    this.hide()
  }

  toggle() {
    if (this.contentTarget.classList.contains('hidden')) {
      this.show()
    } else {
      this.hide()
    }
  }

  hide() {
    this.contentTarget.classList.add('hidden')
    this.buttonTarget.classList.remove('hidden')
  }

  show() {
    this.contentTarget.classList.remove('hidden')
    this.buttonTarget.classList.add('hidden')
    if (this.hasFocusTarget) this.focusTarget.focus()
    this.contentTarget.scrollIntoView({ block: "nearest" })
  }
}
