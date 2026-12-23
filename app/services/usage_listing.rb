class UsageListing
  SORTS = { "Stars" => "stargazers_count", "Forks" => "forks_count", "Name" => "full_name",
            "Created" => "created_at", "Last push" => "pushed_at", "Updated" => "updated_at" }.freeze
  FILTERS = %i[language host_name fork archived min_stars kind file_kind sort order page per_page].freeze

  DECLARATION_LIMIT = 5

  attr_reader :repository_rows, :sort, :order

  def self.enabled?(ecosystem)
    enabled = ENV["CLICKHOUSE_HTML_USAGE"].to_s.downcase.split(",").map(&:strip)
    enabled.include?("*") || enabled.include?(ecosystem.downcase)
  end

  def initialize(usage, params)
    @usage = usage
    @params = params
    @sort = params[:sort].presence || "stargazers_count"
    @order = params[:order].presence || (sort == "full_name" ? "asc" : "desc")
    raise ClickhouseDependentRepositories::InvalidFilter unless SORTS.value?(sort) && %w[asc desc].include?(order)
  end

  def load(page)
    host = @params[:host_name].to_s.strip.presence
    host_id = Host.find_by_name(host)&.id if host
    stars = @params[:min_stars].presence
    if stars && !stars.match?(/\A\d{1,10}\z/)
      raise ClickhouseDependentRepositories::InvalidFilter
    end

    lookup = ClickhouseDependentRepositories.new(@usage.ecosystem, @usage.name,
      language: @params[:language].to_s.strip.presence, host_id: host_id,
      fork: boolean(:fork), archived: boolean(:archived), min_stars: stars,
      kind: @params[:kind].presence, file_kind: @params[:file_kind].presence)
    @repository_rows = if host && !host_id
      page.finalize(0)
      {}
    else
      page_declarations(lookup.visible_page(page, sort: sort, order: order))
    end
    self
  end

  def boolean(key)
    return if @params[key].blank?
    return true if @params[key] == "true"
    return false if @params[key] == "false"

    raise ClickhouseDependentRepositories::InvalidFilter
  end

  def page_declarations(repositories)
    return {} if repositories.empty?

    manifests = Manifest.where(tag_id: nil).where("manifests.repository_id = repositories.id")
    manifests = manifests.where(kind: @params[:file_kind]) if @params[:file_kind].present?
    scope = Dependency.joins(:manifest).merge(manifests).where(package_name: @usage.name)
      .where("lower(dependencies.ecosystem) = ?", @usage.ecosystem.downcase)
    scope = scope.where(kind: @params[:kind]) if @params[:kind].present?
    # Limit each repository independently, with one extra row to detect truncation.
    matches = scope.select("manifests.id AS manifest_id, dependencies.id, dependencies.requirements, manifests.filepath")
      .order("manifests.id, dependencies.id").limit(DECLARATION_LIMIT + 1)
    rows = Repository.where(id: repositories.map(&:id))
      .joins("CROSS JOIN LATERAL (#{matches.to_sql}) AS declarations")
      .order("repositories.id, declarations.manifest_id, declarations.id")
      .pluck("repositories.id", "declarations.requirements", "declarations.filepath").group_by(&:first)
    repositories.index_with { |repo| rows.fetch(repo.id, []).map { |_, requirement, path| [requirement, path] } }
  end
end
