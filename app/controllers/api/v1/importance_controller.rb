class Api::V1::ImportanceController < Api::V1::ApplicationController
  before_action :find_host, only: :show
  rescue_from ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError, with: :unavailable

  def index
    return invalid_page unless params.slice(:page, :per_page).values.all? { |v| v.is_a?(String) && v.match?(/\A[0-9]+\z/) }
    page = pagy_get_page({})
    limit = pagy_get_limit({})
    return invalid_page unless page.between?(1, MAX_PAGE) && limit.positive?

    pagination = Pagy::Countless.new(page: page, limit: limit, max_pages: MAX_PAGE)
    rankings = RepositoryImportance.ranked(request.path_parameters[:group], pagination)
    repositories = Repository.visible_for_listing.where(id: rankings.keys)
      .select(:id, :host_id, :full_name).preload(:host).index_by(&:id)
    results = rankings.filter_map do |id, importance|
      repository = repositories[id]
      entry(repository, importance) if repository
    end
    @pagy = pagination
    render json: results
  end

  def show
    name = params[:id].downcase
    repository = @host.find_repository(name)
    unless repository && Repository.visible_for_listing.exists?(id: repository.id)
      return render json: { error: "Repository not found" }, status: :not_found
    end
    if repository.full_name.downcase != name
      return redirect_to api_v1_repository_importance_path(@host, repository.full_name), status: :moved_permanently
    end

    render json: entry(repository, RepositoryImportance.find(repository.id))
  end

  def entry(repository, importance)
    { repository_id: repository.id, host: repository.host.name, full_name: repository.full_name,
      repository_url: api_v1_host_repository_url(repository.host, repository), importance: importance }
  end

  def invalid_page
    render json: { error: "Use pages 1 to #{MAX_PAGE} and a positive per_page." }, status: :bad_request
  end

  def unavailable(error)
    Rails.error.report(error, handled: true)
    response.cache_control.clear
    response.headers.delete("CDN-Cache-Control")
    no_store
    render json: { error: "Repository importance is temporarily unavailable." }, status: :service_unavailable
  end
end
