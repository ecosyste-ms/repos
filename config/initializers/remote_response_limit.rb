require 'net/http'

module RemoteResponseLimit
  class Exceeded < Faraday::Error; end

  MAX_BYTES = 32.megabytes

  # Net::HTTP delivers decoded chunks to this destination before buffering them.
  module NetHttp
    attr_writer :response_byte_limit

    def read_body_0(destination)
      remaining = @response_byte_limit || RemoteResponseLimit::MAX_BYTES
      super(Net::ReadAdapter.new(proc do |chunk|
        remaining -= chunk.bytesize
        raise Exceeded, 'HTTP response exceeds byte limit' if remaining.negative?

        destination << chunk
      end))
    end
  end
end

Net::HTTPResponse.prepend(RemoteResponseLimit::NetHttp)
