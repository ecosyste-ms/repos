class ClickhouseDependentRepositories
  def initialize(ecosystem, package_name, after_id: nil, fork: nil, archived: nil, starred: nil,
                 min_stars: nil, client: ClickhouseClient.from_env)
    @client = client
    @params = { ecosystem: ecosystem.downcase, package: package_name }
    @conditions = ["ecosystem = {ecosystem:String}", "package_name = {package:String}"]
    { fork: fork, archived: archived, starred: starred }.each do |key, value|
      next if value.nil?
      raise ArgumentError, "expected a boolean for #{key}" unless [true, false].include?(value)

      if key == :starred
        @conditions << "stargazers_count > 0" if value
      else
        @conditions << "#{key} = {#{key}:UInt8}"
        @params[key] = value ? 1 : 0
      end
    end
    if after_id
      @params[:after] = Integer(after_id.to_s, 10)
      @conditions << "id > {after:Int64}"
    end
    if min_stars
      @params[:stars] = Integer(min_stars.to_s, 10)
      @conditions << "stargazers_count >= {stars:Int64}"
    end
  end

  def count
    Integer(query("count() AS total").first.fetch("total"))
  end

  def ids(sort: "id", order: "asc", page: 1, per_page: 20, lookahead: false)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid page size" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    rows = query("id", "ORDER BY #{ordering(sort, order)} LIMIT {size:UInt32} OFFSET {offset:UInt64}",
                 size: per_page + (lookahead ? 1 : 0), offset: (page - 1) * per_page)
    rows.map { |row| Integer(row.fetch("id")) }
  end

  def ordering(sort, order)
    fields = sort.to_s.split(",")
    directions = order.to_s.downcase.split(",")
    raise ArgumentError, "invalid ordering" if fields.empty? || fields.size != directions.size

    clauses = fields.zip(directions).map do |field, direction|
      raise ArgumentError, "invalid sort" unless Repository.sortable_columns.key?(field)
      raise ArgumentError, "invalid direction" unless %w[asc desc].include?(direction)

      column = field == "full_name" ? "name_rank" : field
      "#{column} #{direction.upcase} NULLS LAST"
    end
    clauses << "id ASC" unless fields.include?("id")
    clauses.join(", ")
  end

  def query(fields, suffix = "", params = {})
    @client.query("SELECT #{fields} FROM dependent_repositories WHERE #{@conditions.join(' AND ')} #{suffix}",
                  @params.merge(params))
  end
end
