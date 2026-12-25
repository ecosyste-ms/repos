class ImportanceController < ApplicationController
  include ImportanceListing

  def index
  end

  def show
  end

  def importance_error(message, status)
    render :error, locals: { message: message }, status: status
  end
end
