require_relative '../cron_lock'

namespace :opendigger do
  desc 'Preview OpenDigger repository pings and tag checks for a UTC hour'
  task :preview, [:date, :hour] => :environment do |_, args|
    puts JSON.generate(OpenDiggerImporter.new(opendigger_hour(args)).preview)
  end

  desc 'Ping newly public, created and active GitHub repositories for a UTC hour'
  task :import, [:date, :hour] => :environment do |_, args|
    CronLock.acquire('opendigger:import', ttl: 30.minutes) do
      puts JSON.generate(OpenDiggerImporter.new(opendigger_hour(args)).import)
    end
  end

  def opendigger_hour(args)
    return 2.hours.ago.utc if args.to_a.empty?

    date = Date.iso8601(args.fetch(:date))
    hour = Integer(args.fetch(:hour), 10)
    raise ArgumentError, 'Invalid hour' unless (0..23).cover?(hour)

    date.to_time(:utc) + hour.hours
  end
end
