class Api::V1::UsageController < Api::V1::ApplicationController
  include RankedUsage

  before_action :reject_deep_pagination, unless: -> { action_name == "ecosystem" && UsageRankings.enabled? }

  def index
    return ranked_index if UsageRankings.enabled?

    @ecosystems = PackageUsage.ecosystem_counts
    expires_in 1.week, public: true
  end

  def ecosystem
    @ecosystem = params[:ecosystem]
    return ranked_ecosystem(fallback_sort: true) if UsageRankings.enabled?

    @scope = PackageUsage.where(ecosystem: @ecosystem).order(PackageUsage.usage_order)
    @pagy, @package_usages = pagy_countless(@scope)
    fresh_when etag: [@package_usages, PackageUsage.read_generation], last_modified: (@package_usages.filter_map(&:updated_at).max unless PackageUsage.read_generation), public: true
  end

  def show
    if UsageRankings.enabled?
      return with_rankings do
        @usage = UsageRankings.find(params[:ecosystem], params[:name])
        fresh_when etag: @usage.to_h, public: true
      end
    end

    @usage = find_or_create_usage!
    fresh_when etag: [@usage, PackageUsage.read_generation], last_modified: (@usage.updated_at unless PackageUsage.read_generation), public: true
  end

  def requirements
    return filter_error(:bad_request, "Requirements require ClickHouse.") unless clickhouse_dependents?

    verify_usage_exists! if params[:ecosystem] != params[:ecosystem].downcase
    lookup = ClickhouseDependentRepositories.new(params[:ecosystem], params[:name],
      client: ClickhouseClient.from_env(max_execution_time: 4), retry_deadline: ClickhouseDependentRepositories.retry_deadline,
      kind: params[:kind].presence, file_kind: params[:file_kind].presence)
    response.headers["CDN-Cache-Control"] = "max-age=300, must-revalidate"
    render json: lookup.popular_requirements
  rescue ClickhouseDependentRepositories::InvalidFilter
    filter_error(:bad_request, "Invalid declaration filters.")
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    filter_error(:service_unavailable, "Requirements are temporarily unavailable.")
  end

  def dependent_repositories
    filters = params.slice(:kind, :file_kind, :language, :host_name)
    unless filters.values.all?(String)
      return filter_error(:bad_request, "Expected string repository filters.")
    end
    if numeric_filter_overflow?
      return filter_error(:bad_request, "after_id and min_stars must fit in signed 64-bit integers.")
    end

    filters = filters.compact_blank
    if params.key?(:requirements)
      values = params[:requirements]
      unless values.is_a?(Array) && values.size.between?(1, 20) && values.all?(String)
        return filter_error(:bad_request, "Pass 1 to 20 requirement strings using requirements[].")
      end
      filters[:requirements] = values
    end
    if clickhouse_dependents?
      load_clickhouse_dependents
    elsif filters.present?
      return filter_error(:bad_request, "These filters require ClickHouse to be enabled for this request.")
    end

    if filters.present? && !@repositories
      return filter_error(:bad_request, "Invalid repository filters.") if @invalid_filter
      return filter_error(:service_unavailable, "Repository filters are temporarily unavailable.")
    end
    source = @repositories ? "clickhouse" : "postgres"
    unless @repositories
      @usage = find_or_create_usage!
      @pagy, @repositories = pagy_countless(dependent_repository_scope)
    end

    fresh_when @repositories, public: true
    if params.key?(:clickhouse) || @lookup_failed
      response.headers.delete("CDN-Cache-Control")
      response.headers["X-Source"] = source
      no_store
    end
  end

  def numeric_filter_overflow?
    # ClickHouse wraps out-of-range Int64 parameters instead of rejecting them.
    %i[after_id min_stars].any? do |key|
      next if params[key].blank?

      number = Integer(params[key].to_s, 10, exception: false)
      number && !number.between?(-(2**63), 2**63 - 1)
    end
  end

  def filter_error(status, message)
    response.cache_control.clear
    response.headers.delete("CDN-Cache-Control")
    no_store
    render json: { error: message }, status: status
  end

  def clickhouse_dependents?
    return params[:clickhouse] == "true" if params.key?(:clickhouse)

    ecosystems = ENV["CLICKHOUSE_DEPENDENT_REPOSITORIES"].to_s.downcase.split(",").map(&:strip)
    ecosystems.include?("*") || ecosystems.include?(params[:ecosystem].downcase)
  end

  def verify_usage_exists!
    return if PackageUsage.exists?(ecosystem: params[:ecosystem], name: params[:name])
    return if Dependency.exists?(ecosystem: params[:ecosystem], package_name: params[:name])

    raise ActiveRecord::RecordNotFound
  end

  def load_clickhouse_dependents
    retry_deadline = ClickhouseDependentRepositories.retry_deadline
    # ClickHouse folds ecosystem names, but the API requires an exact match.
    mixed_case = params[:ecosystem] != params[:ecosystem].downcase
    verify_usage_exists! if mixed_case
    page = Pagy::Countless.new(page: pagy_get_page({}), limit: pagy_get_limit({}))
    boolean = ActiveModel::Type::Boolean.new
    host = params[:host_name]&.strip.presence
    host_id = Host.find_by_name(host)&.id if host
    lookup = ClickhouseDependentRepositories.new(params[:ecosystem], params[:name],
      retry_deadline: retry_deadline, after_id: params[:after_id].presence, min_stars: params[:min_stars].presence,
      fork: boolean.cast(params[:fork].presence), archived: boolean.cast(params[:archived].presence),
      starred: params[:starred].present?, language: params[:language]&.strip.presence, host_id: host_id,
      kind: params[:kind].presence, file_kind: params[:file_kind].presence, requirements: params[:requirements])
    repositories = if host && !host_id
      lookup.check_declarations! if params[:requirements]
      page.finalize(0)
      []
    else
      lookup.visible_page(page, sort: params[:sort].presence || "id", order: params[:order].presence || "asc")
    end
    if repositories.empty? && !mixed_case
      verify_usage_exists! unless params[:requirements] && lookup.unfiltered.count.positive?
    end
    @repositories = repositories
    @pagy = page
  rescue ClickhouseDependentRepositories::InvalidFilter
    @invalid_filter = true
  rescue ClickhouseClient::Error, Faraday::Error, JSON::ParserError, KeyError => error
    Rails.error.report(error, handled: true)
    @lookup_failed = true
  end

  def dependent_repository_scope
    scope = @usage.repositories.visible_for_listing.preload(:host, :scorecard)

    scope = scope.order(*sanitize_orders(Repository.dependent_sortable_columns, default: 'id', default_order: 'asc', model: Repository))

    if params[:after_id].present?
      scope = scope.where('repositories.id > ?', params[:after_id])
    end

    scope = scope.forked(params[:fork]) if params[:fork].present?
    scope = scope.archived(params[:archived]) if params[:archived].present?
    scope = scope.starred if params[:starred].present?
    scope = scope.minimum_stars(params[:min_stars]) if params[:min_stars].present?

    scope
  end

  def ping
    @usage = PackageUsage.find_by(ecosystem: params[:ecosystem], name: params[:name])
    if @usage
      @usage.sync_async
    else
      @usage = create_usage_if_dependency_exists
      @usage&.sync_async
    end
    render json: { message: 'pong' }
  end

  def find_or_create_usage!
    usage = PackageUsage.find_by(ecosystem: params[:ecosystem], name: params[:name])
    return usage if usage

    usage = create_usage_if_dependency_exists
    raise ActiveRecord::RecordNotFound unless usage
    usage.sync
    usage
  end

  def create_usage_if_dependency_exists
    return nil unless Dependency.where(ecosystem: params[:ecosystem], package_name: params[:name]).exists?

    PackageUsage.create(
      ecosystem: params[:ecosystem],
      name: params[:name],
      key: "#{params[:ecosystem]}:#{params[:name]}",
      dependents_count: 1
    )
  end
end
