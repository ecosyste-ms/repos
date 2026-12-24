class UsageRankings
  Package = Data.define(:ecosystem, :name, :dependents_count)
  RankedPackage = Data.define(:ecosystem, :name, :dependents_count, :rank)
  SORTS = { "dependents" => "popularity_rank", "name" => "name_rank" }.freeze

  attr_reader :counts

  def self.enabled?
    ENV["CLICKHOUSE_USAGE_RANKINGS"] == "true"
  end

  def self.find(ecosystem, name)
    raise ActiveRecord::RecordNotFound unless ecosystem == ecosystem.downcase

    count = ClickhouseDependentRepositories.new(ecosystem, name).count
    raise ActiveRecord::RecordNotFound if count.zero?

    Package.new(ecosystem, name, count)
  end

  def initialize(client: ClickhouseClient.from_env)
    @client = client
    # The two tables are exchanged separately. Only use matching snapshots.
    rows = @client.query(<<~SQL)
      SELECT generation, ecosystem, count() AS packages
      FROM usage_rankings
      WHERE generation = (SELECT uuid FROM system.tables
                          WHERE database = currentDatabase() AND name = 'dependent_repositories')
      GROUP BY generation, ecosystem
      ORDER BY packages DESC, ecosystem
    SQL
    raise ClickhouseClient::Error, "Usage rankings unavailable" if rows.empty?

    @generation = rows.first.fetch("generation")
    @counts = rows.to_h { |row| [row.fetch("ecosystem"), Integer(row.fetch("packages"))] }
  end

  def packages(ecosystem, pagy, sort)
    return [] if pagy.in.zero?

    rank = SORTS.fetch(sort)
    params = { ecosystem: ecosystem, generation: @generation, first: pagy.from, last: pagy.to }
    rows = @client.query(<<~SQL, params)
      SELECT package_name, dependents_count FROM usage_rankings
      WHERE generation = {generation:UUID} AND ecosystem = {ecosystem:String}
        AND #{rank} BETWEEN {first:UInt64} AND {last:UInt64}
      ORDER BY #{rank}
    SQL
    raise ClickhouseClient::Error, "Usage rankings changed during pagination" unless rows.size == pagy.in

    rows.each_with_index.filter_map do |row, index|
      name = row.fetch("package_name")
      # Rails cannot generate usage links for multiline names.
      next if name.match?(/[[:cntrl:]]/)

      RankedPackage.new(ecosystem, name, Integer(row.fetch("dependents_count")), pagy.from + index)
    end
  end
end
