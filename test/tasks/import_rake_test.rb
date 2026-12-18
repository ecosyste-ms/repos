require "test_helper"
require "rake"
require "tmpdir"

class ImportRakeTest < ActiveSupport::TestCase
  test "downloads the release under data and reuses the extracted CSV" do
    host = create(:github_host)
    Rails.application.load_tasks unless Rake::Task.task_defined?("import:github_from_libraries_io")
    task = Rake::Task["import:github_from_libraries_io"]
    release = "libraries-1.6.0-2020-01-12"
    csv = File.join(release, "repositories-1.6.0-2020-01-12.csv")

    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(["fixture/#{release}", "bin"])
        File.write("fixture/#{csv}", <<~CSV)
          Host Type,ID,Name with Owner,Created Timestamp,Updated Timestamp,
          GitHub,42,example/sample,2020-01-01,2020-01-01,example
        CSV
        assert system("tar", "-czf", "fixture.tar.gz", "-C", "fixture", release)
        File.write("bin/wget", "#!/bin/sh\ncp fixture.tar.gz \"$2\"\n")
        File.chmod(0o755, "bin/wget")

        original_path = ENV.fetch("PATH")
        begin
          ENV["PATH"] = "#{dir}/bin:#{original_path}"
          task.execute
          assert_equal "example/sample", host.repositories.sole.full_name
          assert_equal File.read("fixture/#{csv}"), File.read("data/#{csv}")
          assert_equal [release], Dir.children("data")
          assert_not File.exist?(release)

          File.unlink("fixture.tar.gz")
          host.repositories.delete_all
          task.execute
          assert_equal "example/sample", host.reload.repositories.sole.full_name
        ensure
          ENV["PATH"] = original_path
        end
      end
    end
  end
end
