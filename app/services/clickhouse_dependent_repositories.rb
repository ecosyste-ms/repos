require "timeout"

class ClickhouseDependentRepositories
  MAX_CANDIDATES = 200_000
  RETRY_TIMEOUT = 2.0
  RETRY_WINDOW = 7.seconds

  def self.retry_deadline
    Process.clock_gettime(Process::CLOCK_MONOTONIC) + RETRY_WINDOW.to_f
  end

  class InvalidFilter < ArgumentError; end

  class BudgetedClient
    def initialize(client, deadline)
      @client = client
      @deadline = deadline
    end

    def query(sql, bindings = {})
      read(sql, bindings)
    rescue Faraday::TimeoutError
      raise if @retried

      @retried = true
      read(sql, bindings, RETRY_TIMEOUT)
    end

    def read(sql, bindings, cap = nil)
      remaining = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Faraday::TimeoutError, "Dependent repository lookup timed out" unless remaining.positive?

      remaining = [remaining, cap].min if cap
      Timeout.timeout(remaining, Faraday::TimeoutError) { @client.query(sql, bindings) }
    end
  end

  def initialize(ecosystem, package_name, after_id: nil, fork: nil, archived: nil, starred: nil,
                 min_stars: nil, host_id: nil, language: nil, kind: nil, file_kind: nil, requirements: nil,
                 retry_deadline: nil, client: ClickhouseClient.from_env)
    @client = retry_deadline ? BudgetedClient.new(client, retry_deadline) : client
    @params = { ecosystem: ecosystem.downcase, package: package_name }
    @conditions = ["ecosystem = {ecosystem:String}", "package_name = {package:String}"]
    { fork: fork, archived: archived, starred: starred }.each do |key, value|
      next if value.nil?
      raise InvalidFilter, "expected a boolean for #{key}" unless [true, false].include?(value)

      if key == :starred
        @conditions << "stargazers_count > 0" if value
      else
        @conditions << "#{key} = {#{key}:UInt8}"
        @params[key] = value ? 1 : 0
      end
    end
    if host_id
      @conditions << "host_id = {host_id:Int32}"
      @params[:host_id] = host_id
    end
    if language
      @conditions << "lowerUTF8(language) = lowerUTF8({language:String})"
      @params[:language] = language
    end
    @declaration_params = { kind: kind, file_kind: file_kind }.compact
    if kind || file_kind
      @conditions << "bitAnd(dependency_flags, {mask:UInt16}) != 0"
      @params[:mask] = declaration_mask(kind, file_kind)
    end
    if requirements
      @params.merge!(@declaration_params)
      values = requirements.uniq.each_with_index.map do |value, index|
        # HTTP query parameters use ClickHouse escape sequences for backslashes.
        @params[:"req#{index}"] = value.unpack1("H*")
        "unhex({req#{index}:String})"
      end
      @conditions << "arrayExists(d -> d.requirements IN (#{values.join(', ')})#{declaration_filters}, declarations)"
    end
    if after_id
      @params[:after] = integer_filter(after_id)
      @conditions << "id > {after:Int64}"
    end
    if min_stars
      @params[:stars] = integer_filter(min_stars)
      @conditions << "stargazers_count >= {stars:Int64}"
    end
  end

  def unfiltered
    self.class.new(@params.fetch(:ecosystem), @params.fetch(:package), client: @client)
  end

  def declaration_mask(kind, file_kind)
    # Each file type has four bits for other, development, runtime and missing.
    kinds = { nil => 0xfff, "development" => 0x222, "runtime" => 0x444 }
    files = { nil => 0xfff, "manifest" => 0x00f, "lockfile" => 0x0f0 }
    kinds.fetch(kind) & files.fetch(file_kind)
  rescue KeyError
    raise InvalidFilter
  end

  def declaration_filters
    sql = +""
    sql << " AND d.kind = {kind:String}" if @declaration_params[:kind]
    sql << " AND d.manifest_kind = {file_kind:String}" if @declaration_params[:file_kind]
    sql
  end

  def check_declarations!
    query("declarations", "LIMIT 0")
  end

  def popular_requirements
    generation = @client.query(<<~SQL).first&.fetch("generation")
      SELECT uuid AS generation FROM system.tables
      WHERE database = currentDatabase() AND name = 'dependent_repositories'
    SQL
    raise ClickhouseClient::Error, "Missing dependent repositories" unless generation

    bindings = @params.merge(@declaration_params)
    key = Digest::SHA256.hexdigest(bindings.to_json)
    rows = Rails.cache.fetch(["popular-requirements", generation, key], expires_in: 1.hour, race_condition_ttl: 10.seconds) do
      @client.query(<<~SQL, bindings)
        SELECT requirement, count() AS dependents_count, groupArray(8)(id) AS contributors
        FROM (
          SELECT id, arrayJoin(arrayDistinct(arrayMap(d -> d.requirements,
            arrayFilter(d -> notEmpty(d.requirements)#{declaration_filters}, declarations)))) AS requirement
          FROM dependent_repositories WHERE #{@conditions.join(' AND ')}
        )
        GROUP BY requirement
        ORDER BY dependents_count DESC, requirement ASC
        LIMIT 20
      SQL
    end
    return [] if rows.empty?

    contributors = rows.flat_map { |row| row.fetch("contributors") }
    visible = Repository.visible_for_listing.where(id: contributors).pluck(:id).to_set
    rows.filter_map do |row|
      ids = row.fetch("contributors")
      count = Integer(row.fetch("dependents_count"))
      requirement = row.fetch("requirement")
      next unless ids.any? { |id| visible.include?(Integer(id)) } ||
                  (count > ids.size && visible_requirement?(requirement))

      { requirement: requirement, dependents_count: count }
    end
  end

  # Only needed when the entire sample is hidden and more contributors exist.
  def visible_requirement?(requirement)
    lookup = self.class.new(@params.fetch(:ecosystem), @params.fetch(:package),
      **@declaration_params, requirements: [requirement], client: @client)
    lookup.visible_page(Pagy::Countless.new(page: 1, limit: 1), sort: "id", order: "asc").any?
  end

  def integer_filter(value)
    Integer(value.to_s, 10)
  rescue ArgumentError
    raise InvalidFilter, "expected an integer"
  end

  def count
    Integer(query("count() AS total").first.fetch("total"))
  end

  def ids(sort: "id", order: "asc", page: 1, per_page: 20)
    raise InvalidFilter, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise InvalidFilter, "invalid page size" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    ordered_ids(sort, order, per_page, (page - 1) * per_page)
  end

  def visible_page(page, sort:, order:)
    needed = page.offset + page.limit + 1
    size = [needed, 64].max
    loop do
      # A rebuild can swap tables between queries, so each retry starts at zero.
      ids = ordered_ids(sort, order, size, 0)
      visible = ids.each_slice(5000).lazy.flat_map do |batch|
        allowed = Repository.visible_for_listing.where(id: batch).pluck(:id).to_set
        batch.select { |id| allowed.include?(id) }
      end.drop(page.offset).take(page.limit + 1).force

      if visible.size > page.limit || ids.size < size
        page.finalize(visible.size)
        return Repository.visible_in_order(visible.take(page.limit))
      end

      raise ClickhouseClient::Error, "Too many hidden dependent repositories" if size >= MAX_CANDIDATES
      size = [size * 2, MAX_CANDIDATES].min
    end
  end

  def ordered_ids(sort, order, size, offset)
    rows = query("id", "ORDER BY #{ordering(sort, order)} LIMIT {size:UInt32} OFFSET {offset:UInt64}",
                 size: size, offset: offset)
    rows.map { |row| Integer(row.fetch("id")) }
  end

  def ordering(sort, order)
    fields = sort.to_s.split(",")
    directions = order.to_s.downcase.split(",")
    allowed = Repository.dependent_sortable_columns
    pairs = fields.zip(directions).select do |field, direction|
      allowed.key?(field) && %w[asc desc].include?(direction)
    end
    pairs << ["id", "asc"] unless pairs.assoc("id")

    pairs.map do |field, direction|
      column = field == "full_name" ? "name_rank" : field
      "#{column} #{direction.upcase} NULLS LAST"
    end.join(", ")
  end

  def query(fields, suffix = "", params = {})
    sql = "SELECT #{fields} FROM dependent_repositories WHERE #{@conditions.join(' AND ')} #{suffix}"
    bindings = @params.merge(params)
    @client.query(sql, bindings)
  end
end
