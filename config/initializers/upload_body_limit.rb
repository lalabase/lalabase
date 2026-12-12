# frozen_string_literal: true

# The body limit of the regular upload doors (tickets, comments, documents), in front
# of Rack::MethodOverride like the other body limits and for the same reason: it is
# the first middleware that reads a body. Limit and reason: Lalabase::UploadBodyLimit.
require 'lalabase/upload_body_limit'
Rails.application.config.middleware.insert_before(Rack::MethodOverride, Lalabase::UploadBodyLimit)

# The doors are found in the routes; a reload (development) may change them. Not
# after_routes_loaded: that runs after the first load only.
Rails.application.config.to_prepare { Lalabase::UploadBodyLimit.forget_doors! }
