class Api::V1::ImportanceController < Api::V1::ApplicationController
  include ImportanceListing

  def index
    render json: @entries.map { |repository, importance| entry(repository, importance) }
  end

  def show
    render json: entry(@repository, @importance)
  end

  def entry(repository, importance)
    { repository_id: repository.id, host: repository.host.name, full_name: repository.full_name,
      repository_url: api_v1_host_repository_url(repository.host, repository), importance: importance }
  end

  def importance_error(message, status)
    render json: { error: message }, status: status
  end
end
