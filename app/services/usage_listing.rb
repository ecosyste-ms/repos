class UsageListing
  SORTS = { "Stars" => "stargazers_count", "Forks" => "forks_count", "Name" => "full_name",
            "Created" => "created_at", "Last push" => "pushed_at", "Updated" => "updated_at" }.freeze
  REPOSITORY_FILTERS = %i[language host_name fork archived min_stars kind file_kind requirement].freeze
  FILTERS = (REPOSITORY_FILTERS + %i[sort order page per_page]).freeze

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
    deadline = ClickhouseDependentRepositories.retry_deadline
    host = @params[:host_name].to_s.strip.presence
    host_id = Host.find_by_name(host)&.id if host
    stars = @params[:min_stars].presence
    if stars && !stars.match?(/\A\d{1,10}\z/)
      raise ClickhouseDependentRepositories::InvalidFilter
    end

    lookup = ClickhouseDependentRepositories.new(@usage.ecosystem, @usage.name,
      retry_deadline: deadline,
      language: @params[:language].to_s.strip.presence, host_id: host_id,
      fork: boolean(:fork), archived: boolean(:archived), min_stars: stars,
      kind: @params[:kind].presence, file_kind: @params[:file_kind].presence,
      requirements: [@params[:requirement]].compact_blank.presence)
    @repositories = if host && !host_id
      page.finalize(0)
      []
    else
      lookup.visible_page(page, sort: sort, order: order)
    end
    if @usage.new_record? && @repositories.empty?
      raise ActiveRecord::RecordNotFound unless package_exists?(page, lookup)
    end
    self
  end

  def package_exists?(page, lookup)
    return lookup.unfiltered.count.positive? if UsageRankings.enabled?

    return false unless page.page > 1 || REPOSITORY_FILTERS.any? { |key| @params[key].present? }

    first_page = Pagy::Countless.new(page: 1, limit: 1)
    lookup.unfiltered.visible_page(first_page, sort: "id", order: "asc").any?
  end

  def boolean(key)
    return if @params[key].blank?
    return true if @params[key] == "true"
    return false if @params[key] == "false"

    raise ClickhouseDependentRepositories::InvalidFilter
  end
end
