require 'net/http'
require 'zlib'

class GithubEventArchive
  MAX_DOWNLOAD_BYTES = 512.megabytes
  MAX_INFLATED_BYTES = 4.gigabytes
  MAX_EVENT_BYTES = 8.megabytes

  def self.download(uri)
    return enum_for(__method__, uri) unless block_given?

    Net::HTTP.start(uri.host, uri.port, use_ssl: true, max_retries: 0) do |http|
      http.request(Net::HTTP::Get.new(uri, 'Accept-Encoding' => 'identity')) do |response|
        response.value
        raise "Unexpected archive status #{response.code}" unless response.is_a?(Net::HTTPOK)

        response.response_byte_limit = MAX_DOWNLOAD_BYTES
        inflate(response.enum_for(:read_body)) { |event| yield event }
      end
    end
  end

  def self.from_file(io)
    return enum_for(__method__, io) unless block_given?

    chunks = Enumerator.new do |stream|
      while (chunk = io.read(64.kilobytes))
        stream << chunk
      end
    end
    inflate(chunks) { |event| yield event }
  end

  def self.parse_line(line)
    JSON.parse(line)
  rescue JSON::ParserError
    Rails.logger.warn '[GitHub archive] Skipping malformed JSON line'
    nil
  end

  def self.inflate(chunks)
    gzip = Zlib::Inflate.new(Zlib::MAX_WBITS + 16)
    remaining = MAX_INFLATED_BYTES
    line = ''.b
    chunks.each do |chunk|
      raise Zlib::DataError, 'Trailing archive data' if gzip.finished? && !chunk.empty?

      gzip.inflate(chunk) do |data|
        remaining -= data.bytesize
        raise RemoteResponseLimit::Exceeded, 'Archive exceeds byte limit' if remaining.negative?

        data.each_line do |part|
          raise RemoteResponseLimit::Exceeded, 'Event exceeds byte limit' if line.bytesize + part.bytesize > MAX_EVENT_BYTES

          line << part
          next unless line.end_with?("\n")

          yield parse_line(line)
          line.clear
        end
      end
    end
    raise Zlib::DataError, 'Trailing archive data' unless gzip.finish.empty?
    yield parse_line(line) unless line.empty?
  ensure
    gzip&.close
  end
end
