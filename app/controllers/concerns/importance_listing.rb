module ImportanceListing
  extend ActiveSupport::Concern

  MAX_PAGE = 100

  included do
    before_action :load_rankings, only: :index
    before_action :find_host, :load_importance, only: :show
    rescue_from ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError, with: :unavailable
  end

  def load_rankings
    return invalid_page unless params.slice(:page, :per_page).values.all? { |v| v.is_a?(String) && v.match?(/\A[0-9]+\z/) }
    page = pagy_get_page({})
    limit = pagy_get_limit({})
    return invalid_page unless page.between?(1, MAX_PAGE) && limit.positive?

    pagination = Pagy::Countless.new(page: page, limit: limit, max_pages: MAX_PAGE)
    rankings = RepositoryImportance.ranked(request.path_parameters[:group], pagination)
    @observed_on = rankings.values.first&.fetch(:observed_on)
    repositories = Repository.visible_for_listing.where(id: rankings.keys)
      .select(:id, :host_id, :full_name).preload(:host).index_by(&:id)
    @entries = rankings.each_with_index.filter_map do |(id, importance), index|
      repository = repositories[id]
      [repository, importance, pagination.from + index] if repository
    end
    @pagy = pagination
  end

  def load_importance
    name = params[:id].downcase
    @repository = @host.find_repository(name)
    unless @repository && Repository.visible_for_listing.exists?(id: @repository.id)
      return importance_error("Repository not found", :not_found)
    end
    if @repository.full_name.downcase != name
      return redirect_to({ action: :show, host_id: @host.name, id: @repository.full_name }, status: :moved_permanently)
    end

    @importance = RepositoryImportance.find(@repository.id)
  end

  def invalid_page
    importance_error("Use pages 1 to #{MAX_PAGE} and a positive per_page.", :bad_request)
  end

  def unavailable(error)
    Rails.error.report(error, handled: true)
    response.cache_control.clear
    response.headers.delete("CDN-Cache-Control")
    no_store
    importance_error("Repository importance is temporarily unavailable.", :service_unavailable)
  end
end
