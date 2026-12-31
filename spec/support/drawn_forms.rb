# frozen_string_literal: true

# What:  the inputs a browser sends for a form as the page drew it, read from the markup: each
#        with its name and value, the hidden "0" before a checkbox too, a checkbox or a radio
#        button only while it is ticked. Inputs alone: no select, no textarea, no button.
# Why:   a section of the settings sends every box it draws. A spec that posts params of its own
#        cannot see a box nobody touched being saved the wrong way.
# How:   `patch form['action'], params: fields_of(form, flipped: 'name[of][a][box]')`.
module DrawnForms
  # flipped: the name of one checkbox that is clicked before the form is sent.
  def fields_of(form, flipped: nil)
    fields = form.css('input[name]:not([disabled])').filter_map do |input|
      ticked = input['checked'].present?
      ticked = !ticked if input['type'] == 'checkbox' && input['name'] == flipped
      [input['name'], input['value']] if ticked || %w[checkbox radio].exclude?(input['type'])
    end
    Rack::Utils.parse_nested_query(URI.encode_www_form(fields))
  end
end

RSpec.configure { |config| config.include DrawnForms, type: :request }
