require 'test_helper'

class GithubEventArchiveLimitsTest < ActiveSupport::TestCase
  test 'rejects long lines even without a final newline' do
    stub_const(GithubEventArchive, :MAX_EVENT_BYTES, 32) do
      check_limit(JSON.generate(message: 'a' * 40))
    end
  end

  test 'counts decoded bytes across multiple short events' do
    stub_const(GithubEventArchive, :MAX_INFLATED_BYTES, 32) do
      check_limit("{}\n" * 12)
    end
  end

  test 'rejects trailing data regardless of chunk boundaries' do
    gzip = Zlib.gzip("{}\n")
    [[gzip + 'tail'], [gzip, 'tail']].each do |chunks|
      assert_raises(Zlib::DataError) { GithubEventArchive.inflate(chunks) { |_| } }
    end
  end

  test 'local previews validate the gzip trailer and enforce event limits' do
    gzip = Zlib.gzip("{}\n")
    assert_equal [{}], GithubEventArchive.from_file(StringIO.new(gzip)).to_a
    assert_raises(Zlib::Error) { GithubEventArchive.from_file(StringIO.new(gzip.chop)).to_a }
    stub_const(GithubEventArchive, :MAX_EVENT_BYTES, 2) do
      assert_raises(RemoteResponseLimit::Exceeded) { GithubEventArchive.from_file(StringIO.new(gzip)).to_a }
    end
  end

  def check_limit(body)
    uri = URI('https://data.gharchive.org/2024-01-01-12.json.gz')
    stub_request(:get, uri).to_return(body: Zlib.gzip(body))
    assert_raises(RemoteResponseLimit::Exceeded) { GithubEventArchive.download(uri).to_a }
  end
end
