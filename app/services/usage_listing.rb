class UsageListing
  SORTS = { "Stars" => "stargazers_count", "Forks" => "forks_count", "Name" => "full_name",
            "Created" => "created_at", "Last push" => "pushed_at", "Updated" => "updated_at" }.freeze
  FILTERS = %i[language host_name fork archived min_stars kind file_kind sort order page per_page].freeze

  attr_reader :count, :repository_rows, :sort, :order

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
    @count = host && !host_id ? 0 : lookup.count
    @repository_rows = if count > page.offset
      page_declarations(lookup.visible_page(page, sort: sort, order: order))
    else
      page.finalize(0)
      {}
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
    manifests = Manifest.where(repository_id: repositories.map(&:id), tag_id: nil)
    manifests = manifests.where(kind: @params[:file_kind]) if @params[:file_kind].present?
    scope = Dependency.joins(:manifest).merge(manifests).where(package_name: @usage.name)
      .where("lower(dependencies.ecosystem) = ?", @usage.ecosystem.downcase)
    scope = scope.where(kind: @params[:kind]) if @params[:kind].present?
    rows = scope.pluck("manifests.repository_id", :requirements, "manifests.filepath").group_by(&:first)
    repositories.index_with { |repo| rows.fetch(repo.id, []).map { |_, requirement, path| [requirement, path] } }
  end
end
