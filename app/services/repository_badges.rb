class RepositoryBadges
  # RowBinary: little-endian UInt64 repository ID, then one byte for both badges.
  RECORD_SIZE = 9
  BLOCK_SIZE = 128 * RECORD_SIZE
  CRITICAL = 16

  def initialize(path)
    @path = path
    @lock = Mutex.new
  end

  def labels(ids)
    return {} if ids.empty?

    file, keys = @lock.synchronize { snapshot }
    return {} unless file

    buffer = String.new.b
    ids.each_with_object({}) do |id, labels|
      block = keys.bsearch_index { |last| last >= id }
      next unless block

      file.pread(BLOCK_SIZE, block * BLOCK_SIZE, buffer)
      index = (0...buffer.bytesize / RECORD_SIZE).bsearch { |i| buffer.unpack1("Q<", offset: i * RECORD_SIZE) >= id }
      next unless index && buffer.unpack1("Q<", offset: index * RECORD_SIZE) == id

      flags = buffer.getbyte(index * RECORD_SIZE + 8)
      next unless (1..10).cover?(flags) || (16..26).cover?(flags)

      labels[id] = { critical: flags.anybits?(CRITICAL), tenths: flags & 15 }
    end
  rescue SystemCallError, IOError
    {}
  end

  def snapshot
    # Atomic replacement leaves in-flight readers on the previous file descriptor.
    stat = File.stat(@path)
    return @snapshot if @inode == stat.ino && @device == stat.dev
    return @snapshot if stat.size.zero? || stat.size % RECORD_SIZE != 0

    file = File.open(@path, "rb")
    keys = []
    buffer = String.new.b
    while file.read(BLOCK_SIZE, buffer)
      if buffer.bytesize % RECORD_SIZE != 0
        file.close
        return @snapshot
      end
      keys << buffer.unpack1("Q<", offset: buffer.bytesize - RECORD_SIZE)
    end
    @inode = file.stat.ino
    @device = file.stat.dev
    @snapshot = [file, keys]
  rescue SystemCallError, IOError
    @snapshot
  end
end
