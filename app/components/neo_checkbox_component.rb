# frozen_string_literal: true

# An on/off setting as a box with a tick: the box of the lists (F11 of the
# Belegungstabelle, TICK_CLASSES below), ink while on, so a setting looks like
# every other tick of the application. No script: the state is the checkbox's
# own.
#
# The whole row is the label: the box first, then the name and an optional
# sentence below it. A screen reader hears a checkbox named by the label and
# described by the sentence. label_visible: false keeps the name for the screen
# reader only, for a box whose row and column name it on the screen already (a
# channel in a table of events); the label is then the hit area around the box.
#
# The form value: "1" while on, and a hidden "0" before it, so an unchecked
# box is sent as off (the Rails convention of check_box).
class NeoCheckboxComponent < ViewComponent::Base
  # The tick of the application: the box a reader ticks on a booking, a row, a
  # column or a setting. ONE string and one owner, because it sat byte-identical
  # in five partials of the time list and drifted from the panel beside it: the
  # list ticked in cobalt while the panel ticked in ink, so one screen showed two
  # kinds of tick for one kind of act (31.08.2026). Until 2026-12-12 a helper of
  # the time list owned it, and every other list and setting read it from there.
  #
  # The ring is focus-VISIBLE, not focus: a click gives a checkbox the focus
  # too, and a black ring around the box somebody just clicked reads as an
  # error, not as a position. Keyboard readers still get it.
  TICK_CLASSES =
    'h-4 w-4 rounded border-2 border-cream-400 text-ink focus:outline-none ' \
    'focus-visible:ring-2 focus-visible:ring-ink focus-visible:ring-offset-0'

  BOX_CLASSES = "neo-checkbox__box #{TICK_CLASSES}".freeze

  # The same box where no checkbox can stand, drawn by hand from a span: inside
  # a button that is the control itself (the seat of the app seats list). Size,
  # corner and edge are the tick's; the ticked one is ink with the check mark of
  # the icon set inside. Kept beside TICK_CLASSES so a change of one is read
  # with the other (the component spec holds them together).
  DRAWN_BOX_CLASSES = 'flex h-4 w-4 shrink-0 items-center justify-center rounded border-2'
  DRAWN_EMPTY_CLASSES = "#{DRAWN_BOX_CLASSES} border-cream-400 bg-surface-raised".freeze
  DRAWN_TICKED_CLASSES = "#{DRAWN_BOX_CLASSES} border-ink bg-ink text-on-fill".freeze

  def initialize(name:, label:, checked: false, description: nil, disabled: false, label_visible: true, id: nil)
    super()
    raise ArgumentError, 'a box needs a name to be heard by' if label.blank?

    @name = name
    @label = label
    @checked = checked
    @description = description
    @disabled = disabled
    @label_visible = label_visible
    @id = id
  end

  private

  attr_reader :name, :label, :description

  def checked? = @checked
  def disabled? = @disabled
  def label_visible? = @label_visible

  def checkbox_id
    @checkbox_id ||= @id || "checkbox_#{name.to_s.gsub(/[^a-zA-Z0-9_]/, '_')}"
  end

  def label_id = "#{checkbox_id}_label"
  def description_id = "#{checkbox_id}_description"

  def row_classes
    classes = ['neo-checkbox']
    classes << 'neo-checkbox--hidden-label' unless label_visible?
    classes << 'neo-checkbox--disabled' if disabled?
    classes.join(' ')
  end

  def input_attributes
    {
      type: 'checkbox', name: name, value: '1', id: checkbox_id,
      class: BOX_CLASSES, checked: checked?, disabled: disabled?,
      aria: { labelledby: label_id, describedby: (description_id if description.present?) }
    }
  end
end
