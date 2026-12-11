# frozen_string_literal: true

require "fileutils"
require "jekyll"
require "json"
require "nokogiri"
require "open3"
require "rspec"
require "tmpdir"
require "yaml"

RSpec.describe "Scheduled package feed publication" do
  let(:project) { Pathname(__dir__).parent }
  let(:jobs) { YAML.safe_load_file(project/".github/workflows/tests.yml").fetch("jobs") }
  let(:producer) { YAML.safe_load_file(project/".github/workflows/feeds.yml").fetch("jobs").fetch("generate-feeds") }
  let(:core_steps) { jobs.fetch("generate-core").fetch("steps") }
  let(:feed_path) { @root/"_data/formula_feeds.json" }
  let(:cached) do
    { "new" => 50, "updated" => 500 }.to_h do |type, count|
      [type, Array.new(count) do |index|
        { "id" => "#{type}:#{index}", "name" => "example-#{index}", "date" => "2026-01-01T00:00:00Z",
          "commit" => "a" * 40, "versions" => ["1.0"] }
      end]
    end
  end

  around do |example|
    Dir.mktmpdir("formula-feed-fallback-") do |directory|
      @root = Pathname(directory)
      (@root/"script").mkpath
      FileUtils.cp(project/"script/validate-feeds.rb", @root/"script")
      example.run
    end
  end

  def run_step(steps, name, environment = {})
    script = steps.find { |step| step["name"] == name }.fetch("run")
    Open3.capture3(environment, "bash", "-e", "-o", "pipefail", "-c", script, chdir: @root)
  end

  def render_feeds
    FileUtils.cp_r(project/"feeds", @root/"feeds")
    (@root/"_layouts").mkpath
    FileUtils.cp(project/"_layouts/package_feed.xml", @root/"_layouts/package_feed.xml")
    Jekyll::Site.new(Jekyll.configuration(
                       "source" => @root.to_s, "destination" => (@root/"_site").to_s,
                       "url" => "https://formulae.brew.sh", "quiet" => true,
                       "taps" => Jekyll.configuration("source" => project.to_s, "quiet" => true).fetch("taps")
                     )).process
    %w[new updated].to_h do |type|
      [type, Nokogiri::XML((@root/"_site/feeds/formula-#{type}.xml").read) { |config| config.strict.nonet }]
    end
  end

  { "formula" => "core", "cask" => "cask" }.each do |package, tap|
    it "shares a compatible #{package} cache between refresh and build" do
      steps = producer.fetch("steps")
      setup = steps.find { |step| step["name"] == "Set up Homebrew" }.fetch("with")
      expect(setup.fetch(tap)).to eq("${{ matrix.package == '#{package}' }}")

      save = steps.find { |step| step["name"] == "Save feeds" }
      build_steps = jobs.fetch("generate-#{tap}").fetch("steps")
      restore = build_steps.find { |step| step["name"] == "Restore feeds" }
      path = save.fetch("with").fetch("path").sub("${{ matrix.package }}", package)
      key = save.fetch("with").fetch("key").sub("${{ matrix.package }}", package)
      expect(restore.fetch("with").fetch("path")).to eq(path)
      expect(key).to start_with(restore.fetch("with").fetch("restore-keys"))
      expect(steps.index(save)).to be > steps.index { |step| step["name"] == "Generate feeds" }

      cleanup = { "run" => "brew test-bot --only-cleanup-before" }
      expect(steps.index(cleanup)).to be < steps.index(save)
      expect(build_steps.index(cleanup)).to be < build_steps.index(restore)
    end

    it "validates generated #{package} feeds before publication" do
      steps = producer.fetch("steps")
      path = "_data/#{package}_feeds.json"
      (@root/"bin").mkpath
      (@root/"bin/brew").write(<<~SH)
        #!/bin/bash
        [[ "$1" == "generate-#{package}-feeds" ]] || exit 1
        mkdir -p _data
        cp generated.json "#{path}"
      SH
      (@root/"bin/brew").chmod(0755)
      environment = { "PACKAGE" => package, "PATH" => "#{@root}/bin:#{ENV.fetch("PATH")}" }
      (@root/"generated.json").write("{}")
      expect(run_step(steps, "Generate feeds", environment).last).not_to be_success

      (@root/"generated.json").write(JSON.generate(cached))
      _stdout, stderr, status = run_step(steps, "Generate feeds", environment)
      expect(status).to be_success, stderr
      expect(JSON.parse((@root/path).read)).to eq(cached)
    end
  end

  it "renders both formula feeds from the restored snapshot" do
    feed_path.dirname.mkpath
    feed_path.write(JSON.generate(cached))
    render_feeds.each do |type, xml|
      expect(xml.xpath("//item/guid").map(&:text)).to eq(cached.fetch(type).map { |entry| entry.fetch("id") })
      expect(xml.xpath("//item/pubDate").map(&:text).uniq).to eq(["Thu, 01 Jan 2026 00:00:00 +0000"])
    end
  end

  it "fails the refresh unless the exact cache key was saved" do
    steps = producer.fetch("steps")
    (@root/"bin").mkpath
    (@root/"bin/curl").write("#!/bin/bash\ncat caches.json\n")
    (@root/"bin/curl").chmod(0755)
    environment = {
      "KEY"               => "formula-feeds-2-1",
      "GH_TOKEN"          => "token",
      "GITHUB_API_URL"    => "https://api.github.com",
      "GITHUB_REPOSITORY" => "Homebrew/formulae.brew.sh",
      "PATH"              => "#{@root}/bin:#{ENV.fetch("PATH")}",
    }

    (@root/"caches.json").write(JSON.generate("actions_caches" => [{ "key" => "formula-feeds-2-10" }]))
    expect(run_step(steps, "Confirm feeds were saved", environment).last).not_to be_success

    (@root/"caches.json").write(JSON.generate("actions_caches" => [{ "key" => "formula-feeds-2-1" }]))
    expect(run_step(steps, "Confirm feeds were saved", environment).last).to be_success
  end

  it "rejects duplicate entry identifiers in restored feeds" do
    cached.fetch("new")[1]["id"] = cached.fetch("new")[0].fetch("id")
    feed_path.dirname.mkpath
    feed_path.write(JSON.generate(cached))

    expect(run_step(core_steps, "Validate feeds").last).not_to be_success
  end

  it "rejects invalid entry dates in restored feeds" do
    cached.fetch("updated")[0]["date"] = "invalid"
    feed_path.dirname.mkpath
    feed_path.write(JSON.generate(cached))

    expect(run_step(core_steps, "Validate feeds").last).not_to be_success
  end

  it "archives cask feeds and canonical names for renamed cask links" do
    cask_steps = jobs.fetch("generate-cask").fetch("steps")
    %w[_data/cask api/cask cask api/internal].each { |path| (@root/path).mkpath }
    %w[
      _data/cask_feeds.json _data/cask_canonical.json api/cask_tap_migrations.json api/internal/cask.names.json
    ].each do |path|
      (@root/path).write("{}")
    end

    archive = cask_steps.find { |step| step["name"] == "Archive data" }.fetch("run")
    _stdout, stderr, status = Open3.capture3("bash", "-e", "-c", archive, chdir: @root)
    expect(status).to be_success, stderr
    contents, stderr, status = Open3.capture3("tar", "tzf", "data-cask.tar.gz", chdir: @root)
    expect(status).to be_success, stderr
    expect(contents.lines.map(&:strip)).to include("_data/cask_canonical.json", "_data/cask_feeds.json")
  end

  it "archives restored formula feeds with core data" do
    archive = core_steps.find { |step| step["name"] == "Archive data" }.fetch("run")
    paths = %w[
      _data/formula/ _data/formula_canonical.json _data/formula_feeds.json
      api/formula/ api/formula_tap_migrations.json api/internal/formula.names.json formula/
      api/internal/executables.txt
      _data/analytics/security/current.json api/analytics/security/current.json
    ]
    paths.each do |path|
      destination = @root/path
      if path.end_with?("/")
        destination.mkpath
      else
        destination.dirname.mkpath
        destination.write("{}")
      end
    end

    _stdout, stderr, status = Open3.capture3("bash", "-e", "-c", archive, chdir: @root)
    expect(status).to be_success, stderr
    contents, stderr, status = Open3.capture3("tar", "tzf", "data-core.tar.gz", chdir: @root)
    expect(status).to be_success, stderr
    expect(contents.lines.map(&:strip)).to include(
      "_data/analytics/security/current.json", "api/analytics/security/current.json",
      "api/internal/executables.txt", "_data/formula_feeds.json"
    )
  end
end
