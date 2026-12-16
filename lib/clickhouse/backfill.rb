require "pg"
require_relative "../../app/services/clickhouse_client"

module Clickhouse
  class Backfill
    COLUMNS = {
      "repositories" => %w[id host_id uuid full_name owner topics private status fork archived language
                           stargazers_count forks_count open_issues_count subscribers_count tags_count size
                           created_at updated_at pushed_at last_synced_at],
      "manifests" => %w[id repository_id tag_id ecosystem kind filepath],
      "dependencies" => %w[id manifest_id repository_id ecosystem package_name requirements kind direct optional]
    }.freeze
    MAX_BATCH_BYTES = 128 * 1024 * 1024

    def initialize(source, destination, table:, slot:, publication:, checkpoint:, batch_size: 50_000)
      @source = source
      @destination = destination
      @columns = COLUMNS.fetch(table)
      @table = table
      @slot = slot
      @publication = publication
      @checkpoint = checkpoint
      @batch_size = Integer(batch_size)
      raise ArgumentError, "invalid batch size" unless @batch_size.between?(1, 50_000)
    end

    def run(max_batches: nil, delay: 0)
      raise ArgumentError, "invalid batch limit" if max_batches && max_batches < 1
      raise ArgumentError, "invalid delay" unless delay.finite? && delay >= 0

      File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
        raise "backfill already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        identity = verify
        state = load_checkpoint(identity)
        batches = 0
        while state.fetch("after") < state.fetch("upper")
          break if max_batches && batches >= max_batches
          if batches.positive? && (batches % 100).zero?
            raise "source or mirror changed" unless verify == identity
          end

          high, rows = copy(state.fetch("after"), state.fetch("upper"))
          state["after"] = high
          state["rows"] += rows
          save(state)
          puts "#{@table} through #{high}/#{state['upper']} (#{state['rows']} rows)"
          batches += 1
          sleep delay if delay.positive?
        end
        raise "source or mirror changed" unless verify == identity
      end
    end

    def source_identity
      @source.exec_params(<<~SQL, [@slot, @publication, @table]).first || raise("active slot or published table unavailable")
        SELECT database, slot_name, pubname, tablename FROM pg_replication_slots
        CROSS JOIN pg_publication_tables JOIN pg_publication USING (pubname)
        WHERE slot_name = $1 AND database = current_database() AND active
          AND plugin = 'pgoutput' AND wal_status IN ('reserved', 'extended')
          AND pubinsert AND pubupdate AND pubdelete
          AND pubname = $2 AND schemaname = 'public' AND tablename = $3
      SQL
    end

    def verify
      source = source_identity
      mirror = @destination.query(<<~SQL, table: @table).first
        SELECT uuid FROM system.tables WHERE database = currentDatabase() AND name = {table:String}
          AND engine = 'ReplacingMergeTree' AND sorting_key IN ('id', '(id)') AND partition_key = ''
          AND startsWith(engine_full, 'ReplacingMergeTree(_peerdb_version)')
      SQL
      raise "missing or incompatible mirror for #{@table}" unless mirror

      fields = @destination.query(<<~SQL, table: @table).map { |row| row.fetch("name") }
        SELECT name FROM system.columns WHERE database = currentDatabase() AND table = {table:String}
          AND name != '_peerdb_synced_at'
      SQL
      raise "column mismatch for #{@table}" unless fields.sort == insert_columns.sort

      { "source" => source, "mirror" => mirror.fetch("uuid"), "columns" => @columns }
    end

    def load_checkpoint(identity)
      if File.exist?(@checkpoint)
        state = JSON.parse(File.read(@checkpoint))
        raise "source or mirror changed" unless state.fetch("identity") == identity
        return state
      end

      upper = @source.exec("SELECT max(id) FROM public.#{@table}").getvalue(0, 0)
      state = { "identity" => identity, "upper" => upper.to_i, "after" => 0, "rows" => 0 }
      save(state)
      state
    end

    def save(state)
      File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
      File.rename("#{@checkpoint}.tmp", @checkpoint)
    end

    def insert_columns
      @columns + %w[_peerdb_version _peerdb_is_deleted]
    end

    def copy(low, upper)
      limit = @batch_size
      loop do
        data, rows, last = read_batch(low, upper, limit)
        if data
          return [upper, 0] if rows.zero?

          high = JSON.parse(last).first
          sql = "INSERT INTO #{@table} (#{insert_columns.join(', ')}) FORMAT JSONCompactEachRow"
          @destination.insert(sql, data)
          return [high, rows]
        end

        raise "#{@table} id #{JSON.parse(last).first} exceeds the batch byte limit" if limit == 1
        limit /= 2
      end
    end

    def read_batch(low, upper, limit)
      columns = @columns.map do |name|
        name == "topics" ? "COALESCE(array_remove(topics, NULL), '{}')" : PG::Connection.quote_ident(name)
      end
      # JSON escapes control characters, so the CSV framing leaves each array intact.
      sql = <<~SQL
        COPY (SELECT json_build_array(#{columns.join(", ")}, 0, 0) FROM public.#{@table}
          WHERE id > #{Integer(low)} AND id <= #{Integer(upper)} ORDER BY id LIMIT #{limit})
        TO STDOUT WITH (FORMAT CSV, QUOTE E'\x01', DELIMITER E'\x02')
      SQL
      data = String.new(encoding: Encoding::BINARY)
      last = nil
      result = @source.copy_data(sql) do
        while (line = @source.get_copy_data)
          # Drain oversized COPY results before retrying on the same connection.
          next unless data
          last = line
          if data.bytesize + line.bytesize > MAX_BATCH_BYTES
            data = nil
          else
            data << line
          end
        end
      end
      [data, result.cmd_tuples, last]
    end
  end
end
