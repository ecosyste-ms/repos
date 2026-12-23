class UsageListing
  SORTS = { "Stars" => "stargazers_count", "Forks" => "forks_count", "Name" => "full_name",
            "Created" => "created_at", "Last push" => "pushed_at", "Updated" => "updated_at" }.freeze
  FILTERS = %i[language host_name fork archived min_stars kind file_kind sort order page per_page].freeze

  attr_reader :repositories, :sort, :order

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
    @repositories = if host && !host_id
      page.finalize(0)
      []
    else
      lookup.visible_page(page, sort: sort, order: order)
    end
    self
  end

  def boolean(key)
    return if @params[key].blank?
    return true if @params[key] == "true"
    return false if @params[key] == "false"

    raise ClickhouseDependentRepositories::InvalidFilter
  end
end
