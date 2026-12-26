# frozen_string_literal: true

# A request named a model the vendor does not serve: retired, or mistyped
# (P31-1). Re-issuing the request cannot succeed, so it is never retried;
# the message names the model, the vendor and the setting that fixes it.
class ModelNotServedError < StandardError
  attr_reader :model, :vendor

  def initialize(model:, vendor:, fix:)
    @model = model
    @vendor = vendor
    super("model #{model} is not served by #{vendor} — #{fix}")
  end
end
