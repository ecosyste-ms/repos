require_relative '../cron_lock'

namespace :packages do
  desc "Send repository updates to Packages"
  task flush_pings: :environment do
    CronLock.acquire("packages:flush_pings", ttl: 5.minutes) do
      PackagePings.flush
    end
  end

  desc 'sync registries'
  task sync_registries: :environment do
    CronLock.acquire("packages:sync_registries", ttl: 23.hours) do
      Registry.sync_all
    end
  end

  desc 'sync packages'
  task sync_packages: :environment do
    CronLock.acquire("packages:sync_packages", ttl: 23.hours) do
      PackageUsage.sync_packages
    end
  end

  desc 'warm the ecosystem counts cache used by /usage'
  task warm_usage_cache: :environment do
    PackageUsage.ecosystem_counts(force: true)
  end
end