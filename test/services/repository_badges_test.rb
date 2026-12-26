require "test_helper"

class RepositoryBadgesTest < ActiveSupport::TestCase
  test "reads sparse IDs across block boundaries and a partial last block" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "badges.bin")
      ids = Array.new(257) { |i| 2**32 + i * 5 }
      File.binwrite(path, ids.map { |id| [id, 26].pack("Q<C") }.join)
      labels = RepositoryBadges.new(path).labels(ids.reverse + [1, ids[127] + 1, ids.last + 1])
      assert_equal ids, labels.keys.sort
      assert_equal [{ critical: true, tenths: 10 }], labels.values.uniq
    end
  end

  test "keeps the previous snapshot across failed updates and picks up atomic replacements" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "badges.bin")
      reader = RepositoryBadges.new(path)
      assert_empty reader.labels([1])
      File.binwrite(path, [1, 16].pack("Q<C"))
      assert_equal({ 1 => { critical: true, tenths: 0 } }, reader.labels([1]))
      File.unlink(path)
      assert_equal [1], reader.labels([1]).keys
      File.binwrite(path, "truncated!")
      assert_equal [1], reader.labels([1]).keys
      File.binwrite("#{path}.new", [2, 1].pack("Q<C"))
      File.rename("#{path}.new", path)
      assert_equal({ 2 => { critical: false, tenths: 1 } }, reader.labels([1, 2]))
    end
  end
end
