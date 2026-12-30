require 'net/http'
require 'zlib'

class GithubEventArchive
  def self.download(uri)
    return enum_for(__method__, uri) unless block_given?

    Net::HTTP.start(uri.host, uri.port, use_ssl: true, max_retries: 0) do |http|
      http.request(Net::HTTP::Get.new(uri, 'Accept-Encoding' => 'identity')) do |response|
        response.value
        raise "Unexpected archive status #{response.code}" unless response.is_a?(Net::HTTPOK)

        inflate(response.enum_for(:read_body)) { |event| yield event }
      end
    end
  end

  def self.from_file(io)
    return enum_for(__method__, io) unless block_given?

    Zlib::GzipReader.wrap(io) do |gzip|
      gzip.each_line { |line| yield parse_line(line) }
    end
  end

  def self.parse_line(line)
    JSON.parse(line)
  rescue JSON::ParserError
    Rails.logger.warn '[GitHub archive] Skipping malformed JSON line'
    nil
  end

  def self.inflate(chunks)
    gzip = Zlib::Inflate.new(Zlib::MAX_WBITS + 16)
    line = ''.b
    chunks.each do |chunk|
      gzip.inflate(chunk) do |data|
        data.each_line do |part|
          line << part
          next unless line.end_with?("\n")

          yield parse_line(line)
          line.clear
        end
      end
    end
    gzip.finish
    yield parse_line(line) unless line.empty?
  ensure
    gzip&.close
  end
end
