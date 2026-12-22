class Api::V1::UsageController < Api::V1::ApplicationController
  before_action :reject_deep_pagination

  def index
    @ecosystems = PackageUsage.ecosystem_counts
    expires_in 1.week, public: true
  end

  def ecosystem
    @ecosystem = params[:ecosystem]
    @scope = PackageUsage.where(ecosystem: @ecosystem).order(PackageUsage.usage_order)
    @pagy, @package_usages = pagy_countless(@scope)
    fresh_when etag: [@package_usages, PackageUsage.read_generation], last_modified: (@package_usages.filter_map(&:updated_at).max unless PackageUsage.read_generation), public: true
  end

  def show
    @usage = find_or_create_usage!
    fresh_when etag: [@usage, PackageUsage.read_generation], last_modified: (@usage.updated_at unless PackageUsage.read_generation), public: true
  end

  def dependent_repositories
    load_clickhouse_dependents if clickhouse_dependents?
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
    # ClickHouse folds ecosystem names, but the API requires an exact match.
    mixed_case = params[:ecosystem] != params[:ecosystem].downcase
    verify_usage_exists! if mixed_case
    page = Pagy::Countless.new(page: pagy_get_page({}), limit: pagy_get_limit({}))
    boolean = ActiveModel::Type::Boolean.new
    lookup = ClickhouseDependentRepositories.new(params[:ecosystem], params[:name],
      after_id: params[:after_id].presence, min_stars: params[:min_stars].presence,
      fork: boolean.cast(params[:fork].presence), archived: boolean.cast(params[:archived].presence),
      starred: params[:starred].present?)
    @repositories = lookup.visible_page(page, sort: params[:sort].presence || "id", order: params[:order].presence || "asc")
    verify_usage_exists! if @repositories.empty? && !mixed_case
    @pagy = page
  rescue ClickhouseDependentRepositories::InvalidFilter
    # PostgreSQL applies the existing defaults for unsupported sort and filter values.
    nil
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
