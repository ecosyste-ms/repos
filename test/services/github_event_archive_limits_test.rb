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

  def check_limit(body)
    uri = URI('https://data.gharchive.org/2024-01-01-12.json.gz')
    stub_request(:get, uri).to_return(body: Zlib.gzip(body))
    assert_raises(RemoteResponseLimit::Exceeded) { GithubEventArchive.download(uri).to_a }
  end
end
